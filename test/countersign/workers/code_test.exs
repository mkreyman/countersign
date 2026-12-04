defmodule Countersign.Workers.CodeTest do
  use Countersign.DataCase, async: true

  import Ecto.Query, only: [where: 2]

  alias Countersign.Code
  alias Countersign.Request
  alias Countersign.Requests

  defmodule Worker do
    @moduledoc false
    use Countersign.Workers.Code, queue: :notifications, max_attempts: 3

    @impl Countersign.Workers.Code
    def config, do: Countersign.TestHost.config()
  end

  @recipient %{
    role: "client",
    signer_name: "Mary Smith",
    delivery_channel: "email",
    to_address: "mary@example.com"
  }

  setup %{config: config, scope_id: scope_id} do
    TestHost.put_subject(scope_id, "agreement", "a-1")
    ref = %{scope_id: scope_id, subject_type: "agreement", subject_id: "a-1"}
    {:ok, [request]} = Requests.send(config, ref, [@recipient])

    oban = {:oban, scope_id}
    start_supervised!({Oban, name: oban, repo: Countersign.Test.Repo, testing: :manual})

    %{request: request, queued: TestHost.config(code_worker: Worker, oban: oban)}
  end

  defp jobs, do: Repo.all(where(Oban.Job, worker: ^inspect(Worker)))

  defp job(%Oban.Job{args: args}, attempt \\ 1),
    do: %Oban.Job{args: args, attempt: attempt, max_attempts: 3}

  defp codes(request), do: Repo.all(where(Code, signing_request_id: ^request.id))

  test "with a code worker, the code is written and its job queued, and nothing sent yet", ctx do
    assert :ok = Requests.request_code(ctx.queued, ctx.request)

    assert [code] = codes(ctx.request)
    assert [queued] = jobs()

    assert queued.args == %{
             "code_id" => code.id,
             "request_id" => ctx.request.id,
             "scope_id" => ctx.scope_id
           }

    refute inspect(queued.args) =~ ~r/\b\d{6}\b/
    refute TestHost.last_code(ctx.scope_id, ctx.request.id)
  end

  test "the job delivers the code it names, decrypted", ctx do
    :ok = Requests.request_code(ctx.queued, ctx.request)
    [queued] = jobs()

    assert :ok = Worker.perform(job(queued))
    code = TestHost.last_code(ctx.scope_id, ctx.request.id)
    assert {:ok, _verified} = Requests.verify_code(ctx.config, ctx.request, code)
  end

  test "a code expired before the job runs sends nothing", ctx do
    :ok = Requests.request_code(ctx.queued, ctx.request)
    [queued] = jobs()
    past = DateTime.add(DateTime.utc_now(), -1, :second)
    Repo.update_all(where(Code, signing_request_id: ^ctx.request.id), set: [expires_at: past])

    assert :ok = Worker.perform(job(queued))
    refute TestHost.last_code(ctx.scope_id, ctx.request.id)
  end

  test "a code already used before the job runs is not sent again", ctx do
    :ok = Requests.request_code(ctx.queued, ctx.request)
    [queued] = jobs()
    now = DateTime.utc_now()
    Repo.update_all(where(Code, signing_request_id: ^ctx.request.id), set: [consumed_at: now])

    assert :ok = Worker.perform(job(queued))
    refute TestHost.last_code(ctx.scope_id, ctx.request.id)
  end

  test "a scope switched off before the job runs sends nothing", ctx do
    :ok = Requests.request_code(ctx.queued, ctx.request)
    [queued] = jobs()
    TestHost.set_enabled(ctx.scope_id, false)

    assert :ok = Worker.perform(job(queued))
    refute TestHost.last_code(ctx.scope_id, ctx.request.id)
    assert Repo.get!(Request, ctx.request.id).status == :pending
  end

  test "a request revoked before the job runs sends nothing", ctx do
    :ok = Requests.request_code(ctx.queued, ctx.request)
    [queued] = jobs()
    Repo.update_all(where(Request, id: ^ctx.request.id), set: [status: :revoked])

    assert :ok = Worker.perform(job(queued))
    refute TestHost.last_code(ctx.scope_id, ctx.request.id)
  end

  test "retries, then gives up on the last attempt without failing the request", ctx do
    :ok = Requests.request_code(ctx.queued, ctx.request)
    [queued] = jobs()
    TestHost.set_delivery_result(ctx.scope_id, {:error, :retry})

    assert {:error, :retry} = Worker.perform(job(queued, 1))
    assert {:cancel, :max_attempts} = Worker.perform(job(queued, 3))
    assert Repo.get!(Request, ctx.request.id).status == :pending
  end

  test "a permanent failure cancels and fails the pending request", ctx do
    :ok = Requests.request_code(ctx.queued, ctx.request)
    [queued] = jobs()
    TestHost.set_delivery_result(ctx.scope_id, {:error, {:permanent, :bounce}})

    assert {:cancel, {:permanent, :bounce}} = Worker.perform(job(queued))
    assert Repo.get!(Request, ctx.request.id).status == :failed
  end

  test "a job naming another scope finds nothing", ctx do
    :ok = Requests.request_code(ctx.queued, ctx.request)
    [queued] = jobs()
    foreign = %Oban.Job{job(queued) | args: %{queued.args | "scope_id" => Ecto.UUID.generate()}}

    assert :ok = Worker.perform(foreign)
    refute TestHost.last_code(ctx.scope_id, ctx.request.id)
  end
end
