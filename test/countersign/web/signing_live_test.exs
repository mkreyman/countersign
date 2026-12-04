defmodule Countersign.Web.SigningLiveTest do
  use Countersign.DataCase, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Ecto.Query, only: [where: 2]

  alias Countersign.Disclosure
  alias Countersign.Request
  alias Countersign.Requests
  alias Countersign.Test.SigningConfig
  alias Countersign.Web.SigningLive

  @endpoint Countersign.Test.Endpoint

  @recipient %{
    role: "client",
    signer_name: "Mary Smith",
    signer_relationship: "self",
    delivery_channel: "email",
    to_address: "Mary.Smith@Example.com"
  }

  # The smallest PNG: a signature drawing the stand-in pad pushes.
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
       )

  setup %{scope_id: scope_id} do
    config = SigningConfig.config()
    TestHost.put_subject(scope_id, "agreement", "a-1")
    ref = %{scope_id: scope_id, subject_type: "agreement", subject_id: "a-1", sent_by_ref: "u-1"}
    {:ok, [request]} = Requests.send(config, ref, [@recipient])
    {:ok, url} = Requests.link_url(config, request)
    :ok = Requests.request_code(config, request)

    {:ok, request} =
      Requests.verify_code(config, request, TestHost.last_code(scope_id, request.id))

    %{
      config: config,
      request: request,
      token: url |> String.split("/") |> List.last(),
      ref: ref
    }
  end

  defp signer_entry(request),
    do: %{"request_id" => request.id, "verified_at" => System.os_time(:second)}

  defp signer_conn(request) do
    build_conn() |> Plug.Test.init_test_session(%{"remote_signing" => signer_entry(request)})
  end

  defp open(ctx), do: live(signer_conn(ctx.request), "/sign/#{ctx.token}/review")

  defp consent(view) do
    view |> form("#signing-consent-form", consent: %{agree: "true"}) |> render_submit()
  end

  defp reload(%Request{id: id}), do: Repo.get!(Request, id)

  describe "the signer's IP" do
    defp sign_typed(view) do
      consent(view)
      view |> element("#signing-type-instead") |> render_click()

      view
      |> form("#signing-form", signature: %{name: "Mary Smith", typed_name: "Mary Smith"})
      |> render_submit()

      assert has_element?(view, "#signing-done")
    end

    test "is the one the host's plug put in the session", ctx do
      conn =
        Plug.Test.init_test_session(build_conn(), %{
          "remote_signing" => signer_entry(ctx.request),
          "client_ip" => "198.51.100.7"
        })

      {:ok, view, _html} = live(conn, "/sign/#{ctx.token}/review")
      sign_typed(view)

      assert reload(ctx.request).sign_ip == "198.51.100.7"
    end

    test "is the session's only when the config names its key" do
      peer = %{address: {192, 0, 2, 1}, port: 443}
      session = %{"client_ip" => "198.51.100.7"}
      keyed = SigningConfig.config()
      bare = %{keyed | client_ip_session_key: nil}

      assert SigningLive.signer_ip(keyed, session, peer) == "198.51.100.7"

      assert SigningLive.signer_ip(keyed, %{"client_ip" => ""}, peer) ==
               "192.0.2.1"

      assert SigningLive.signer_ip(keyed, %{}, peer) == "192.0.2.1"
      assert SigningLive.signer_ip(bare, session, peer) == "192.0.2.1"
      assert SigningLive.signer_ip(bare, session, nil) == nil
    end

    test "is the socket's peer when the session holds none", ctx do
      {:ok, view, _html} = open(ctx)
      sign_typed(view)

      assert reload(ctx.request).sign_ip == "127.0.0.1"
    end
  end

  describe "the gate" do
    test "sends a browser with no verified code back to the landing page", ctx do
      assert {:error, {:redirect, %{to: to}}} =
               live(build_conn() |> Plug.Test.init_test_session(%{}), "/sign/#{ctx.token}/review")

      assert to == "/sign/#{ctx.token}"
    end

    test "sends a verification older than 30 minutes back too", ctx do
      stale = System.os_time(:second) - Requests.verification_seconds() - 1
      entry = %{"request_id" => ctx.request.id, "verified_at" => stale}
      conn = build_conn() |> Plug.Test.init_test_session(%{"remote_signing" => entry})

      assert {:error, {:redirect, %{to: "/sign/" <> _}}} =
               live(conn, "/sign/#{ctx.token}/review")
    end

    test "while the scope is switched off the page does not open", ctx do
      TestHost.set_enabled(ctx.scope_id, false)
      assert {:error, {:redirect, _}} = open(ctx)
    end
  end

  describe "consent" do
    test "shows the disclosure, refuses Continue without the box, then records consent",
         ctx do
      {:ok, view, html} = open(ctx)

      assert has_element?(view, "#signing-consent")
      assert has_element?(view, "#signing-paper")

      for paragraph <- Disclosure.paragraphs(ctx.config.disclosure.text) do
        assert html =~ Phoenix.HTML.html_escape(paragraph) |> Phoenix.HTML.safe_to_string()
      end

      view |> form("#signing-consent-form", consent: %{agree: "false"}) |> render_submit()
      assert has_element?(view, "#signing-error", "Tick the box")
      assert is_nil(reload(ctx.request).consented_at)

      consent(view)

      consented = reload(ctx.request)
      assert consented.consented_at
      assert consented.consent_sha256 == ctx.config.disclosure.sha256
      assert {:consent, _, _} = List.last(TestHost.recorded(ctx.scope_id, :audits))

      assert has_element?(view, "#signing-document[src='/sign/#{ctx.token}/document']")

      assert has_element?(
               view,
               "#signing-download[href='/sign/#{ctx.token}/document?download=1']"
             )
    end

    test "a signer who already consented opens at the review step", ctx do
      {:ok, _} = Requests.consent(ctx.config, ctx.request, %{})
      {:ok, view, _html} = open(ctx)

      assert has_element?(view, "#signing-review")
      refute has_element?(view, "#signing-consent")
    end
  end

  describe "signing" do
    setup ctx do
      {:ok, view, _html} = open(ctx)
      consent(view)
      %{view: view}
    end

    test "a typed name must match the name, ignoring case and spaces", ctx do
      ctx.view |> element("#signing-type-instead") |> render_click()

      ctx.view
      |> form("#signing-form", signature: %{name: "Mary Smith", typed_name: "Mary Smyth"})
      |> render_submit()

      assert has_element?(ctx.view, "#signing-error", "exactly as it appears above")
      assert reload(ctx.request).status == :pending

      ctx.view
      |> form("#signing-form", signature: %{name: "Mary  Smith", typed_name: " mary smith "})
      |> render_submit()

      assert has_element?(ctx.view, "#signing-done", "Signed. Test Agency has been told.")
      assert has_element?(ctx.view, "#signing-copy[href='/sign/#{ctx.token}/copy']")

      assert %Request{status: :signed} = reload(ctx.request)
      assert [signature] = TestHost.recorded(ctx.scope_id, :signatures)
      assert signature.input == %{signer_name: "Mary  Smith", method: :typed}
    end

    test "a name is 1 to 200 characters", ctx do
      ctx.view |> element("#signing-type-instead") |> render_click()
      long = String.duplicate("M", 201)

      ctx.view
      |> form("#signing-form", signature: %{name: long, typed_name: long})
      |> render_submit()

      assert has_element?(ctx.view, "#signing-error", "up to 200 characters")
    end

    test "a drawn signature signs with its image", ctx do
      assert has_element?(ctx.view, "#signing-pad[phx-hook='TestPad'][data-role='client']")

      ctx.view
      |> form("#signing-form", signature: %{name: "Mary Smith"})
      |> render_submit()

      assert has_element?(ctx.view, "#signing-error", "Draw your signature")

      ctx.view
      |> element("#signing-pad")
      |> render_hook("signature_captured", %{
        "image_data" => "data:image/png;base64," <> Base.encode64(@png)
      })

      ctx.view
      |> form("#signing-form", signature: %{name: "Mary Smith"})
      |> render_submit()

      assert has_element?(ctx.view, "#signing-done")
      assert [signature] = TestHost.recorded(ctx.scope_id, :signatures)
      assert signature.input == %{signer_name: "Mary Smith", method: :drawn, image: @png}
    end

    test "a drawing that is not a PNG, or over 50 KB, is refused", ctx do
      for data <- [
            "data:image/jpeg;base64," <> Base.encode64(@png),
            "data:image/png;base64," <> Base.encode64("not a png"),
            "data:image/png;base64," <> Base.encode64(@png <> :binary.copy(<<0>>, 50 * 1024))
          ] do
        ctx.view
        |> element("#signing-pad")
        |> render_hook("signature_captured", %{"image_data" => data})

        assert has_element?(ctx.view, "#signing-error", "couldn't be used")
      end
    end

    test "a document changed since the send supersedes the request", ctx do
      ctx.view |> element("#signing-type-instead") |> render_click()
      TestHost.put_subject(ctx.scope_id, "agreement", "a-1", hash: TestHost.hash("v2"))

      ctx.view
      |> form("#signing-form", signature: %{name: "Mary Smith", typed_name: "Mary Smith"})
      |> render_submit()

      assert has_element?(
               ctx.view,
               "#signing-dead",
               "This document was changed after it was sent. Ask Test Agency to send it again."
             )

      assert %Request{status: :superseded} = reload(ctx.request)
    end

    test "a role signed on another line answers it and supersedes the request", ctx do
      ctx.view |> element("#signing-type-instead") |> render_click()
      TestHost.put_signature(ctx.scope_id, {"agreement", "a-1", "client"})

      ctx.view
      |> form("#signing-form", signature: %{name: "Mary Smith", typed_name: "Mary Smith"})
      |> render_submit()

      assert has_element?(
               ctx.view,
               "#signing-dead",
               "This document was already signed for Client."
             )

      assert %Request{status: :superseded} = reload(ctx.request)
    end

    test "switched off at the submit, nothing is signed and the request stays pending", ctx do
      ctx.view |> element("#signing-type-instead") |> render_click()
      TestHost.set_enabled(ctx.scope_id, false)

      ctx.view
      |> form("#signing-form", signature: %{name: "Mary Smith", typed_name: "Mary Smith"})
      |> render_submit()

      assert has_element?(
               ctx.view,
               "#signing-dead",
               "This link can't be used. Ask Test Agency to send a new one."
             )

      assert %Request{status: :pending} = reload(ctx.request)
      assert TestHost.recorded(ctx.scope_id, :signatures) == []
    end

    test "a link a resend replaced signs nothing", ctx do
      {_token, hash} = Countersign.Token.generate()
      Repo.update_all(where(Request, id: ^ctx.request.id), set: [token_hash: hash])
      ctx.view |> element("#signing-type-instead") |> render_click()

      ctx.view
      |> form("#signing-form", signature: %{name: "Mary Smith", typed_name: "Mary Smith"})
      |> render_submit()

      assert has_element?(ctx.view, "#signing-dead")
      assert %Request{status: :pending} = reload(ctx.request)
    end

    test "a link a resend replaced declines nothing", ctx do
      {_token, hash} = Countersign.Token.generate()
      Repo.update_all(where(Request, id: ^ctx.request.id), set: [token_hash: hash])

      ctx.view |> element("#signing-paper") |> render_click()

      assert has_element?(ctx.view, "#signing-dead")
      assert %Request{status: :pending} = reload(ctx.request)
      assert TestHost.recorded(ctx.scope_id, :notifications) == []
    end

    test "while the scope is switched off a decline ends nothing", ctx do
      TestHost.set_enabled(ctx.scope_id, false)
      ctx.view |> element("#signing-decline") |> render_click()

      ctx.view
      |> form("#signing-decline-form", decline: %{reason: "No."})
      |> render_submit()

      assert has_element?(ctx.view, "#signing-dead")
      assert %Request{status: :pending} = reload(ctx.request)
    end

    test "a drawing pushed as bare base64 is taken, and a pad's own refusal is shown", ctx do
      ctx.view
      |> element("#signing-pad")
      |> render_hook("signature_error", %{"error" => "Signature is too complex."})

      assert has_element?(ctx.view, "#signing-error", "Signature is too complex.")

      ctx.view
      |> element("#signing-pad")
      |> render_hook("signature_captured", %{"image_data" => Base.encode64(@png)})

      ctx.view
      |> form("#signing-form", signature: %{name: "Mary Smith"})
      |> render_submit()

      assert has_element?(ctx.view, "#signing-done", "#{Request.copy_days()} days")

      assert [%{input: %{method: :drawn, image: @png}}] =
               TestHost.recorded(ctx.scope_id, :signatures)
    end
  end

  describe "declining" do
    test "decline with a reason ends the request and says the sender was told", ctx do
      {:ok, view, _html} = open(ctx)
      consent(view)

      view |> element("#signing-decline") |> render_click()

      view
      |> form("#signing-decline-form", decline: %{reason: "Not my plan."})
      |> render_submit()

      assert has_element?(view, "#signing-declined", "Test Agency has been told.")
      refute has_element?(view, "#signing-form")

      declined = reload(ctx.request)
      assert declined.status == :declined
      assert declined.decline_kind == :declined
      assert declined.decline_reason == "Not my plan."
      assert [{:decline, _}] = TestHost.recorded(ctx.scope_id, :notifications)
    end

    test "paper from the consent step ends the request as paper_requested", ctx do
      {:ok, view, _html} = open(ctx)
      view |> element("#signing-paper") |> render_click()

      assert has_element?(view, "#signing-declined", "Test Agency has been told.")
      assert %Request{status: :declined, decline_kind: :paper_requested} = reload(ctx.request)
    end
  end

  test "a document changed before the review step supersedes the request on opening", ctx do
    {:ok, _} = Requests.consent(ctx.config, ctx.request, %{})
    TestHost.put_subject(ctx.scope_id, "agreement", "a-1", signable: false)

    {:ok, view, _html} = open(ctx)

    assert has_element?(view, "#signing-dead", "This document was changed after it was sent.")
    assert %Request{status: :superseded} = reload(ctx.request)
  end
end
