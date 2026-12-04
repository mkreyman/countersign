defmodule Countersign.Web.LinkController do
  @moduledoc """
  The signer's first pages, mounted by `Countersign.Router.countersign_routes/2`:
  the landing page, the code request and the code check.

    * `landing`: for a live request, "<sender> sent you a document to
      sign." and the address hint the code will go to; for a signed request
      still inside its copy window, "Get a copy of the document you signed."
      Any other token gets the dead-link page: 410 naming the sender for a
      known request, 404 naming no one for an unknown token, both through the
      same lookup.
    * `code`: `Countersign.Requests.request_code/2`, then the code form; a
      refusal is said on the landing page.
    * `verify`: `Countersign.Requests.verify_code/3`. A match puts
      `%{"request_id" => id, "verified_at" => unix}` in the session under the
      config's `:session_key` and redirects to `<sign_path>/<token>/review`,
      or `/copy` for a signed request.

  Nothing on these pages names the record, the client or the signer. The
  host's pipeline supplies the root layout, the session, CSRF protection and
  the headers. While the scope is switched off (`c:Countersign.Host.enabled?/1`)
  every route answers the dead link.
  """
  use Phoenix.Controller, formats: [:html]

  import Plug.Conn

  alias Countersign.Config
  alias Countersign.Request
  alias Countersign.Requests
  alias Countersign.Web.LinkHTML

  plug :put_format, "html"
  plug :put_view, html: LinkHTML
  plug :put_layout, false
  plug :put_config

  defp put_config(conn, _opts) do
    module = Map.fetch!(conn.private, :countersign_config)
    assign(conn, :countersign_config, module.config())
  end

  @doc false
  def landing(conn, %{"token" => token}) do
    with_request(conn, token, fn request -> render_landing(conn, token, request, nil) end)
  end

  @doc false
  def code(conn, %{"token" => token}) do
    config = conn.assigns.countersign_config

    with_request(conn, token, fn request ->
      case Requests.request_code(config, request) do
        :ok -> render_code(conn, token, request, nil)
        {:error, :disabled} -> dead(conn, config, request)
        {:error, :unusable} -> dead(conn, config, request)
        {:error, {:permanent, _reason}} -> dead(conn, config, request)
        {:error, reason} -> render_landing(conn, token, request, refusal(config, request, reason))
      end
    end)
  end

  @doc false
  def verify(conn, %{"token" => token} = params) do
    config = conn.assigns.countersign_config
    code = submitted_code(params)

    with_request(conn, token, fn request ->
      case Requests.verify_code(config, request, code) do
        {:ok, verified} ->
          conn
          |> configure_session(renew: true)
          |> put_session(config.session_key, %{
            "request_id" => verified.id,
            "verified_at" => DateTime.to_unix(config.host.now())
          })
          |> redirect(to: next_path(config, token, verified))

        {:error, :invalid_code} ->
          left = Requests.code_attempts_left(config, request)
          render_code(conn, token, request, wrong_code(left))

        {:error, :too_many_attempts} ->
          render_code(
            conn,
            token,
            request,
            "That code can't be used any more. Ask for a new one."
          )

        {:error, :unusable} ->
          dead(conn, config, request)
      end
    end)
  end

  defp next_path(%Config{sign_path: path}, token, %Request{status: :signed}),
    do: "#{path}/#{token}/copy"

  defp next_path(%Config{sign_path: path}, token, %Request{}), do: "#{path}/#{token}/review"

  # The form posts `code[code]`; anything else (a flat field, a list) is a
  # wrong code, never a crash.
  defp submitted_code(%{"code" => %{"code" => code}}) when is_binary(code), do: String.trim(code)
  defp submitted_code(_params), do: ""

  defp wrong_code(1), do: "That code didn't match. Check it and try again. 1 try left."
  defp wrong_code(0), do: "That code didn't match. Ask for a new one."
  defp wrong_code(n), do: "That code didn't match. Check it and try again. #{n} tries left."

  defp refusal(_config, _request, :rate_limited),
    do: "Too many codes were asked for. Wait a few minutes and try again."

  defp refusal(config, %Request{delivery_channel: :sms} = request, {:unreachable, _reason}),
    do:
      "We can't text this number any more. " <>
        "Ask #{config.host.display_name(request.scope_id)} to send the link by email."

  defp refusal(config, request, {:unreachable, _reason}),
    do:
      "We can't send to this address any more. " <>
        "Ask #{config.host.display_name(request.scope_id)} to send a new link."

  defp refusal(_config, _request, _reason),
    do: "We couldn't send a code just now. Try again in a minute."

  # Every token is looked up, the malformed and the unknown too, and every
  # dead answer renders the one template: an unknown token learns nothing,
  # not even from timing.
  defp with_request(conn, token, fun) do
    config = conn.assigns.countersign_config

    case Requests.landing(config, token) do
      {:ok, request} ->
        if(config.host.enabled?(request.scope_id),
          do: fun.(request),
          else: dead(conn, config, request)
        )

      {:error, :not_found} ->
        dead(conn, config, nil)

      {:error, {:unusable, request}} ->
        dead(conn, config, request)
    end
  end

  defp render_landing(conn, token, request, error) do
    config = conn.assigns.countersign_config

    render(conn, :landing,
      token: token,
      sign_path: config.sign_path,
      sender: config.host.display_name(request.scope_id),
      to_hint: request.to_hint,
      signed?: request.status == :signed,
      error: error
    )
  end

  defp render_code(conn, token, request, error) do
    render(conn, :code,
      token: token,
      sign_path: conn.assigns.countersign_config.sign_path,
      to_hint: request.to_hint,
      error: error
    )
  end

  defp dead(conn, _config, nil),
    do: conn |> put_status(:not_found) |> render(:dead, sender: nil)

  defp dead(conn, config, %Request{scope_id: scope_id}),
    do: conn |> put_status(:gone) |> render(:dead, sender: config.host.display_name(scope_id))
end
