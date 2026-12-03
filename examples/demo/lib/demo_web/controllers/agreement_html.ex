defmodule DemoWeb.AgreementHTML do
  use DemoWeb, :html

  def index(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.header>
        Agreements
        <:subtitle>Write an agreement, send it for signature, sign it from the mailbox.</:subtitle>
      </.header>

      <.form for={@form} id="agreement-form" action={~p"/agreements"}>
        <.input field={@form[:title]} label="Title" />
        <.input field={@form[:body]} type="textarea" label="Text" />
        <.button id="agreement-create" variant="primary">Create agreement</.button>
      </.form>

      <ul id="agreements" class="mt-8 space-y-2">
        <li :for={agreement <- @agreements} id={"agreement-#{agreement.id}"}>
          <.link navigate={~p"/agreements/#{agreement.id}"} class="underline">
            {agreement.title}
          </.link>
          <span :if={agreement.signed_at}> · signed by  {agreement.signed_by_name}</span>
        </li>
      </ul>
    </Layouts.app>
    """
  end

  def show(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.header>
        {@agreement.title}
        <:subtitle :if={@agreement.signed_at}>
          Signed by {@agreement.signed_by_name} ({@agreement.signed_method}) at {@agreement.signed_at}
        </:subtitle>
        <:subtitle :if={!@agreement.signed_at}>Not signed yet</:subtitle>
      </.header>

      <pre id="agreement-body" class="whitespace-pre-wrap my-6">{@agreement.body}</pre>

      <.form
        :if={!@agreement.signed_at}
        for={@form}
        id="send-form"
        action={~p"/agreements/#{@agreement.id}/send"}
      >
        <.input field={@form[:name]} label="Signer's name" />
        <.input field={@form[:email]} type="email" label="Signer's email" />
        <.button id="send-link" variant="primary">Send for signature</.button>
      </.form>

      <p class="mt-6"><.link navigate={~p"/"} class="underline">All agreements</.link></p>
    </Layouts.app>
    """
  end
end
