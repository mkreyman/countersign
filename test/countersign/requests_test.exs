defmodule Countersign.RequestsTest do
  use Countersign.DataCase, async: true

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

      assert {:ok, consented} = Requests.consent(config, verified, %{ip_address: "203.0.113.9"})
      assert consented.consent_version == 1
      assert consented.consent_sha256 == config.disclosure.sha256

      input = %{
        signer_name: "Mary Smith",
        method: :typed,
        ip_address: "203.0.113.9",
        user_agent: "TestBrowser/1"
      }

      assert {:ok, signed} = Requests.sign(config, consented, input)
      assert signed.status == :signed
      assert signed.signature_ref == "sig-1"
      assert signed.sign_ip == "203.0.113.9"
      assert signed.sign_user_agent == "TestBrowser/1"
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
               Requests.sign(config, request, %{signer_name: "M", method: :typed})
    end

    test "supersedes the request when the subject changed since the send", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      {:ok, request} = Requests.consent(config, request, %{})
      TestHost.put_subject(scope_id, "agreement", "a-1", hash: TestHost.hash("v2"))

      assert {:error, :changed} =
               Requests.sign(config, request, %{signer_name: "M", method: :typed})

      assert %Request{status: :superseded} = Repo.get!(Request, request.id)
      assert TestHost.recorded(scope_id, :signatures) == []
    end

    test "rolls back when the line is already signed", ctx do
      %{config: config, scope_id: scope_id, request: request, ref: ref} = ctx
      {:ok, request} = Requests.consent(config, request, %{})

      TestHost.put_signature(scope_id, {ref.subject_type, ref.subject_id, "client"})

      assert {:error, :already_signed} =
               Requests.sign(config, request, %{signer_name: "M", method: :typed})

      assert %Request{status: :pending} = Repo.get!(Request, request.id)
    end
  end

  test "consent/3 refuses without a disclosure or before a verified code", ctx do
    %{config: config, ref: ref} = ctx
    {:ok, [request]} = Requests.send(config, ref, [@recipient])

    assert {:error, :not_verified} = Requests.consent(config, request, %{})

    assert {:error, :no_disclosure} =
             Requests.consent(TestHost.config(disclosure: nil), request, %{})
  end
end
