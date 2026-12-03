defmodule Countersign.Test.Migration do
  @moduledoc "What `mix countersign.gen.migration` writes, as the test database's only migration."

  use Ecto.Migration

  def up, do: Countersign.Migrations.up(version: 1)
  def down, do: Countersign.Migrations.down(version: 1)
end
