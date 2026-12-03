defmodule Demo.Signing.Delivery do
  @moduledoc """
  The demo's `Countersign.Delivery`: email through Swoosh, which in
  development lands in the local mailbox at `/dev/mailbox`. The demo sends
  no text messages.
  """

  @behaviour Countersign.Delivery

  import Swoosh.Email

  alias Countersign.Request

  @from {"Countersign Demo", "demo@countersign.test"}

  @impl true
  def deliver_link(%Request{delivery_channel: :email} = request, url, kind) do
    prefix = if kind == :reminder, do: "Reminder: ", else: ""

    new()
    |> to({request.signer_name, request.address})
    |> from(@from)
    |> subject(prefix <> "Countersign Demo sent you a document to sign")
    |> text_body("""
    A document is waiting for your signature:

    #{url}

    You'll be asked for a code we send to this address.
    If you were not expecting this, you can ignore it.
    """)
    |> deliver()
  end

  def deliver_link(%Request{}, _url, _kind), do: {:error, {:permanent, :sms_not_supported}}

  @impl true
  def deliver_code(%Request{delivery_channel: :email} = request, code) do
    new()
    |> to({request.signer_name, request.address})
    |> from(@from)
    |> subject("Your signing code: #{code}")
    |> text_body("Your signing code is #{code}. It expires in 10 minutes.\n")
    |> deliver()
  end

  def deliver_code(%Request{}, _code), do: {:error, {:permanent, :sms_not_supported}}

  @impl true
  def reachable(%Request{delivery_channel: :email}), do: :ok
  def reachable(%Request{}), do: {:error, :sms_not_supported}

  defp deliver(email) do
    case Demo.Mailer.deliver(email) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :retry}
    end
  end
end
