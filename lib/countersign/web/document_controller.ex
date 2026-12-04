defmodule Countersign.Web.DocumentController do
  @moduledoc """
  The signer's PDFs, behind `Countersign.Web.Admit`:

    * `document` (`<sign_path>/:token/document`, admitted for signing): the
      subject as it will be signed, checked first by
      `Countersign.Requests.review/2` (a changed subject supersedes the
      request and answers 410), rendered by
      `c:Countersign.Signable.render_pdf/2` for `:review`. Inline, or as an
      attachment with `?download=1`.
    * `copy` (`<sign_path>/:token/copy`, admitted for the copy): the signed
      subject rendered now, for `:copy`, as an attachment.

  Every answer carries `Cache-Control: no-store`, and nothing is cached on
  either side: each request renders, and each render is reported to the
  host as a `:view` audit with `%{purpose: :review | :copy}`. A renderer that is saturated
  (`{:error, :busy}`) answers 503 with "try again". The document's
  `frame-ancestors 'self'` lets the signing page frame it under a host CSP
  that forbids framing elsewhere.
  """
  use Phoenix.Controller, formats: [:html]

  import Plug.Conn

  alias Countersign.Requests

  plug :put_format, "html"
  plug :fetch_query_params
  plug Countersign.Web.Admit, :sign when action == :document
  plug Countersign.Web.Admit, :copy when action == :copy

  @doc false
  def document(conn, params) do
    %{countersign_config: config, signing_request: request} = conn.assigns

    with {:ok, subject} <- Requests.review(config, request),
         {:ok, pdf} <- config.signable.render_pdf(subject, :review),
         :ok <- config.host.audit(:view, request, %{purpose: :review}) do
      send_pdf(conn, pdf, disposition(params), "document.pdf")
    else
      error -> refuse(conn, error)
    end
  end

  @doc false
  def copy(conn, _params) do
    %{countersign_config: config, signing_request: request} = conn.assigns

    with {:ok, subject} <- Requests.copy_subject(config, request),
         {:ok, pdf} <- config.signable.render_pdf(subject, :copy),
         :ok <- config.host.audit(:view, request, %{purpose: :copy}) do
      send_pdf(conn, pdf, "attachment", "signed-document.pdf")
    else
      error -> refuse(conn, error)
    end
  end

  defp disposition(%{"download" => "1"}), do: "attachment"
  defp disposition(_params), do: "inline"

  defp send_pdf(conn, pdf, disposition, filename) do
    conn
    |> put_resp_content_type("application/pdf", nil)
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("content-disposition", ~s(#{disposition}; filename="#{filename}"))
    |> put_resp_header("content-security-policy", "frame-ancestors 'self'")
    |> put_resp_header("x-frame-options", "SAMEORIGIN")
    |> send_resp(200, pdf)
  end

  defp refuse(conn, {:error, :busy}),
    do: text_answer(conn, 503, "Your document is being prepared. Try again in a minute.")

  defp refuse(conn, {:error, :changed}) do
    sender = sender(conn)

    text_answer(
      conn,
      410,
      "This document was changed after it was sent. Ask #{sender} to send it again."
    )
  end

  defp refuse(conn, _error),
    do: text_answer(conn, 410, "This link can't be used. Ask #{sender(conn)} to send a new one.")

  defp sender(conn) do
    %{countersign_config: config, signing_request: request} = conn.assigns
    config.host.display_name(request.scope_id)
  end

  defp text_answer(conn, status, message) do
    conn
    |> put_resp_content_type("text/plain")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, message)
  end
end
