defmodule Demo.Agreements.Agreement do
  @moduledoc "The one thing the demo signs: a titled block of text."

  use Ecto.Schema
  import Ecto.Changeset

  schema "agreements" do
    field :title, :string
    field :body, :string
    field :signed_by_name, :string
    field :signed_method, :string
    field :signed_at, :utc_datetime_usec
    field :signed_ip, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(agreement, attrs) do
    agreement
    |> cast(attrs, [:title, :body])
    |> validate_required([:title, :body])
    |> validate_length(:title, max: 200)
  end
end
