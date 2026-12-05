defmodule Countersign.Web.Admit do
  @moduledoc """
  The gate of the signer's pages past the code: the signing page and its
  document, which sign, and the signed copy.

  A page is admitted only when the session entry under the config's
  `:session_key` (put there by the code check of `Countersign.Web.LinkController` on a
  correct code) names the request the path's token opens, its
  `"verified_at"` is less than `Countersign.Requests.verification_seconds/0`
  old, the scope is switched on (`c:Countersign.Host.enabled?/1`), and the
  request is live, or, for `:copy`, signed and inside its copy window
  (`Countersign.Request.copyable?/2`). Anything else goes back to the
  landing page, which asks for a new code or shows the dead link, so the gate
  never says which check failed.

  `Countersign.Router.countersign_routes/2` mounts it: `on_mount/4` in front
  of `Countersign.Web.SigningLive`, `call/2` in front of the document and
  copy downloads. Both assign `:countersign_config` (the `Countersign.Config`),
  `:signing_request` and `:signing_token`.
  """
  @behaviour Plug

  import Plug.Conn

  alias Countersign.Config
  alias Countersign.Request
  alias Countersign.Requests

  @type mode :: :sign | :copy

  @doc false
  def on_mount({config_module, mode}, %{"token" => token}, session, socket)
      when mode in [:sign, :copy] do
    config = config_module.config()

    case admit(config, mode, token, session[config.session_key]) do
      {:ok, request} ->
        {:cont,
         Phoenix.Component.assign(socket,
           countersign_config: config,
           signing_request: request,
           signing_token: token
         )}

      :error ->
        {:halt, Phoenix.LiveView.redirect(socket, to: landing_path(config, token))}
    end
  end

  def on_mount(_arg, _params, _session, socket),
    do: {:halt, Phoenix.LiveView.redirect(socket, to: "/")}

  @impl Plug
  def init(mode) when mode in [:sign, :copy], do: mode

  @impl Plug
  def call(%Plug.Conn{path_params: %{"token" => token}} = conn, mode) do
    config = Map.fetch!(conn.private, :countersign_config).config()

    case admit(config, mode, token, get_session(conn, config.session_key)) do
      {:ok, request} ->
        conn
        |> assign(:countersign_config, config)
        |> assign(:signing_request, request)
        |> assign(:signing_token, token)

      :error ->
        conn |> Phoenix.Controller.redirect(to: landing_path(config, token)) |> halt()
    end
  end

  @doc """
  `{:ok, request}` when `entry` (the session's value under the config's
  `:session_key`) admits `token`'s request for `mode`, else `:error`. The
  config's host clock decides the age of the verification.
  """
  @spec admit(Config.t(), mode(), String.t(), term()) :: {:ok, Request.t()} | :error
  def admit(%Config{} = config, mode, token, %{"request_id" => id, "verified_at" => at})
      when is_binary(token) and is_binary(id) and is_integer(at) do
    now = config.host.now()
    age = DateTime.to_unix(now) - at

    with %Request{id: ^id} = request <- Requests.get_by_token(config, token),
         true <- age >= 0 and age < Requests.verification_seconds(),
         true <- config.host.enabled?(request.scope_id),
         true <- open_for?(mode, request, now) do
      {:ok, request}
    else
      _not_admitted -> :error
    end
  end

  def admit(%Config{}, _mode, _token, _entry), do: :error

  defp open_for?(:sign, request, now), do: Request.live?(request, now)
  defp open_for?(:copy, request, now), do: Request.copyable?(request, now)

  @doc "The landing page of `token`."
  @spec landing_path(Config.t(), String.t()) :: String.t()
  def landing_path(%Config{sign_path: path}, token),
    do: path <> "/" <> URI.encode_www_form(token)
end
