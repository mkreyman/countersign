defmodule Demo.Signing do
  @moduledoc """
  The demo's boundary with Countersign: the one function that builds the
  `Countersign.Config`, and the send that the agreement page calls.
  """

  alias Countersign.Requests
  alias Demo.Agreements.Agreement

  @disclosure """
  You agree to sign this document electronically. Your electronic signature has
  the same effect as a handwritten one. You may ask for a paper copy instead, and
  you may withdraw this consent at any time before you sign. You need a web
  browser to read and sign. You can download a copy after you sign.
  """

  @doc """
  The Countersign configuration, built at the boundary from the endpoint's
  own settings. Callers build it once per request and pass it down
  (`DemoWeb.SignController`'s plug), rather than calling this per step.
  """
  def config do
    Countersign.Config.new!(
      repo: Demo.Repo,
      host: Demo.Signing.Host,
      signable: Demo.Signing.Signable,
      delivery: Demo.Signing.Delivery,
      base_url: DemoWeb.Endpoint.url(),
      secret_key_base: DemoWeb.Endpoint.config(:secret_key_base),
      disclosure: %{version: 1, text: @disclosure}
    )
  end

  @doc "Sends a signing link for `agreement` to one signer by email, then delivers it."
  def send_for_signature(%Agreement{id: id}, %{"name" => name, "email" => email}) do
    config = config()

    recipient = %{
      role: "signer",
      signer_name: name,
      delivery_channel: "email",
      to_address: email
    }

    subject = %{scope_id: nil, subject_type: "agreement", subject_id: to_string(id)}

    with {:ok, [request]} <- Requests.send(config, subject, [recipient]),
         :ok <- Requests.deliver_link(config, request) do
      {:ok, request}
    end
  end
end
