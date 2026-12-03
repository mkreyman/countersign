defmodule Demo.Agreements do
  @moduledoc "Agreements: create, list, read, and the content hash a signature is bound to."

  import Ecto.Query

  alias Demo.Agreements.Agreement
  alias Demo.Repo

  def list_agreements(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    Agreement
    |> order_by(desc: :inserted_at)
    |> limit(^limit)
    |> Repo.all()
  end

  def get_agreement(id) do
    case Integer.parse(to_string(id)) do
      {int, ""} -> Repo.get(Agreement, int)
      _ -> nil
    end
  end

  def get_agreement!(id),
    do: get_agreement(id) || raise(Ecto.NoResultsError, queryable: Agreement)

  def create_agreement(attrs) do
    %Agreement{} |> Agreement.changeset(attrs) |> Repo.insert()
  end

  def change_agreement(agreement \\ %Agreement{}, attrs \\ %{}),
    do: Agreement.changeset(agreement, attrs)

  @doc "SHA-256 of the title and body: what the signer saw."
  def content_hash(%Agreement{title: title, body: body}) do
    :crypto.hash(:sha256, [title, "\n\n", body]) |> Base.encode16(case: :lower)
  end
end
