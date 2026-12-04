defmodule Countersign.Test.ObanMigration do
  @moduledoc "Oban's jobs table, for the tests that insert a code's delivery job."

  use Ecto.Migration

  def up, do: Oban.Migration.up()
  def down, do: Oban.Migration.down()
end
