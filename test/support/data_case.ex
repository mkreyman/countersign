defmodule Countersign.DataCase do
  @moduledoc """
  A test case over the Ecto SQL sandbox with a fresh `Countersign.TestHost`
  scope: the context carries `:config` and `:scope_id`.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      import Countersign.DataCase

      alias Countersign.Test.Repo
      alias Countersign.TestHost
    end
  end

  setup tags do
    pid = Sandbox.start_owner!(Countersign.Test.Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)

    scope_id = Ecto.UUID.generate()
    start_supervised!({Countersign.TestHost, scope_id})

    %{config: Countersign.TestHost.config(), scope_id: scope_id}
  end
end
