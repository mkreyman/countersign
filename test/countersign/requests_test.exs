defmodule Countersign.RequestsTest do
  use Countersign.DataCase, async: true

  import Ecto.Query

  alias Countersign.Code
  alias Countersign.Request
  alias Countersign.Requests

  @recipient %{
    role: "client",
    signer_name: "Mary Smith",
    signer_relationship: "self",
    delivery_channel: "email",
    to_address: "Mary.Smith@Example.com"
  }

  setup %{scope_id: scope_id} do
    subject = TestHost.put_subject(scope_id, "agreement", "a-1")
    ref = %{scope_id: scope_id, subject_type: "agreement", subject_id: "a-1", sent_by_ref: "u-1"}
    %{subject: subject, ref: ref}
  end

  describe "the smoke path" do
    test "send, open, request a code, verify it, consent and sign", ctx do
      %{config: config, scope_id: scope_id, ref: ref, subject: subject} = ctx

      assert {:ok, [request]} = Requests.send(config, ref, [@recipient])
      assert request.status == :pending
      assert request.content_sha256 == subject.hash
      assert request.to_hint == "m•••@example.com"
      refute request.to_address =~ "Mary"
      assert byte_size(request.token_hash) == 32

      assert [{"agreement", "a-1", true}] = TestHost.recorded(scope_id, :locks)

      assert :ok = Requests.deliver_link(config, request)

      assert [
               {:link, _, "Mary.Smith@Example.com", "https://sign.example.test/sign/" <> token,
                :initial}
             ] =
               TestHost.recorded(scope_id, :deliveries)

      assert {:ok, opened} = Requests.open(config, token)
      assert opened.id == request.id
      assert opened.opened_at

      assert :ok = Requests.request_code(config, opened)
      code = TestHost.last_code(scope_id, request.id)
      assert code =~ ~r/\A\d{6}\z/

      assert {:ok, verified} = Requests.verify_code(config, opened, code)
      assert verified.verified_at
      assert verified.verified_times == [verified.verified_at]

      assert {:ok, consented} = Requests.consent(config, verified, %{ip_address: "203.0.113.9"})
      assert consented.consent_version == 1
      assert consented.consent_sha256 == config.disclosure.sha256

      input = %{
        signer_name: "Mary Smith",
        method: :typed,
        ip_address: "203.0.113.9",
        user_agent: "TestBrowser/1",
        token: token
      }

      assert {:ok, signed} = Requests.sign(config, consented, input)
      assert signed.status == :signed
      assert signed.signature_ref == "sig-1"
      assert signed.sign_ip == "203.0.113.9"
      assert signed.sign_user_agent == "TestBrowser/1"
      assert signed.sign_method == :typed
      assert is_nil(signed.last_token_ciphertext)

      assert [signature] = TestHost.recorded(scope_id, :signatures)
      assert signature.line == {"agreement", "a-1", "client"}
      assert signature.input == %{signer_name: "Mary Smith", method: :typed}
      assert signature.meta == %{ip_address: "203.0.113.9", user_agent: "TestBrowser/1"}

      assert [_send, _sign_lock] = TestHost.recorded(scope_id, :locks)
      assert Enum.all?(TestHost.recorded(scope_id, :locks), fn {_, _, in_tx} -> in_tx end)

      events = scope_id |> TestHost.recorded(:audits) |> Enum.map(&elem(&1, 0))
      assert events == [:send, :consent, :sign]
      assert [{:sign, _}] = TestHost.recorded(scope_id, :notifications)

      assert {:error, {:unusable, %Request{status: :signed}}} = Requests.open(config, token)
    end
  end

  describe "send/3" do
    test "refuses a second pending request for the same role", %{config: config, ref: ref} do
      assert {:ok, [_]} = Requests.send(config, ref, [@recipient])
      assert {:error, {:request_open, "client"}} = Requests.send(config, ref, [@recipient])
    end

    test "inserts nothing when any recipient is invalid", %{config: config, ref: ref} do
      bad = %{@recipient | role: "representative", to_address: "not-an-email"}

      assert {:error, %Ecto.Changeset{} = changeset} =
               Requests.send(config, ref, [@recipient, bad])

      assert {"is not an email address", _} = changeset.errors[:to_address]
      assert Repo.aggregate(Request, :count) == 0
    end

    test "refuses a disabled scope, an unknown subject and an unsignable one", ctx do
      %{config: config, scope_id: scope_id, ref: ref} = ctx

      TestHost.put_subject(scope_id, "agreement", "void", signable: false)

      assert {:error, :not_found} =
               Requests.send(config, %{ref | subject_id: "missing"}, [@recipient])

      assert {:error, :not_signable} =
               Requests.send(config, %{ref | subject_id: "void"}, [@recipient])

      TestHost.set_enabled(scope_id, false)
      assert {:error, :disabled} = Requests.send(config, ref, [@recipient])
    end

    test "accepts a text recipient and masks the number", %{config: config, ref: ref} do
      sms = %{@recipient | delivery_channel: "sms", to_address: "+1 (303) 555-0142"}
      assert {:ok, [request]} = Requests.send(config, ref, [sms])
      assert request.delivery_channel == :sms
      assert request.to_hint == "•••-•••-0142"
    end
  end

  describe "open/2" do
    test "answers :not_found for a malformed or unknown token", %{config: config} do
      assert {:error, :not_found} = Requests.open(config, "nope")
      {token, _hash} = Countersign.Token.generate()
      assert {:error, :not_found} = Requests.open(config, token)
    end
  end

  describe "verify_code/3" do
    setup %{config: config, ref: ref} do
      {:ok, [request]} = Requests.send(config, ref, [@recipient])
      %{request: request}
    end

    test "refuses a wrong code and stops after five attempts", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      :ok = Requests.request_code(config, request)
      code = TestHost.last_code(scope_id, request.id)
      wrong = if code == "000000", do: "111111", else: "000000"

      for _ <- 1..5,
          do: assert({:error, :invalid_code} = Requests.verify_code(config, request, wrong))

      assert {:error, :too_many_attempts} = Requests.verify_code(config, request, code)
      assert [%Code{attempts: 5, consumed_at: nil}] = Repo.all(Code)
    end

    test "a code is single use", %{config: config, scope_id: scope_id, request: request} do
      :ok = Requests.request_code(config, request)
      code = TestHost.last_code(scope_id, request.id)

      assert {:ok, _} = Requests.verify_code(config, request, code)
      assert {:error, :invalid_code} = Requests.verify_code(config, request, code)
    end

    test "answers :invalid_code when no code was issued", %{config: config, request: request} do
      assert {:error, :invalid_code} = Requests.verify_code(config, request, "123456")
    end
  end

  describe "sign/3" do
    setup %{config: config, scope_id: scope_id, ref: ref} do
      {:ok, [request]} = Requests.send(config, ref, [@recipient])
      :ok = Requests.request_code(config, request)

      {:ok, request} =
        Requests.verify_code(config, request, TestHost.last_code(scope_id, request.id))

      %{request: request}
    end

    test "refuses before consent", %{config: config, request: request} do
      assert {:error, :not_consented} =
               Requests.sign(config, request, typed(config, request))
    end

    test "supersedes the request when the subject changed since the send", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      {:ok, request} = Requests.consent(config, request, %{})
      TestHost.put_subject(scope_id, "agreement", "a-1", hash: TestHost.hash("v2"))

      assert {:error, :changed} =
               Requests.sign(config, request, typed(config, request))

      assert %Request{status: :superseded} = Repo.get!(Request, request.id)
      assert TestHost.recorded(scope_id, :signatures) == []
      assert {:supersede, _, _} = List.last(TestHost.recorded(scope_id, :audits))
      assert [{:supersede, _}] = TestHost.recorded(scope_id, :notifications)
    end

    test "supersedes the request when the line is already signed", ctx do
      %{config: config, scope_id: scope_id, request: request, ref: ref} = ctx
      {:ok, request} = Requests.consent(config, request, %{})

      TestHost.put_signature(scope_id, {ref.subject_type, ref.subject_id, "client"})

      assert {:error, :already_signed} =
               Requests.sign(config, request, typed(config, request))

      assert %Request{status: :superseded} = Repo.get!(Request, request.id)
    end
  end

  describe "a permanent delivery failure" do
    setup %{config: config, ref: ref} do
      {:ok, [request]} = Requests.send(config, ref, [@recipient])
      %{request: request}
    end

    test "fails the link's request, audits and notifies it, and frees the role", ctx do
      %{config: config, scope_id: scope_id, ref: ref, request: request} = ctx
      TestHost.set_delivery_result(scope_id, {:error, {:permanent, :bounced}})

      assert {:error, {:permanent, :bounced}} = Requests.deliver_link(config, request)

      failed = Repo.get!(Request, request.id)
      assert failed.status == :failed
      assert failed.failed_reason == ":bounced"
      assert is_nil(failed.last_token_ciphertext)
      assert {:fail, _, %{}} = List.last(TestHost.recorded(scope_id, :audits))
      assert [{:fail, _}] = TestHost.recorded(scope_id, :notifications)

      TestHost.set_delivery_result(scope_id, :ok)
      assert {:ok, [_new]} = Requests.send(config, ref, [@recipient])
    end

    test "of a code fails the request too", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      TestHost.set_delivery_result(scope_id, {:error, {:permanent, :opted_out}})

      assert {:error, {:permanent, :opted_out}} = Requests.request_code(config, request)
      assert %Request{status: :failed} = Repo.get!(Request, request.id)
    end

    test "is reported once, and a retry changes nothing", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      TestHost.set_delivery_result(scope_id, {:error, :retry})
      assert {:error, :retry} = Requests.request_code(config, request)
      assert %Request{status: :pending} = Repo.get!(Request, request.id)

      TestHost.set_delivery_result(scope_id, {:error, {:permanent, :bounced}})
      assert {:error, {:permanent, :bounced}} = Requests.deliver_link(config, request)
      assert {:error, :no_token} = Requests.deliver_link(config, Repo.get!(Request, request.id))
      assert {:error, :unusable} = Requests.request_code(config, Repo.get!(Request, request.id))
      assert [{:fail, _}] = TestHost.recorded(scope_id, :notifications)
    end
  end

  describe "a verification" do
    setup %{config: config, scope_id: scope_id, ref: ref} do
      {:ok, [request]} = Requests.send(config, ref, [@recipient])
      :ok = Requests.request_code(config, request)

      {:ok, request} =
        Requests.verify_code(config, request, TestHost.last_code(scope_id, request.id))

      %{request: request}
    end

    test "older than verification_seconds/0 no longer lets the signer consent or sign", ctx do
      %{config: config, request: request} = ctx
      {:ok, consented} = Requests.consent(config, request, %{})

      stale =
        DateTime.add(DateTime.utc_now(), -(Requests.verification_seconds() + 60), :second)

      Repo.update_all(from(r in Request, where: r.id == ^request.id), set: [verified_at: stale])

      assert {:error, :not_verified} = Requests.consent(config, request, %{})

      assert {:error, :not_verified} =
               Requests.sign(config, consented, typed(config, consented))
    end

    test "consent re-reads the row, so a request superseded since it was loaded is refused",
         ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      {:ok, consented} = Requests.consent(config, request, %{})
      TestHost.put_subject(scope_id, "agreement", "a-1", hash: TestHost.hash("v2"))
      {:error, :changed} = Requests.sign(config, consented, typed(config, consented))

      assert {:error, :unusable} = Requests.consent(config, request, %{})
      assert %Request{status: :superseded} = Repo.get!(Request, request.id)
    end
  end

  test "link_url/2 follows the configured sign_path", %{config: config, ref: ref} do
    {:ok, [request]} = Requests.send(config, ref, [@recipient])
    custom = TestHost.config(sign_path: "/e-sign/")

    assert {:ok, "https://sign.example.test/e-sign/" <> token} =
             Requests.link_url(custom, request)

    assert {:ok, _} = Requests.open(custom, token)
  end

  test "consent/3 refuses without a disclosure or before a verified code", ctx do
    %{config: config, ref: ref} = ctx
    {:ok, [request]} = Requests.send(config, ref, [@recipient])

    assert {:error, :not_verified} = Requests.consent(config, request, %{})

    assert {:error, :no_disclosure} =
             Requests.consent(TestHost.config(disclosure: nil), request, %{})
  end

  describe "sign/3's own checks" do
    setup %{config: config, scope_id: scope_id, ref: ref} do
      {:ok, [request]} = Requests.send(config, ref, [@recipient])
      :ok = Requests.request_code(config, request)

      {:ok, request} =
        Requests.verify_code(config, request, TestHost.last_code(scope_id, request.id))

      {:ok, request} = Requests.consent(config, request, %{})
      %{request: request}
    end

    test "a token other than the row's signs nothing", %{config: config, request: request} do
      {other_token, _hash} = Countersign.Token.generate()
      input = %{signer_name: "M", method: :typed, token: other_token}

      assert {:error, :unusable} = Requests.sign(config, request, input)
      assert %Request{status: :pending} = Repo.get!(Request, request.id)
    end

    test "while the scope is switched off nothing is signed and the request stays pending",
         ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      TestHost.set_enabled(scope_id, false)

      assert {:error, :disabled} = Requests.sign(config, request, typed(config, request))
      assert %Request{status: :pending} = Repo.get!(Request, request.id)
      assert TestHost.recorded(scope_id, :signatures) == []
    end

    test "a subject no longer signable supersedes the request", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      TestHost.put_subject(scope_id, "agreement", "a-1", signable: false)

      assert {:error, :changed} = Requests.sign(config, request, typed(config, request))
      assert %Request{status: :superseded} = Repo.get!(Request, request.id)
    end
  end

  describe "decline/4" do
    setup %{config: config, scope_id: scope_id, ref: ref} do
      {:ok, [request]} = Requests.send(config, ref, [@recipient])
      :ok = Requests.request_code(config, request)

      {:ok, request} =
        Requests.verify_code(config, request, TestHost.last_code(scope_id, request.id))

      %{request: request}
    end

    test "ends the request with its kind and reason, audits and notifies", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx

      assert {:ok, declined} =
               Requests.decline(config, request, :declined, %{
                 token: token(config, request),
                 reason: "  Not my plan.  ",
                 ip_address: "203.0.113.9"
               })

      assert declined.status == :declined
      assert declined.decline_kind == :declined
      assert declined.decline_reason == "Not my plan."
      assert declined.declined_at
      assert is_nil(declined.last_token_ciphertext)

      assert {:decline, _, %{ip_address: "203.0.113.9"}} =
               List.last(TestHost.recorded(scope_id, :audits))

      assert [{:decline, _}] = TestHost.recorded(scope_id, :notifications)
    end

    test "a paper request keeps no reason", %{config: config, request: request} do
      assert {:ok, declined} =
               Requests.decline(config, request, :paper_requested, %{
                 token: token(config, request),
                 reason: " "
               })

      assert declined.decline_kind == :paper_requested
      assert is_nil(declined.decline_reason)
    end

    test "refuses a reason over 1000 characters and an unverified request", ctx do
      %{config: config, ref: ref, request: request} = ctx

      assert {:error, :reason_too_long} =
               Requests.decline(config, request, :declined, %{
                 token: token(config, request),
                 reason: String.duplicate("x", 1001)
               })

      assert %Request{status: :pending} = Repo.get!(Request, request.id)

      {:ok, [other]} =
        Requests.send(config, %{ref | subject_id: "a-1"}, [%{@recipient | role: "witness"}])

      assert {:error, :not_verified} =
               Requests.decline(config, other, :declined, %{token: token(config, other)})
    end

    test "a token other than the row's declines nothing", %{config: config, request: request} do
      {other_token, _hash} = Countersign.Token.generate()

      assert {:error, :unusable} =
               Requests.decline(config, request, :paper_requested, %{token: other_token})

      assert %Request{status: :pending} = Repo.get!(Request, request.id)
    end

    test "while the scope is switched off nothing is declined and nobody is told", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      TestHost.set_enabled(scope_id, false)

      assert {:error, :disabled} =
               Requests.decline(config, request, :declined, %{token: token(config, request)})

      assert %Request{status: :pending} = Repo.get!(Request, request.id)
      assert TestHost.recorded(scope_id, :notifications) == []
    end

    test "a declined request can no longer be signed or declined", ctx do
      %{config: config, request: request} = ctx
      token = token(config, request)
      {:ok, _} = Requests.decline(config, request, :declined, %{token: token})

      assert {:error, :unusable} =
               Requests.decline(config, request, :paper_requested, %{token: token})

      assert {:error, :unusable} = Requests.consent(config, request, %{})
    end
  end

  describe "review/2 and copy_subject/2" do
    setup %{config: config, scope_id: scope_id, ref: ref} do
      {:ok, [request]} = Requests.send(config, ref, [@recipient])
      :ok = Requests.request_code(config, request)

      {:ok, request} =
        Requests.verify_code(config, request, TestHost.last_code(scope_id, request.id))

      %{request: request}
    end

    test "answers the subject while it is the one that was sent", ctx do
      %{config: config, request: request, subject: subject} = ctx
      assert {:ok, ^subject} = Requests.review(config, request)
      assert %Request{status: :pending} = Repo.get!(Request, request.id)
    end

    test "supersedes a request whose subject changed or was voided", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      TestHost.put_subject(scope_id, "agreement", "a-1", signable: false)

      assert {:error, :changed} = Requests.review(config, request)
      assert %Request{status: :superseded} = Repo.get!(Request, request.id)
      assert [{:supersede, _}] = TestHost.recorded(scope_id, :notifications)
      assert {:error, :unusable} = Requests.review(config, request)
    end

    test "the copy opens only for a signed request inside its window", ctx do
      %{config: config, request: request, subject: subject} = ctx
      assert {:error, :unusable} = Requests.copy_subject(config, request)

      {:ok, consented} = Requests.consent(config, request, %{})
      {:ok, signed} = Requests.sign(config, consented, typed(config, consented))
      assert {:ok, ^subject} = Requests.copy_subject(config, signed)

      old = %{signed | signed_at: DateTime.add(DateTime.utc_now(), -31, :day)}
      assert {:error, :unusable} = Requests.copy_subject(config, old)
    end
  end

  # A typed signature, carrying the token the request's link was sent with.
  defp typed(config, request),
    do: %{signer_name: "M", method: :typed, token: token(config, request)}

  defp token(config, request) do
    {:ok, url} = Requests.link_url(config, Repo.get!(Request, request.id))
    url |> String.split("/") |> List.last()
  end
end
