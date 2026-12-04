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
  def config,
    do:
      Countersign.TestHost.config(
        session_key: "remote_signing",
        client_ip_session_key: "client_ip",
        signature_pad: {Countersign.Test.Pad, :pad}
      )
end

defmodule Countersign.Test.Pad do
  @moduledoc "A signature pad stand-in: the markup a host's hook would drive."
  use Phoenix.Component

  def pad(assigns) do
    ~H"""
    <div id={@id} phx-hook="TestPad" phx-update="ignore" data-role={@role}></div>
    """
  end
end
