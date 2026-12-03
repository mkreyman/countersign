defmodule Mix.Tasks.Countersign.Gen.MigrationTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Countersign.Gen.Migration

  @moduletag :tmp_dir

  test "writes a host migration calling Countersign.Migrations", %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    file =
      Migration.run([
        "--repo",
        "MyApp.Repo",
        "--migrations-path",
        dir,
        "--version",
        "20261203120000"
      ])

    assert Path.basename(file) == "20261203120000_create_countersign_tables.exs"

    assert File.read!(file) == """
           defmodule MyApp.Repo.Migrations.CreateCountersignTables do
             use Ecto.Migration

             def up, do: Countersign.Migrations.up(version: 1)
             def down, do: Countersign.Migrations.down(version: 1)
           end
           """

    assert [{MyApp.Repo.Migrations.CreateCountersignTables, _}] = Code.compile_file(file)

    assert_raise Mix.Error, ~r/already exists/, fn ->
      Migration.run(["--migrations-path", dir, "--version", "20261203120001"])
    end
  end

  test "passes a prefix through and refuses a malformed version", %{tmp_dir: dir} do
    assert Migration.contents("MyApp.Repo", "signing") =~
             ~s{Countersign.Migrations.up(version: 1, prefix: "signing")}

    assert_raise Mix.Error, ~r/14 digits/, fn ->
      Migration.run(["--migrations-path", dir, "--version", "2026"])
    end
  end
end
