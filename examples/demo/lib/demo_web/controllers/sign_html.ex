defmodule DemoWeb.SignHTML do
  use DemoWeb, :html

  def landing(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <section id="signing-landing">
        <.header>
          Countersign Demo sent you a document to sign.
          <:subtitle>We'll send a code to {@request.to_hint}.</:subtitle>
        </.header>
        <.form for={%{}} action={~p"/sign/#{@token}/code"}>
          <.button id="signing-send-code" variant="primary">Send me a code</.button>
        </.form>
      </section>
    </Layouts.app>
    """
  end

  def code(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.header>
        Enter your code
        <:subtitle>We sent a six-digit code to {@request.to_hint}.</:subtitle>
      </.header>
      <.form for={@form} id="signing-verify-form" action={~p"/sign/#{@token}/verify"}>
        <.input
          field={@form[:code]}
          id="signing-code-input"
          label="Code"
          inputmode="numeric"
          autocomplete="one-time-code"
        />
        <.button id="signing-verify" variant="primary">Continue</.button>
      </.form>
    </Layouts.app>
    """
  end

  def review(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.header>{@agreement.title}</.header>
      <pre id="signing-document" class="whitespace-pre-wrap my-6">{@agreement.body}</pre>

      <.form for={@form} id="signing-form" action={~p"/sign/#{@token}/sign"}>
        <p id="signing-disclosure" class="text-sm my-4">{@disclosure}</p>
        <.input
          field={@form[:consent]}
          id="signing-consent-check"
          type="checkbox"
          label="I agree to sign electronically"
        />
        <.input field={@form[:signer_name]} id="signing-typed-name" label="Your full name" />
        <.button id="signing-submit" variant="primary">Sign</.button>
      </.form>
    </Layouts.app>
    """
  end

  def done(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <section id="signing-done">
        <.header>
          Signed. Countersign Demo has been told.
          <:subtitle>{@agreement.title}, signed by {@agreement.signed_by_name}.</:subtitle>
        </.header>
        <p>
          <.link navigate={~p"/agreements/#{@agreement.id}"} class="underline">
            See the agreement
          </.link>
        </p>
      </section>
    </Layouts.app>
    """
  end

  def dead(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.header :if={@name}>This link can't be used. Ask {@name} to send a new one.</.header>
      <.header :if={!@name}>This link can't be used.</.header>
    </Layouts.app>
    """
  end
end
