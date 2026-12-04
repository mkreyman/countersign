defmodule Countersign.Web.LinkControllerTest do
  use Countersign.DataCase, async: true

  import Phoenix.ConnTest
  import Ecto.Query, only: [where: 2]
  import Plug.Conn

  alias Countersign.Request
  alias Countersign.Requests
  alias Countersign.Test.Router

  @recipient %{
    role: "client",
    signer_name: "Mary Smith",
    signer_relationship: "self",
    delivery_channel: "email",
    to_address: "Mary.Smith@Example.com"
  }

  setup %{config: config, scope_id: scope_id} do
    TestHost.put_subject(scope_id, "agreement", "a-1")
    ref = %{scope_id: scope_id, subject_type: "agreement", subject_id: "a-1", sent_by_ref: "u-1"}
    {:ok, [request]} = Requests.send(config, ref, [@recipient])
    {:ok, url} = Requests.link_url(config, request)
    %{request: request, token: url |> String.split("/") |> List.last()}
  end

  defp call(method, path, params \\ %{}, session \\ %{}) do
    build_conn(method, path, params)
    |> init_test_session(session)
    |> Router.call(Router.init([]))
  end

  defp reload(%Request{id: id}), do: Repo.get!(Request, id)

  describe "the landing page" do
    test "names the sender and the hint, and stamps opened_at once", ctx do
      conn = call(:get, "/sign/#{ctx.token}")
      body = html_response(conn, 200)

      assert body =~ ~s(id="signing-landing")
      assert body =~ "Test Agency sent you a document to sign."
      assert body =~ "We'll send a code to m•••@example.com."
      assert body =~ ~s(id="signing-send-code")
      refute body =~ "Mary"
      refute body =~ "a-1"

      opened_at = reload(ctx.request).opened_at
      assert opened_at
      call(:get, "/sign/#{ctx.token}")
      assert reload(ctx.request).opened_at == opened_at
    end

    test "a signed request inside its copy window offers the copy", ctx do
      signed_at = DateTime.add(DateTime.utc_now(), -2, :day)

      Repo.update_all(where(Request, id: ^ctx.request.id),
        set: [status: :signed, signed_at: signed_at]
      )

      body = html_response(call(:get, "/sign/#{ctx.token}"), 200)
      assert body =~ "Get a copy of the document you signed."
      refute body =~ "sent you a document to sign"
    end

    test "a request signed more than 30 days ago is a dead link naming the sender", ctx do
      signed_at = DateTime.add(DateTime.utc_now(), -31, :day)

      Repo.update_all(where(Request, id: ^ctx.request.id),
        set: [status: :signed, signed_at: signed_at]
      )

      body = html_response(call(:get, "/sign/#{ctx.token}"), 410)
      assert body =~ "This link can't be used. Ask Test Agency to send a new one."
    end

    test "an unknown or malformed token is a 404 naming no one" do
      {token, _hash} = Countersign.Token.generate()

      for t <- [token, "not-a-token"] do
        body = html_response(call(:get, "/sign/#{t}"), 404)
        assert body =~ "This link can't be used. Ask the sender to send a new one."
        refute body =~ "Test Agency"
      end
    end
  end

  describe "asking for a code" do
    test "while signing is switched off the landing is the dead link", ctx do
      TestHost.set_enabled(ctx.scope_id, false)
      body = html_response(call(:get, "/sign/#{ctx.token}"), 410)
      assert body =~ "This link can't be used. Ask Test Agency to send a new one."
    end

    test "a permanent delivery failure shows the dead link, not a retry", ctx do
      TestHost.set_delivery_result(ctx.scope_id, {:error, {:permanent, :bounce}})
      body = html_response(call(:post, "/sign/#{ctx.token}/code"), 410)
      assert body =~ "This link can't be used."
      refute body =~ "Try again"
      assert reload(ctx.request).status == :failed
    end

    test "sends one and shows the code form", ctx do
      body = html_response(call(:post, "/sign/#{ctx.token}/code"), 200)
      assert body =~ ~s(id="signing-verify-form")
      assert TestHost.last_code(ctx.scope_id, ctx.request.id)
    end

    test "while signing is switched off it sends nothing and shows the dead link", ctx do
      TestHost.set_enabled(ctx.scope_id, false)
      body = html_response(call(:post, "/sign/#{ctx.token}/code"), 410)
      assert body =~ "This link can't be used."
      refute TestHost.last_code(ctx.scope_id, ctx.request.id)
    end

    test "past the scope's cap it says so and sends nothing", ctx do
      TestHost.set_rate(ctx.scope_id, {:error, :rate_limited})
      body = html_response(call(:post, "/sign/#{ctx.token}/code"), 200)
      assert body =~ "Too many codes were asked for."
      refute TestHost.last_code(ctx.scope_id, ctx.request.id)
    end

    test "a text number that can no longer be reached says to ask for email", ctx do
      Repo.update_all(where(Request, id: ^ctx.request.id),
        set: [delivery_channel: :sms]
      )

      TestHost.set_reachable(ctx.scope_id, {:error, :opted_out})
      body = html_response(call(:post, "/sign/#{ctx.token}/code"), 200)

      assert body =~
               "We can&#39;t text this number any more. Ask Test Agency to send the link by email."

      refute TestHost.last_code(ctx.scope_id, ctx.request.id)
    end
  end

  describe "checking the code" do
    setup ctx do
      call(:post, "/sign/#{ctx.token}/code")
      %{code: TestHost.last_code(ctx.scope_id, ctx.request.id)}
    end

    test "a code checked for the copy keeps the verified_at the signing rests on", ctx do
      verified_at = ~U[2026-11-01 10:00:00.000000Z]

      Repo.update_all(where(Request, id: ^ctx.request.id),
        set: [status: :signed, signed_at: DateTime.utc_now(), verified_at: verified_at]
      )

      conn = call(:post, "/sign/#{ctx.token}/verify", %{"code" => %{"code" => ctx.code}})
      assert redirected_to(conn) == "/sign/#{ctx.token}/copy"
      assert reload(ctx.request).verified_at == verified_at
    end

    test "a code posted in any other shape is a wrong code, not a crash", ctx do
      for params <- [%{"code" => ctx.code}, %{"code" => [ctx.code]}, %{}] do
        body = html_response(call(:post, "/sign/#{ctx.token}/verify", params), 200)
        assert body =~ "That code didn&#39;t match."
      end

      refute reload(ctx.request).verified_at
    end

    test "a match verifies, keeps the request in the session and goes to review", ctx do
      conn = call(:post, "/sign/#{ctx.token}/verify", %{"code" => %{"code" => ctx.code}})

      assert redirected_to(conn) == "/sign/#{ctx.token}/review"

      assert %{"request_id" => id, "verified_at" => at} = get_session(conn, "remote_signing")
      assert id == ctx.request.id
      assert is_integer(at)
      assert reload(ctx.request).verified_at
    end

    test "a signed request inside its copy window goes to the copy", ctx do
      Repo.update_all(where(Request, id: ^ctx.request.id),
        set: [status: :signed, signed_at: DateTime.utc_now()]
      )

      conn = call(:post, "/sign/#{ctx.token}/verify", %{"code" => %{"code" => ctx.code}})
      assert redirected_to(conn) == "/sign/#{ctx.token}/copy"
    end

    test "a wrong code says so with the tries left, and the fifth kills it", ctx do
      wrong = if ctx.code == "000000", do: "111111", else: "000000"

      body =
        html_response(
          call(:post, "/sign/#{ctx.token}/verify", %{"code" => %{"code" => wrong}}),
          200
        )

      assert body =~ "That code didn&#39;t match. Check it and try again. 4 tries left."

      for _ <- 1..4, do: call(:post, "/sign/#{ctx.token}/verify", %{"code" => %{"code" => wrong}})

      body =
        html_response(
          call(:post, "/sign/#{ctx.token}/verify", %{"code" => %{"code" => ctx.code}}),
          200
        )

      assert body =~ "That code can&#39;t be used any more. Ask for a new one."
      refute reload(ctx.request).verified_at
    end
  end

  test "the POST routes that carry the code are not request-logged" do
    routes = Phoenix.Router.routes(Router)

    for path <- ["/sign/:token/code", "/sign/:token/verify"] do
      route = Enum.find(routes, &(&1.path == path))
      assert route.metadata.log == false
    end
  end
end
