alias Countersign.Test.Repo

repo_config = Repo.config()

case Ecto.Adapters.Postgres.storage_up(repo_config) do
  :ok -> :ok
  {:error, :already_up} -> :ok
  {:error, reason} -> raise "could not create the test database: #{inspect(reason)}"
end

{:ok, _} = Application.ensure_all_started(:postgrex)
{:ok, _} = Application.ensure_all_started(:ecto_sql)
{:ok, _} = Repo.start_link()

Ecto.Migrator.run(
  Repo,
  [
    {1, Countersign.Test.Migration},
    {2, Countersign.Test.ObanMigration},
    {3, Countersign.Test.MigrationV2}
  ],
  :up,
  all: true,
  log: false
)

Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)

{:ok, _} = Countersign.Test.Endpoint.start_link(Countersign.Test.Endpoint.test_options())

# pdfsig and the openssl CLI: CI installs them and runs `--include external_tool`.
ExUnit.start(exclude: [:external_tool])
