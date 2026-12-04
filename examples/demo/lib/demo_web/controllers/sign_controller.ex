defmodule DemoWeb.SignController do
  @moduledoc """
  The signer's pages: landing, code, review with consent, and sign. A later
  Countersign release ships these as `Countersign.Web`; until then the demo
  drives `Countersign.Requests` from plain controllers.
  """

  use DemoWeb, :controller

  import Phoenix.Component, only: [to_form: 2]

  alias Countersign.Requests
  alias Demo.Agreements
  alias Demo.Signing

  @session_key "countersign"
  @session_seconds Requests.verification_seconds()

  # The config is built once per request, here at the boundary, and passed
  # down to every Countersign call the action makes.
  plug :put_signing_config

  defp put_signing_config(conn, _opts), do: assign(conn, :signing_config, Signing.config())

  def landing(conn, %{"token" => token}) do
    with_request(conn, token, fn request ->
      render(conn, :landing, token: token, request: request)
    end)
  end

  def send_code(conn, %{"token" => token}) do
    with_request(conn, token, fn request ->
      case Requests.request_code(conn.assigns.signing_config, request) do
        :ok ->
          render(conn, :code, token: token, request: request, form: to_form(%{}, as: :code))

        {:error, reason} ->
          conn
          |> put_flash(:error, "We could not send a code (#{inspect(reason)}). Try again.")
          |> redirect(to: ~p"/sign/#{token}")
      end
    end)
  end

  def verify(conn, %{"token" => token, "code" => %{"code" => code}}) do
    with_request(conn, token, fn request ->
      case Requests.verify_code(conn.assigns.signing_config, request, String.trim(code)) do
        {:ok, verified} ->
          conn
          |> put_session(@session_key, %{
            "request_id" => verified.id,
            "verified_at" => System.os_time(:second)
          })
          |> redirect(to: ~p"/sign/#{token}/review")

        {:error, _reason} ->
          conn
          |> put_flash(:error, "That code did not work. Ask for a new one.")
          |> render(:code, token: token, request: request, form: to_form(%{}, as: :code))
      end
    end)
  end

  def review(conn, %{"token" => token}) do
    with_verified(conn, token, fn request ->
      render(conn, :review,
        token: token,
        request: request,
        agreement: Agreements.get_agreement!(request.subject_id),
        disclosure: conn.assigns.signing_config.disclosure.text,
        form: to_form(%{"signer_name" => request.signer_name}, as: :signature)
      )
    end)
  end

  def sign(conn, %{"token" => token, "signature" => params}) do
    with_verified(conn, token, fn request ->
      config = conn.assigns.signing_config

      input = %{
        signer_name: String.trim(params["signer_name"] || ""),
        method: :typed,
        ip_address: conn.remote_ip |> :inet.ntoa() |> to_string(),
        user_agent: conn |> get_req_header("user-agent") |> List.first(),
        token: token
      }

      with true <- params["consent"] == "true" || {:error, :no_consent},
           true <- input.signer_name != "" || {:error, :no_name},
           {:ok, consented} <- Requests.consent(config, request, Map.take(input, [:ip_address])),
           {:ok, _signed} <- Requests.sign(config, consented, input) do
        conn
        |> delete_session(@session_key)
        |> render(:done, agreement: Agreements.get_agreement!(request.subject_id))
      else
        {:error, reason} ->
          conn
          |> put_flash(:error, message(reason))
          |> redirect(to: ~p"/sign/#{token}/review")
      end
    end)
  end

  defp with_request(conn, token, fun) do
    case Requests.open(conn.assigns.signing_config, token) do
      {:ok, request} -> fun.(request)
      {:error, :not_found} -> dead(conn, :not_found)
      {:error, {:unusable, _request}} -> dead(conn, :gone)
    end
  end

  defp with_verified(conn, token, fun) do
    with_request(conn, token, fn request ->
      case get_session(conn, @session_key) do
        %{"request_id" => id, "verified_at" => at}
        when id == request.id and is_integer(at) ->
          if System.os_time(:second) - at <= @session_seconds,
            do: fun.(request),
            else: redirect(conn, to: ~p"/sign/#{token}")

        _ ->
          redirect(conn, to: ~p"/sign/#{token}")
      end
    end)
  end

  # The sender's name only when the token matched a request, as Countersign's
  # own pages will do: an unknown token learns nothing.
  defp dead(conn, :not_found), do: conn |> put_status(:not_found) |> render(:dead, name: nil)

  defp dead(conn, :gone),
    do: conn |> put_status(:gone) |> render(:dead, name: Demo.Signing.Host.display_name(nil))

  defp message(:no_consent), do: "Tick the box to agree to sign electronically."
  defp message(:no_name), do: "Type your full name to sign."
  defp message(:changed), do: "This document was changed after it was sent. Ask for a new link."
  defp message(:already_signed), do: "This document was already signed."
  defp message(other), do: "Could not sign: #{inspect(other)}"
end
