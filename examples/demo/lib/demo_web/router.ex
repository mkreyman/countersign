defmodule DemoWeb.Router do
  use DemoWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {DemoWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  scope "/", DemoWeb do
    pipe_through :browser

    get "/", AgreementController, :index
    post "/agreements", AgreementController, :create
    get "/agreements/:id", AgreementController, :show
    post "/agreements/:id/send", AgreementController, :send_link

    get "/sign/:token", SignController, :landing
    post "/sign/:token/code", SignController, :send_code
    post "/sign/:token/verify", SignController, :verify
    get "/sign/:token/review", SignController, :review
    post "/sign/:token/sign", SignController, :sign
  end

  # The Swoosh mailbox, where the demo's emails land in development.
  if Application.compile_env(:demo, :dev_routes) do
    scope "/dev" do
      pipe_through :browser

      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end
end
