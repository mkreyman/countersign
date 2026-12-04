defmodule Demo.Signing.Signable do
  @moduledoc """
  The demo's `Countersign.Signable` over the `agreements` table. An agreement
  has one role, `"signer"`, and takes one signature.
  """

  @behaviour Countersign.Signable

  import Ecto.Query

  alias Demo.Agreements
  alias Demo.Agreements.Agreement
  alias Demo.Repo

  @impl true
  def fetch(nil, "agreement", id) do
    case Agreements.get_agreement(id) do
      nil -> {:error, :not_found}
      agreement -> {:ok, agreement}
    end
  end

  def fetch(_scope_id, _type, _id), do: {:error, :not_found}

  @impl true
  def content_hash(%Agreement{} = agreement), do: Agreements.content_hash(agreement)

  @impl true
  def signable?(%Agreement{signed_at: signed_at}), do: is_nil(signed_at)

  # The demo shows the agreement as HTML on the signing page; a real host
  # renders its document to PDF here.
  @impl true
  def render_pdf(_agreement, _purpose), do: {:error, :not_supported}

  @impl true
  def type_label(_agreement), do: "Agreement"

  @impl true
  def role_label(_agreement, "signer"), do: "Signer"

  @impl true
  def record_signature(%Agreement{id: id}, _request, input, meta) do
    {count, _} =
      Repo.update_all(
        from(a in Agreement, where: a.id == ^id and is_nil(a.signed_at)),
        set: [
          signed_by_name: input.signer_name,
          signed_method: to_string(input.method),
          signed_at: DateTime.utc_now(),
          signed_ip: meta[:ip_address]
        ]
      )

    case count do
      1 -> {:ok, "agreement:#{id}"}
      0 -> {:error, :already_signed}
    end
  end

  @impl true
  def store_document(%Agreement{id: id}, :certificate, _pdf, _request),
    do: {:ok, "agreement:#{id}:certificate"}
end
