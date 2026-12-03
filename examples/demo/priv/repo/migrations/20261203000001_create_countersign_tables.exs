defmodule Demo.Repo.Migrations.CreateCountersignTables do
  use Ecto.Migration

  def up, do: Countersign.Migrations.up(version: 1)
  def down, do: Countersign.Migrations.down(version: 1)
end
