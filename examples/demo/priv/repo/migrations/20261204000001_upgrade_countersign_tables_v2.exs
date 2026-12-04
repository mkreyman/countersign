defmodule Demo.Repo.Migrations.UpgradeCountersignTablesV2 do
  use Ecto.Migration

  def up, do: Countersign.Migrations.up(version: 2)
  def down, do: Countersign.Migrations.down(version: 2)
end
