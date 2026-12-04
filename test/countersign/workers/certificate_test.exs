defmodule Countersign.Workers.CertificateTest do
  use Countersign.DataCase, async: true

  import Ecto.Query, only: [where: 2]

  alias Countersign.Certificate
  alias Countersign.Request
  alias Countersign.Requests

  defmodule Worker do
    @moduledoc false
    use Countersign.Workers.Certificate, queue: :exports, max_attempts: 10

    @impl Countersign.Workers.Certificate
    def config, do: Countersign.TestHost.config()
  end

  @recipient %{
    role: "client",
    signer_name: "Mary Smith",
    signer_relationship: "Daughter",
    delivery_channel: "email",
    to_address: "mary.marker@example.com"
  }

  setup %{scope_id: scope_id} do
    TestHost.put_subject(scope_id, "agreement", "a-1")
    oban = {:oban, scope_id}
    start_supervised!({Oban, name: oban, repo: Countersign.Test.Repo, testing: :manual})
    config = TestHost.config(certificate_worker: Worker, oban: oban)
    ref = %{scope_id: scope_id, subject_type: "agreement", subject_id: "a-1"}
    %{config: config, ref: ref}
  end

  # Sent, sent again, a code verified twice (the second for a fresh session),
  # consent, a drawn signature.
  defp signed(%{config: config, ref: ref, scope_id: scope_id}) do
    {:ok, [request]} = Requests.send(config, ref, [@recipient])
    {:ok, request} = Requests.resend(config, request.id)

    request =
      Enum.reduce(1..2, request, fn _, request ->
        :ok = Requests.request_code(config, request)
        code = TestHost.last_code(scope_id, request.id)
        {:ok, verified} = Requests.verify_code(config, request, code)
        verified
      end)

    {:ok, consented} = Requests.consent(config, request, %{ip_address: "203.0.113.9"})

    {:ok, signed} =
      Requests.sign(config, consented, %{
        token: token(config, consented),
        signer_name: "Mary Smith",
        method: :drawn,
        image: <<137, 80, 78, 71, "IMAGE-MARKER">>,
        ip_address: "203.0.113.9",
        user_agent: "TestBrowser/1"
      })

    signed
  end

  defp token(config, request) do
    {:ok, url} = Requests.link_url(config, Repo.get!(Request, request.id))
    url |> String.split("/") |> List.last()
  end

  defp jobs, do: Repo.all(where(Oban.Job, worker: ^inspect(Worker)))

  defp perform(args), do: Worker.perform(%Oban.Job{args: args, attempt: 1, max_attempts: 10})

  test "signing enqueues one certificate job in the sign transaction", ctx do
    request = signed(ctx)

    assert [%Oban.Job{queue: "exports", max_attempts: 10, args: args}] = jobs()
    assert args == %{"request_id" => request.id, "scope_id" => ctx.scope_id}
  end

  test "no certificate worker configured, no job", ctx do
    signed(%{ctx | config: TestHost.config(oban: ctx.config.oban)})
    assert jobs() == []
  end

  test "the job stores the certificate once and pins it", ctx do
    request = signed(ctx)
    [%Oban.Job{args: args}] = jobs()

    assert :ok = perform(args)
    assert :ok = perform(args)

    assert [{id, "%PDF-1.7 test\n" <> html}] = TestHost.recorded(ctx.scope_id, :documents)
    assert id == request.id
    assert html =~ "Signing certificate"
    assert Repo.get!(Request, request.id).certificate_ref == "doc-#{request.id}"
  end

  test "a job naming another scope finds nothing and cancels", ctx do
    request = signed(ctx)
    other = Ecto.UUID.generate()

    assert {:cancel, :not_found} = perform(%{"request_id" => request.id, "scope_id" => other})
    assert TestHost.recorded(ctx.scope_id, :documents) == []
  end

  test "a busy store snoozes, a gone owner cancels, and neither pins", ctx do
    request = signed(ctx)
    [%Oban.Job{args: args}] = jobs()

    TestHost.set_store_result(ctx.scope_id, {:error, :busy})
    assert {:snooze, 30} = perform(args)

    TestHost.set_store_result(ctx.scope_id, {:cancel, :owner_not_found})
    assert {:cancel, :owner_not_found} = perform(args)

    TestHost.set_store_result(ctx.scope_id, {:error, :disk})
    assert {:error, :disk} = perform(args)

    assert is_nil(Repo.get!(Request, request.id).certificate_ref)
  end

  test "a request not signed cancels", ctx do
    {:ok, [request]} = Requests.send(ctx.config, ctx.ref, [@recipient])

    assert {:cancel, :not_signed} =
             perform(%{"request_id" => request.id, "scope_id" => ctx.scope_id})
  end

  test "the certificate holds the evidence and nothing of the address, image or content",
       ctx do
    request = signed(ctx)
    subject = TestHost.put_subject(ctx.scope_id, "agreement", "a-1")
    html = ctx.config |> Certificate.html(request, subject) |> IO.iodata_to_binary()

    assert html =~ "Test Agency"
    assert html =~ "Test agreement"
    assert html =~ request.content_sha256
    assert html =~ "Mary Smith"
    assert html =~ "Daughter"
    assert html =~ request.to_hint
    assert html =~ "Disclosure version 1"
    assert html =~ ctx.config.disclosure.sha256
    assert html =~ "Drawn on screen"
    assert html =~ "203.0.113.9"
    assert html =~ "TestBrowser/1"
    assert html =~ request.signature_ref

    assert [_, _] = request.verified_times
    assert [resent_at] = request.resent_times

    for at <- [request.inserted_at, resent_at, request.signed_at | request.verified_times],
        do: assert(html =~ Calendar.strftime(at, "%Y-%m-%d %H:%M:%S UTC"))

    refute html =~ "marker"
    refute html =~ "MARKER"
    refute html =~ "<img"
    refute html =~ ~r/https?:/
  end

  test "a verification racing the signature records nothing on the signed row", ctx do
    {:ok, [request]} = Requests.send(ctx.config, ctx.ref, [@recipient])
    :ok = Requests.request_code(ctx.config, request)
    code = TestHost.last_code(ctx.scope_id, request.id)
    {:ok, verified} = Requests.verify_code(ctx.config, request, code)
    {:ok, consented} = Requests.consent(ctx.config, verified, %{ip_address: "203.0.113.9"})

    # Another tab asks for a code on the still-pending struct, then this one signs.
    :ok = Requests.request_code(ctx.config, consented)
    late_code = TestHost.last_code(ctx.scope_id, request.id)

    {:ok, signed} =
      Requests.sign(ctx.config, consented, %{
        token: token(ctx.config, consented),
        signer_name: "Mary Smith",
        method: :typed,
        ip_address: "203.0.113.9",
        user_agent: "TestBrowser/1"
      })

    assert {:ok, %Request{status: :signed}} =
             Requests.verify_code(ctx.config, consented, late_code)

    row = Repo.get!(Request, request.id)
    assert row.verified_times == signed.verified_times
    assert row.verified_at == signed.verified_at
  end

  test "consent off, and resends from before version 2, are said as such", ctx do
    request = signed(ctx)
    subject = TestHost.put_subject(ctx.scope_id, "agreement", "a-1")

    request = %{
      request
      | consent_version: nil,
        consent_sha256: nil,
        resent_times: [],
        send_count: 3,
        verified_times: []
    }

    html = ctx.config |> Certificate.html(request, subject) |> IO.iodata_to_binary()

    refute html =~ "Disclosure version"
    assert html =~ "2 time(s) before times were recorded"
    assert html =~ Calendar.strftime(request.last_sent_at, "%Y-%m-%d %H:%M:%S UTC")
    assert length(Regex.scan(~r/not recorded/, html)) >= 2
  end

  test "a time zone shows each time locally as well as in UTC", ctx do
    request = signed(ctx)
    subject = TestHost.put_subject(ctx.scope_id, "agreement", "a-1")

    html =
      ctx.config
      |> Certificate.html(request, subject, time_zone: "Etc/UTC")
      |> IO.iodata_to_binary()

    assert html =~ Calendar.strftime(request.signed_at, "%B %-d, %Y")
    assert html =~ "UTC (" <> Calendar.strftime(request.signed_at, "%Y-%m-%d %H:%M:%S UTC")
  end

  test "prose wraps between words; only ids and hashes break anywhere", ctx do
    request = signed(ctx)
    subject = TestHost.put_subject(ctx.scope_id, "agreement", "a-1")
    html = ctx.config |> Certificate.html(request, subject) |> IO.iodata_to_binary()

    [td] = Regex.run(~r/td \{[^}]*\}/, html)
    [code] = Regex.run(~r/code \{[^}]*\}/, html)
    refute td =~ "break-all"
    assert td =~ "overflow-wrap: anywhere"
    assert td =~ "word-wrap: break-word"
    assert code =~ "word-break: break-all"
  end
end
