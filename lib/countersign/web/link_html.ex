defmodule Countersign.Web.LinkHTML do
  @moduledoc """
  The link pages' templates (`Countersign.Web.LinkController`). They render
  inside the host's root layout and use only plain HTML with a few class
  names (`countersign-*`), so they take the host's styles without needing
  its components. Every sentence is fixed here; the sender's name and the
  address hint are the only values shown.
  """
  use Phoenix.Component

  @doc "The landing page: what was sent, and where the code will go."
  def landing(assigns) do
    ~H"""
    <section id="signing-landing" class="countersign-page">
      <h1 :if={!@signed?} class="countersign-title">{@sender} sent you a document to sign.</h1>
      <h1 :if={@signed?} class="countersign-title">Get a copy of the document you signed.</h1>
      <p class="countersign-text">We'll send a code to {@to_hint}.</p>
      <p :if={@error} id="signing-error" class="countersign-error" role="alert">{@error}</p>
      <.form for={%{}} as={:send} action={"#{@sign_path}/#{@token}/code"} id="signing-code-request">
        <button id="signing-send-code" type="submit" class="countersign-button">
          Send me a code
        </button>
      </.form>
    </section>
    """
  end

  @doc "The code form."
  def code(assigns) do
    ~H"""
    <section id="signing-code" class="countersign-page">
      <h1 class="countersign-title">Enter your code</h1>
      <p class="countersign-text">
        We sent a six-digit code to {@to_hint}. It expires in 10 minutes.
      </p>
      <p :if={@error} id="signing-error" class="countersign-error" role="alert">{@error}</p>
      <.form for={%{}} as={:code} action={"#{@sign_path}/#{@token}/verify"} id="signing-verify-form">
        <label for="signing-code-input" class="countersign-label">Code</label>
        <input
          id="signing-code-input"
          name="code[code]"
          type="text"
          inputmode="numeric"
          autocomplete="one-time-code"
          pattern="[0-9]*"
          maxlength="6"
          required
          class="countersign-input"
        />
        <button id="signing-verify" type="submit" class="countersign-button">Continue</button>
      </.form>
      <.form for={%{}} as={:send} action={"#{@sign_path}/#{@token}/code"} id="signing-code-again">
        <button id="signing-send-again" type="submit" class="countersign-link">
          Send a new code
        </button>
      </.form>
    </section>
    """
  end

  @doc "The page for a link that cannot be used."
  def dead(assigns) do
    ~H"""
    <section id="signing-dead" class="countersign-page">
      <h1 :if={@sender} class="countersign-title">
        This link can't be used. Ask {@sender} to send a new one.
      </h1>
      <h1 :if={!@sender} class="countersign-title">
        This link can't be used. Ask the sender to send a new one.
      </h1>
    </section>
    """
  end
end
