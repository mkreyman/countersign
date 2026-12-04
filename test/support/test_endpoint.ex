defmodule Countersign.Test.Endpoint do
  @moduledoc """
  An endpoint in front of `Countersign.Test.Router`, for the LiveView tests
  of the signing page. `test_helper.exs` starts it with its whole
  configuration as start options, so it reads nothing from application env.
  """
  use Phoenix.Endpoint, otp_app: :countersign

  @session_options [store: :cookie, key: "_countersign_test", signing_salt: "countersign-test"]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [:peer_data, :user_agent, session: @session_options]]

  plug Plug.Session, @session_options
  plug :fetch_session
  plug Countersign.Test.Router

  @doc "The endpoint's start options."
  def test_options do
    [
      secret_key_base: String.duplicate("countersign-test-endpoint-secret!", 2),
      live_view: [signing_salt: "countersign-test-live"],
      server: false,
      url: [host: "sign.example.test"]
    ]
  end
end
