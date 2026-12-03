defmodule Demo.Repo.Migrations.CreateAgreements do
  use Ecto.Migration

  def up do
    create_if_not_exists table(:agreements) do
      add :title, :string, null: false
      add :body, :text, null: false
      add :signed_by_name, :string
      add :signed_method, :string
      add :signed_at, :utc_datetime_usec
      add :signed_ip, :string

      timestamps(type: :utc_datetime_usec)
    end
  end

  def down do
    drop_if_exists table(:agreements)
  end
end
