defmodule Countersign.Test.Repo do
  @moduledoc """
  The repo the package's own tests run against: database `countersign_test`
  on the local Postgres, or `DATABASE_URL` when set (CI). Test support only;
  nothing under `lib/` reads the environment.
  """

  use Ecto.Repo, otp_app: :countersign, adapter: Ecto.Adapters.Postgres

  @default_url "ecto://postgres:postgres@localhost/countersign_test"

  @impl Ecto.Repo
  def init(_context, config) do
    {:ok,
     config
     |> Keyword.put(:url, System.get_env("DATABASE_URL", @default_url))
     |> Keyword.put(:log, false)
     |> Keyword.put_new(:pool, Ecto.Adapters.SQL.Sandbox)
     |> Keyword.put_new(:pool_size, System.schedulers_online() * 2)}
  end
end
