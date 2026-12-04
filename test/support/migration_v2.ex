defmodule Countersign.Test.MigrationV2 do
  @moduledoc "A host's upgrade to version 2, run after `Countersign.Test.Migration` as a host would."

  use Ecto.Migration

  def up, do: Countersign.Migrations.up(version: 2)
  def down, do: Countersign.Migrations.down(version: 2)
end
