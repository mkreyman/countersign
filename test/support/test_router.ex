defmodule Countersign.Test.Router do
  @moduledoc """
  A router that mounts the link pages the way a host does, for the
  controller tests. The tests call it directly with a test session; there is
  no endpoint, so nothing reads application env.
  """
  use Phoenix.Router

  import Countersign.Router

  scope "/" do
    countersign_routes("/sign", Countersign.Test.SigningConfig)
  end
end

defmodule Countersign.Test.SigningConfig do
  @moduledoc "The config the test router's link pages use."
  def config, do: Countersign.TestHost.config(session_key: "remote_signing")
end
