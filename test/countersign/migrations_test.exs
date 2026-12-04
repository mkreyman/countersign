defmodule Countersign.MigrationsTest do
  @moduledoc """
  `Countersign.Migrations` runs up twice and down twice cleanly, in a prefix
  of its own so the tables the other tests use are untouched.
  """

  use ExUnit.Case, async: false

  alias Countersign.Test.Repo

  @prefix "countersign_replay"
  @version 20_261_203_000_001

  defmodule ReplayMigration do
    use Ecto.Migration

    def up, do: Countersign.Migrations.up(version: 2, prefix: "countersign_replay")
    def down, do: Countersign.Migrations.down(version: 1, prefix: "countersign_replay")
  end

  # A host that ran version 1 adds a migration for version 2 only.
  defmodule V2Migration do
    use Ecto.Migration

    def up, do: Countersign.Migrations.up(version: 2, prefix: "countersign_replay")
    def down, do: Countersign.Migrations.down(version: 2, prefix: "countersign_replay")
  end

  defmodule V1Migration do
    use Ecto.Migration

    def up, do: Countersign.Migrations.up(version: 1, prefix: "countersign_replay")
  end

  # DDL that must commit cannot run inside the sandbox, and the migrator runs
  # in a process of its own, so this test uses a second, unsandboxed instance
  # of the repo, reached through this process's dynamic repo.
  setup do
    repo = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 2})
    Repo.put_dynamic_repo(repo)
    cleanup()
    %{repo: repo}
  end

  test "up twice, then down twice, each succeed and leave the same schema", %{repo: repo} do
    assert :ok = migrate(repo, :up)
    first = indexes()
    assert :ok = migrate(repo, :up)
    assert indexes() == first

    assert first == [
             "signing_codes_pkey",
             "signing_codes_request_index",
             "signing_requests_due_index",
             "signing_requests_one_pending_per_role_index",
             "signing_requests_pkey",
             "signing_requests_subject_index",
             "signing_requests_token_hash_index"
           ]

    assert definition("signing_requests_one_pending_per_role_index") =~
             ~r/UNIQUE INDEX .* \(scope_id, subject_type, subject_id, role\) NULLS NOT DISTINCT WHERE \(\(status\)::text = 'pending'::text\)/

    assert definition("signing_requests_due_index") =~ "(scope_id, status, expires_at)"
    assert "resent_times" in columns() and "verified_times" in columns()

    assert :ok = migrate(repo, :down)
    assert tables() == []
    assert :ok = migrate(repo, :down)
    assert tables() == []
  after
    cleanup()
  end

  test "version 2 alone, up twice and down twice, adds and removes only its columns",
       %{repo: repo} do
    assert :ok = Ecto.Migrator.up(Repo, @version - 1, V1Migration, log: false, dynamic_repo: repo)
    refute "resent_times" in columns()

    assert :ok = migrate(repo, :up, V2Migration)
    assert :ok = migrate(repo, :up, V2Migration)
    assert "resent_times" in columns() and "verified_times" in columns()

    assert :ok = migrate(repo, :down, V2Migration)
    assert :ok = migrate(repo, :down, V2Migration)
    refute "resent_times" in columns()
    refute "verified_times" in columns()
    assert "signing_requests" in tables()
  after
    cleanup()
  end

  test "version 2 keeps a version 1 row's verification, and a rerun changes nothing",
       %{repo: repo} do
    assert :ok = Ecto.Migrator.up(Repo, @version - 1, V1Migration, log: false, dynamic_repo: repo)

    Repo.query!("""
    INSERT INTO #{@prefix}.signing_requests
      (id, subject_type, subject_id, role, signer_name, delivery_channel, to_address,
       to_digest, to_hint, token_hash, content_sha256, expires_at, verified_at,
       send_count, inserted_at, updated_at)
    VALUES
      (gen_random_uuid(), 'agreement', 'a-1', 'client', 'Mary', 'email', 'x', 'x', 'm***',
       'x', 'abc', now(), '2026-12-01 10:00:00', 2, now(), now()),
      (gen_random_uuid(), 'agreement', 'a-2', 'client', 'Ann', 'email', 'x', 'x', 'a***',
       'y', 'abc', now(), NULL, 1, now(), now())
    """)

    assert :ok = migrate(repo, :up, V2Migration)
    assert :ok = migrate(repo, :up, V2Migration)

    assert %{rows: rows} =
             Repo.query!(
               "SELECT subject_id, verified_times, resent_times FROM #{@prefix}.signing_requests ORDER BY subject_id"
             )

    assert [["a-1", [verified], []], ["a-2", [], []]] = rows
    assert NaiveDateTime.compare(verified, ~N[2026-12-01 10:00:00]) == :eq
  after
    cleanup()
  end

  test "rejects a version it does not know and a prefix that is not an identifier" do
    assert_raise ArgumentError, ~r/:version must be an integer from 1 to 2/, fn ->
      Countersign.Migrations.up(version: 3)
    end

    assert_raise ArgumentError, ~r/:prefix must be a lowercase Postgres identifier/, fn ->
      Countersign.Migrations.up(prefix: "x; DROP TABLE y")
    end
  end

  # Runs the migration in `direction` whether or not schema_migrations says it
  # already ran, which is what a re-run after a lost acknowledgement does.
  defp migrate(repo, direction, migration \\ ReplayMigration)

  defp migrate(repo, :up, migration) do
    Repo.query!("DELETE FROM schema_migrations WHERE version = $1", [@version])
    Ecto.Migrator.up(Repo, @version, migration, log: false, dynamic_repo: repo)
  end

  defp migrate(repo, :down, migration) do
    Repo.query!(
      "INSERT INTO schema_migrations (version, inserted_at) VALUES ($1, now()) ON CONFLICT DO NOTHING",
      [@version]
    )

    Ecto.Migrator.down(Repo, @version, migration, log: false, dynamic_repo: repo)
  end

  defp columns do
    query_column(
      "SELECT column_name FROM information_schema.columns WHERE table_schema = $1 AND table_name = 'signing_requests'",
      [@prefix]
    )
  end

  defp indexes do
    query_column(
      "SELECT indexname FROM pg_indexes WHERE schemaname = $1 ORDER BY indexname",
      [@prefix]
    )
  end

  defp tables do
    query_column("SELECT tablename FROM pg_tables WHERE schemaname = $1", [@prefix])
  end

  defp definition(name) do
    [definition] =
      query_column(
        "SELECT indexdef FROM pg_indexes WHERE schemaname = $1 AND indexname = $2",
        [@prefix, name]
      )

    definition
  end

  defp query_column(sql, params) do
    %{rows: rows} = Repo.query!(sql, params)
    List.flatten(rows)
  end

  defp cleanup do
    Repo.query!("DROP SCHEMA IF EXISTS #{@prefix} CASCADE")

    Repo.query!("DELETE FROM schema_migrations WHERE version = ANY($1)", [
      [@version, @version - 1]
    ])
  end
end
