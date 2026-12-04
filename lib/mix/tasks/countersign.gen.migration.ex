defmodule Mix.Tasks.Countersign.Gen.Migration do
  @shortdoc "Generates the host migration that creates Countersign's tables"

  @moduledoc """
  Writes a migration that creates Countersign's tables by calling
  `Countersign.Migrations.up/1` and `down/1`.

      $ mix countersign.gen.migration
      $ mix countersign.gen.migration --repo MyApp.Repo --version 20261203120000

  ## Options

    * `--repo` - the repo module the migration belongs to (default: the
      project's app name camelized, plus `.Repo`)
    * `--migrations-path` - where to write it (default `priv/repo/migrations`)
    * `--version` - the migration version (default: the current UTC time,
      `YYYYMMDDHHMMSS`)
    * `--prefix` - the Postgres schema for the tables (default `public`)

  Refuses to write a second `*_create_countersign_tables.exs` into the same
  directory.
  """

  use Mix.Task

  @switches [repo: :string, migrations_path: :string, version: :string, prefix: :string]

  @impl Mix.Task
  def run(args) do
    {opts, _argv} = OptionParser.parse!(args, strict: @switches)

    repo = Keyword.get_lazy(opts, :repo, &default_repo/0)
    path = Keyword.get(opts, :migrations_path, Path.join(["priv", "repo", "migrations"]))
    version = Keyword.get_lazy(opts, :version, &timestamp/0)

    unless version =~ ~r/\A\d{14}\z/ do
      Mix.raise("--version must be 14 digits (YYYYMMDDHHMMSS), got #{inspect(version)}")
    end

    refuse_existing!(path)

    file = Path.join(path, "#{version}_create_countersign_tables.exs")
    Mix.Generator.create_file(file, contents(repo, Keyword.get(opts, :prefix)))
    file
  end

  @doc false
  def contents(repo, prefix) do
    # A new host creates every version at once; down drops it all (to 1).
    up = args(Countersign.Migrations.current_version(), prefix)
    down = args(1, prefix)

    """
    defmodule #{repo}.Migrations.CreateCountersignTables do
      use Ecto.Migration

      def up, do: Countersign.Migrations.up(#{up})
      def down, do: Countersign.Migrations.down(#{down})
    end
    """
  end

  defp args(version, nil), do: "version: #{version}"
  defp args(version, prefix), do: "version: #{version}, prefix: #{inspect(prefix)}"

  defp refuse_existing!(path) do
    File.mkdir_p!(path)

    case Enum.find(File.ls!(path), &(&1 =~ ~r/_create_countersign_tables\.exs\z/)) do
      nil -> :ok
      existing -> Mix.raise("#{Path.join(path, existing)} already exists")
    end
  end

  defp default_repo do
    app = Mix.Project.config() |> Keyword.fetch!(:app) |> Atom.to_string()
    Macro.camelize(app) <> ".Repo"
  end

  defp timestamp do
    {{y, m, d}, {hh, mm, ss}} = :calendar.universal_time()
    :io_lib.format("~4..0B~2..0B~2..0B~2..0B~2..0B~2..0B", [y, m, d, hh, mm, ss]) |> to_string()
  end
end
