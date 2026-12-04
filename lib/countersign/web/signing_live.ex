defmodule Countersign.Web.SigningLive do
  @moduledoc """
  The signing page, `<sign_path>/:token/review`, past the code and behind
  `Countersign.Web.Admit`.

  Steps:

    * `:consent`: the config's disclosure (`Countersign.Disclosure` by
      default), a box to tick, Continue, and "Sign on paper instead".
      Continuing calls `Countersign.Requests.consent/3`.
    * `:review`: the document, framed from `<sign_path>/:token/document`
      with a download link to the same URL, then the signature: the signer's
      name (prefilled, editable, 1-200 characters) and either a drawn
      signature (the config's `:signature_pad`, when given) or the name typed
      again. Sign calls `Countersign.Requests.sign/3` with the URL's token.
      Decline, with an optional reason, and "Sign on paper instead" end the
      request through `Countersign.Requests.decline/4`.
    * `:signed`, `:declined`: "<sender> has been told."; a signed page
      offers the copy at `<sign_path>/:token/copy`.
    * `:dead`: one sentence, nothing else.

  Before the review step shows, `Countersign.Requests.review/2` checks the
  document is the one that was sent; a changed one supersedes the request.
  Nothing on the page names the client or the record beyond what the
  document itself shows.
  """
  use Phoenix.LiveView

  alias Countersign.Disclosure
  alias Countersign.Requests
  alias Countersign.Web.Admit

  @name_max 200
  @image_max_bytes 50 * 1024

  @impl Phoenix.LiveView
  def mount(_params, session, socket) do
    %{countersign_config: config, signing_request: request} = socket.assigns

    socket =
      socket
      |> assign(
        sender: config.host.display_name(request.scope_id),
        meta: connect_meta(socket, config, session),
        error: nil,
        method: if(config.signature_pad, do: :drawn, else: :typed),
        image: nil,
        declining?: false,
        subject: nil,
        name: request.signer_name || "",
        typed_name: ""
      )

    {:ok, first_step(socket, request)}
  end

  # The document check supersedes a changed request, so it runs once, on the
  # connected mount: run on the static render too, it would leave the
  # connected mount a superseded request, which the gate turns away before
  # the page can say why.
  defp first_step(socket, %{consented_at: nil}), do: assign(socket, step: :consent)

  defp first_step(socket, _request) do
    if connected?(socket), do: to_review(socket), else: assign(socket, step: :loading)
  end

  defp connect_meta(socket, config, session) do
    if connected?(socket) do
      %{
        ip_address: signer_ip(config, session, get_connect_info(socket, :peer_data)),
        user_agent: get_connect_info(socket, :user_agent)
      }
    else
      %{}
    end
  end

  @doc """
  The signer's IP the page records: the one the host's plug put in the
  session under the config's `:client_ip_session_key`, else the socket's
  peer address, which behind a proxy is the proxy's. A config with no key
  always takes the peer.
  """
  @spec signer_ip(Countersign.Config.t(), map(), map() | nil) :: String.t() | nil
  def signer_ip(config, session, peer_data),
    do: session_ip(config, session) || peer_ip(peer_data)

  defp session_ip(%{client_ip_session_key: nil}, _session), do: nil

  defp session_ip(%{client_ip_session_key: key}, session) do
    case session[key] do
      ip when is_binary(ip) and ip != "" -> ip
      _none -> nil
    end
  end

  defp peer_ip(%{address: address}), do: address |> :inet.ntoa() |> to_string()
  defp peer_ip(_peer_data), do: nil

  # The review step, once the document is checked against the request.
  defp to_review(socket) do
    %{countersign_config: config, signing_request: request} = socket.assigns

    case Requests.review(config, request) do
      {:ok, subject} -> assign(socket, step: :review, subject: subject)
      {:error, :changed} -> dead(socket, changed(socket))
      {:error, _unusable} -> dead(socket, dead_link(socket))
    end
  end

  @impl Phoenix.LiveView
  def handle_event("consent", params, socket) do
    if get_in(params, ["consent", "agree"]) == "true" do
      %{countersign_config: config, signing_request: request, meta: meta} = socket.assigns

      case Requests.consent(config, request, meta) do
        {:ok, consented} ->
          {:noreply, socket |> assign(signing_request: consented, error: nil) |> to_review()}

        {:error, _reason} ->
          {:noreply, back_to_landing(socket)}
      end
    else
      {:noreply,
       assign(socket, error: "Tick the box to show you agree, or sign on paper instead.")}
    end
  end

  def handle_event("paper", _params, socket), do: decline(socket, :paper_requested, %{})

  def handle_event("show_decline", _params, socket),
    do: {:noreply, assign(socket, declining?: true, error: nil)}

  def handle_event("cancel_decline", _params, socket),
    do: {:noreply, assign(socket, declining?: false, error: nil)}

  def handle_event("decline", params, socket),
    do: decline(socket, :declined, %{reason: get_in(params, ["decline", "reason"])})

  def handle_event("type_instead", _params, socket),
    do: {:noreply, assign(socket, method: :typed, error: nil)}

  def handle_event("draw_instead", _params, socket) do
    method = if socket.assigns.countersign_config.signature_pad, do: :drawn, else: :typed
    {:noreply, assign(socket, method: method, error: nil)}
  end

  def handle_event("signature_captured", %{"image_data" => data}, socket) do
    case decode_image(data) do
      {:ok, image} ->
        {:noreply, assign(socket, image: image, error: nil)}

      :error ->
        {:noreply,
         assign(socket, image: nil, error: "That drawing couldn't be used. Draw it again.")}
    end
  end

  def handle_event("signature_captured", _params, socket),
    do: {:noreply, assign(socket, image: nil)}

  # A pad that refuses its own drawing (empty, too large) says why.
  def handle_event("signature_error", params, socket) do
    message =
      case params do
        %{"error" => error} when is_binary(error) and error != "" -> String.slice(error, 0, 200)
        _other -> "That drawing couldn't be used. Draw it again."
      end

    {:noreply, assign(socket, image: nil, error: message)}
  end

  def handle_event("sign", params, socket) do
    fields = Map.get(params, "signature", %{})
    name = fields |> Map.get("name", "") |> to_string() |> String.trim()
    typed = fields |> Map.get("typed_name", "") |> to_string()
    socket = assign(socket, name: name, typed_name: typed)

    case signature_input(socket, name, typed) do
      {:ok, input} -> sign(socket, input)
      {:error, message} -> {:noreply, assign(socket, error: message)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp signature_input(socket, name, typed) do
    %{method: method, image: image} = socket.assigns

    cond do
      name == "" or String.length(name) > @name_max ->
        {:error, "Enter your full name, up to #{@name_max} characters."}

      method == :typed and normalize(typed) != normalize(name) ->
        {:error, "Type your name exactly as it appears above."}

      method == :drawn and is_nil(image) ->
        {:error, "Draw your signature in the box, or type it instead."}

      method == :typed ->
        {:ok, %{signer_name: name, method: :typed}}

      true ->
        {:ok, %{signer_name: name, method: :drawn, image: image}}
    end
  end

  defp normalize(text), do: text |> String.downcase() |> String.split() |> Enum.join(" ")

  defp sign(socket, input) do
    %{
      countersign_config: config,
      signing_request: request,
      signing_token: token,
      meta: meta
    } = socket.assigns

    case Requests.sign(config, request, input |> Map.merge(meta) |> Map.put(:token, token)) do
      {:ok, signed} ->
        {:noreply, assign(socket, step: :signed, signing_request: signed, error: nil)}

      {:error, :changed} ->
        {:noreply, dead(socket, changed(socket))}

      {:error, :already_signed} ->
        {:noreply, dead(socket, "This document was already signed for #{role_label(socket)}.")}

      {:error, :busy} ->
        {:noreply,
         assign(socket, error: "Your document is being prepared. Try again in a minute.")}

      {:error, :not_consented} ->
        {:noreply, assign(socket, step: :consent, error: nil)}

      {:error, :not_verified} ->
        {:noreply, back_to_landing(socket)}

      {:error, _unusable_or_disabled} ->
        {:noreply, dead(socket, dead_link(socket))}
    end
  end

  defp decline(socket, kind, meta) do
    %{countersign_config: config, signing_request: request} = socket.assigns

    meta =
      socket.assigns.meta
      |> Map.merge(meta)
      |> Map.put(:token, socket.assigns.signing_token)

    case Requests.decline(config, request, kind, meta) do
      {:ok, declined} ->
        {:noreply, assign(socket, step: :declined, signing_request: declined, error: nil)}

      {:error, :reason_too_long} ->
        {:noreply, assign(socket, error: "Keep the reason to 1000 characters.")}

      {:error, :not_verified} ->
        {:noreply, back_to_landing(socket)}

      {:error, _unusable} ->
        {:noreply, dead(socket, dead_link(socket))}
    end
  end

  # A PNG, as a data URL or bare base64 (what a pad hook may push), decoded,
  # at most @image_max_bytes. Any other data URL is refused.
  defp decode_image("data:image/png;base64," <> encoded), do: decode_png(encoded)
  defp decode_image("data:" <> _other), do: :error
  defp decode_image(encoded) when is_binary(encoded), do: decode_png(encoded)
  defp decode_image(_data), do: :error

  defp decode_png(encoded) do
    with {:ok, <<0x89, "PNG", _rest::binary>> = image} <- Base.decode64(encoded),
         true <- byte_size(image) <= @image_max_bytes do
      {:ok, image}
    else
      _ -> :error
    end
  end

  defp role_label(%{assigns: %{subject: nil, signing_request: request}}), do: request.role

  defp role_label(%{
         assigns: %{countersign_config: config, subject: subject, signing_request: request}
       }),
       do: config.signable.role_label(subject, request.role)

  defp dead(socket, message), do: assign(socket, step: :dead, message: message)

  defp changed(socket),
    do:
      "This document was changed after it was sent. " <>
        "Ask #{socket.assigns.sender} to send it again."

  defp dead_link(socket),
    do: "This link can't be used. Ask #{socket.assigns.sender} to send a new one."

  defp back_to_landing(socket) do
    %{countersign_config: config, signing_token: token} = socket.assigns
    redirect(socket, to: Admit.landing_path(config, token))
  end

  defp page_path(assigns, suffix) do
    %{countersign_config: config, signing_token: token} = assigns
    Admit.landing_path(config, token) <> suffix
  end

  @impl Phoenix.LiveView
  def render(%{step: :consent} = assigns) do
    assigns =
      assign(
        assigns,
        :paragraphs,
        Disclosure.paragraphs(assigns.countersign_config.disclosure.text)
      )

    ~H"""
    <section id="signing-consent" class="countersign-page">
      <h1 class="countersign-title">Before you sign</h1>
      <p :for={paragraph <- @paragraphs} class="countersign-text">{paragraph}</p>
      <p :if={@error} id="signing-error" class="countersign-error" role="alert">{@error}</p>
      <form id="signing-consent-form" phx-submit="consent">
        <label class="countersign-check">
          <input type="hidden" name="consent[agree]" value="false" />
          <input id="signing-consent-check" type="checkbox" name="consent[agree]" value="true" />
          <span>I agree to sign this document electronically.</span>
        </label>
        <button id="signing-continue" type="submit" class="countersign-button">Continue</button>
      </form>
      <button id="signing-paper" type="button" phx-click="paper" class="countersign-link">
        Sign on paper instead
      </button>
    </section>
    """
  end

  def render(%{step: :review} = assigns) do
    assigns =
      assign(assigns,
        document_path: page_path(assigns, "/document"),
        download_path: page_path(assigns, "/document?download=1"),
        name_max: @name_max
      )

    ~H"""
    <section id="signing-review" class="countersign-page">
      <h1 class="countersign-title">Read the document</h1>
      <iframe
        id="signing-document"
        class="countersign-document"
        src={@document_path}
        title="The document to sign"
      >
      </iframe>
      <a id="signing-download" class="countersign-link" href={@download_path} download>
        Download the document (PDF)
      </a>

      <p :if={@error} id="signing-error" class="countersign-error" role="alert">{@error}</p>

      <form :if={!@declining?} id="signing-form" phx-submit="sign">
        <label class="countersign-label" for="signing-name">Your full name</label>
        <input
          id="signing-name"
          class="countersign-input"
          type="text"
          name="signature[name]"
          value={@name}
          maxlength={@name_max}
          autocomplete="name"
          required
        />

        <div :if={@method == :drawn} class="countersign-pad">
          <span class="countersign-label">Draw your signature</span>
          {render_pad(assigns)}
          <button id="signing-type-instead" type="button" phx-click="type_instead" class="countersign-link">
            Type your name instead
          </button>
        </div>

        <div :if={@method == :typed} class="countersign-typed">
          <label class="countersign-label" for="signing-typed-name">
            Type your name again to sign
          </label>
          <input
            id="signing-typed-name"
            class="countersign-input"
            type="text"
            name="signature[typed_name]"
            value={@typed_name}
            maxlength={@name_max}
            autocomplete="off"
          />
          <button
            :if={@countersign_config.signature_pad}
            id="signing-draw-instead"
            type="button"
            phx-click="draw_instead"
            class="countersign-link"
          >
            Draw your signature instead
          </button>
        </div>

        <button id="signing-submit" type="submit" class="countersign-button" phx-disable-with="Signing...">
          Sign
        </button>
      </form>

      <div :if={!@declining?} class="countersign-actions">
        <button id="signing-decline" type="button" phx-click="show_decline" class="countersign-link">
          Decline to sign
        </button>
        <button id="signing-paper" type="button" phx-click="paper" class="countersign-link">
          Sign on paper instead
        </button>
      </div>

      <form :if={@declining?} id="signing-decline-form" phx-submit="decline">
        <label class="countersign-label" for="signing-decline-reason">
          Why are you declining? (optional)
        </label>
        <textarea
          id="signing-decline-reason"
          class="countersign-input"
          name="decline[reason]"
          maxlength="1000"
          rows="4"
        ></textarea>
        <button id="signing-decline-submit" type="submit" class="countersign-button">
          Decline to sign
        </button>
        <button id="signing-decline-cancel" type="button" phx-click="cancel_decline" class="countersign-link">
          Go back
        </button>
      </form>
    </section>
    """
  end

  def render(%{step: :signed} = assigns) do
    assigns = assign(assigns, :copy_path, page_path(assigns, "/copy"))

    ~H"""
    <section id="signing-done" class="countersign-page">
      <h1 class="countersign-title">Signed. {@sender} has been told.</h1>
      <p class="countersign-text">
        You can download a copy of the signed document from this link for {Countersign.Request.copy_days()} days.
      </p>
      <a id="signing-copy" class="countersign-button" href={@copy_path} download>
        Download your copy (PDF)
      </a>
    </section>
    """
  end

  def render(%{step: :declined} = assigns) do
    ~H"""
    <section id="signing-declined" class="countersign-page">
      <h1 class="countersign-title">{@sender} has been told.</h1>
    </section>
    """
  end

  def render(%{step: :loading} = assigns) do
    ~H"""
    <section id="signing-loading" class="countersign-page">
      <p class="countersign-text">Opening your document...</p>
    </section>
    """
  end

  def render(%{step: :dead} = assigns) do
    ~H"""
    <section id="signing-dead" class="countersign-page">
      <p class="countersign-text">{@message}</p>
    </section>
    """
  end

  defp render_pad(assigns) do
    {module, function} = assigns.countersign_config.signature_pad

    apply(module, function, [
      %{id: "signing-pad", role: assigns.signing_request.role, __changed__: nil}
    ])
  end
end
