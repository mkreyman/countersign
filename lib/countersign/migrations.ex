defmodule Countersign.Migrations do
  @current_version 2

  @moduledoc """
  Creates and drops Countersign's tables from a host migration, in the
  shape of `Oban.Migration`.

  Generate the host migration with `mix countersign.gen.migration`, or write
  it by hand:

      defmodule MyApp.Repo.Migrations.CreateCountersignTables do
        use Ecto.Migration

        def up, do: Countersign.Migrations.up(version: 1)
        def down, do: Countersign.Migrations.down(version: 1)
      end

  A later package release that changes the tables adds a version; the host
  then adds a migration calling `up(version: 2)` and `down(version: 2)`.

  ## Versions

    1. `signing_requests` and `signing_codes`.
    2. `signing_requests.resent_times`, `verified_times` and `sign_method`:
       the time of every resend and every code verification, and whether
       the signature was drawn or typed, for the signing certificate
       (`Countersign.Certificate`).

  ## Options

    * `:version` - for `up/1`, the version to migrate up to (default: the
      current version, #{@current_version}); for `down/1`, the version to migrate down to
      and including (default: 1, which drops every table).
    * `:prefix` - the Postgres schema to create the tables in (default
      `"public"`). A prefix other than `"public"` is created when missing
      and is never dropped.

  Every statement is idempotent: running `up/1` or `down/1` twice, or again
  after it stopped part-way, succeeds and leaves the same schema.
  """

  use Ecto.Migration

  @doc "The newest migration version this release of Countersign ships."
  @spec current_version() :: pos_integer()
  def current_version, do: @current_version

  @doc "Migrates up to `:version` (default: the current version). Call it inside a migration."
  @spec up(keyword()) :: :ok
  def up(opts \\ []) when is_list(opts) do
    %{version: version, prefix: prefix} = parse(opts, @current_version)

    if prefix != "public" do
      execute "CREATE SCHEMA IF NOT EXISTS #{quote_name(prefix)}"
    end

    Enum.each(1..version//1, &change(&1, :up, prefix))
  end

  @doc "Migrates down to and including `:version` (default 1). Call it inside a migration."
  @spec down(keyword()) :: :ok
  def down(opts \\ []) when is_list(opts) do
    %{version: version, prefix: prefix} = parse(opts, 1)

    Enum.each(@current_version..version//-1, &change(&1, :down, prefix))
  end

  defp parse(opts, default_version) do
    version = Keyword.get(opts, :version, default_version)
    prefix = Keyword.get(opts, :prefix, "public")

    unless is_integer(version) and version in 1..@current_version//1 do
      raise ArgumentError,
            "Countersign.Migrations: :version must be an integer from 1 to " <>
              "#{@current_version}, got #{inspect(version)}"
    end

    unless is_binary(prefix) and prefix =~ ~r/\A[a-z_][a-z0-9_]*\z/ do
      raise ArgumentError,
            "Countersign.Migrations: :prefix must be a lowercase Postgres identifier, " <>
              "got #{inspect(prefix)}"
    end

    %{version: version, prefix: prefix}
  end

  defp change(1, :up, prefix), do: v1_up(prefix)
  defp change(1, :down, prefix), do: v1_down(prefix)
  defp change(2, :up, prefix), do: v2_up(prefix)
  defp change(2, :down, prefix), do: v2_down(prefix)

  defp v1_up(prefix) do
    create_if_not_exists table(:signing_requests, primary_key: false, prefix: prefix) do
      add :id, :binary_id, primary_key: true
      add :scope_id, :binary_id
      add :subject_type, :string, null: false
      add :subject_id, :string, null: false
      add :role, :string, null: false
      add :signer_name, :string, size: 200, null: false
      add :signer_relationship, :string, size: 100
      add :signer_ref, :string, size: 100
      add :delivery_channel, :string, null: false
      add :to_address, :binary, null: false
      add :to_digest, :binary, null: false
      add :to_hint, :string, null: false
      add :token_hash, :binary, null: false
      add :last_token_ciphertext, :binary
      add :content_sha256, :string, size: 64, null: false
      add :status, :string, null: false, default: "pending"
      add :expires_at, :utc_datetime_usec, null: false
      add :sent_by_ref, :string
      add :send_count, :integer, null: false, default: 1
      add :last_sent_at, :utc_datetime_usec
      add :reminded_at, :utc_datetime_usec
      add :opened_at, :utc_datetime_usec
      add :verified_at, :utc_datetime_usec
      add :consented_at, :utc_datetime_usec
      add :consent_version, :integer
      add :consent_sha256, :string, size: 64
      add :signed_at, :utc_datetime_usec
      add :signature_ref, :string
      add :declined_at, :utc_datetime_usec
      add :decline_reason, :text
      add :decline_kind, :string
      add :revoked_at, :utc_datetime_usec
      add :revoked_by_ref, :string
      add :revoke_reason, :text
      add :failed_reason, :text
      add :certificate_ref, :string
      add :sign_ip, :string
      add :sign_user_agent, :text

      timestamps type: :utc_datetime_usec
    end

    create_if_not_exists(
      unique_index(:signing_requests, [:token_hash],
        prefix: prefix,
        name: :signing_requests_token_hash_index
      )
    )

    create_if_not_exists(
      unique_index(
        :signing_requests,
        [:scope_id, :subject_type, :subject_id, :role],
        prefix: prefix,
        name: :signing_requests_one_pending_per_role_index,
        where: "status = 'pending'",
        nulls_distinct: false
      )
    )

    create_if_not_exists(
      index(:signing_requests, [:scope_id, :status, :expires_at],
        prefix: prefix,
        name: :signing_requests_due_index
      )
    )

    create_if_not_exists(
      index(:signing_requests, [:scope_id, :subject_type, :subject_id],
        prefix: prefix,
        name: :signing_requests_subject_index
      )
    )

    create_if_not_exists table(:signing_codes, primary_key: false, prefix: prefix) do
      add :id, :binary_id, primary_key: true

      add(
        :signing_request_id,
        references(:signing_requests, type: :binary_id, on_delete: :delete_all, prefix: prefix),
        null: false
      )

      add :code_hash, :string, null: false
      add :code_ciphertext, :binary, null: false
      add :channel, :string, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :attempts, :integer, null: false, default: 0
      add :consumed_at, :utc_datetime_usec

      timestamps type: :utc_datetime_usec
    end

    create_if_not_exists(
      index(:signing_codes, [:signing_request_id],
        prefix: prefix,
        name: :signing_codes_request_index
      )
    )
  end

  defp v1_down(prefix) do
    drop_if_exists table(:signing_codes, prefix: prefix)
    drop_if_exists table(:signing_requests, prefix: prefix)
  end

  # Version 2: the time of every resend and every code verification, and the
  # signing method, for the signing certificate. `last_sent_at` and
  # `verified_at` keep only the newest time.
  defp v2_up(prefix) do
    alter table(:signing_requests, prefix: prefix) do
      add_if_not_exists :resent_times, {:array, :utc_datetime_usec},
        null: false,
        default: fragment("'{}'")

      add_if_not_exists :verified_times, {:array, :utc_datetime_usec},
        null: false,
        default: fragment("'{}'")

      add_if_not_exists :sign_method, :string
    end

    # A row verified under version 1 keeps that verification on its
    # certificate. Only an empty list is filled, so a rerun changes nothing.
    execute("""
    UPDATE #{quote_name(prefix)}.signing_requests
       SET verified_times = ARRAY[verified_at]
     WHERE verified_at IS NOT NULL AND cardinality(verified_times) = 0
    """)
  end

  # `ALTER TABLE IF EXISTS`: a second `down/1` to version 1 meets the table
  # already dropped.
  defp v2_down(prefix) do
    execute("""
    ALTER TABLE IF EXISTS #{quote_name(prefix)}.signing_requests
      DROP COLUMN IF EXISTS sign_method,
      DROP COLUMN IF EXISTS verified_times,
      DROP COLUMN IF EXISTS resent_times
    """)
  end

  defp quote_name(prefix), do: ~s("#{prefix}")
end
