defmodule Countersign.Workers.DeliveryTest do
  use Countersign.DataCase, async: true

  import Ecto.Query, only: [where: 2]

  alias Countersign.Request
  alias Countersign.Requests

  defmodule Worker do
    @moduledoc false
    use Countersign.Workers.Delivery, queue: :notifications, max_attempts: 5

    @impl Countersign.Workers.Delivery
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
    %{request: request}
  end

  defp job(request, opts \\ []) do
    changeset = Worker.job(request, Keyword.take(opts, [:reminder]))

    %Oban.Job{
      args: changeset.changes.args,
      attempt: Keyword.get(opts, :attempt, 1),
      max_attempts: 5
    }
  end

  defp links(scope_id),
    do:
      for(
        {:link, id, _address, _url, kind} <- TestHost.recorded(scope_id, :deliveries),
        do: {id, kind}
      )

  defp reload(request), do: Repo.get!(Request, request.id)

  test "job/2: the args name the request, its scope and send count, never the token", ctx do
    changeset = Worker.job(ctx.request, reminder: true)

    assert changeset.changes.args == %{
             "request_id" => ctx.request.id,
             "scope_id" => ctx.scope_id,
             "send_count" => 1,
             "reminder" => true
           }

    assert changeset.changes.queue == "notifications"
    assert changeset.changes.max_attempts == 5
    assert changeset.changes.unique.keys == [:request_id, :send_count, :reminder]
  end

  test "a pending request's link is delivered; the reminder job delivers a reminder", ctx do
    assert :ok = Worker.perform(job(ctx.request))
    assert :ok = Worker.perform(job(ctx.request, reminder: true))
    assert links(ctx.scope_id) == [{ctx.request.id, :initial}, {ctx.request.id, :reminder}]
  end

  test "a request no longer pending, or of another scope, sends nothing", ctx do
    other = %Oban.Job{
      job(ctx.request)
      | args: %{job(ctx.request).args | "scope_id" => Ecto.UUID.generate()}
    }

    assert :ok = Worker.perform(other)

    {:ok, _} = Requests.revoke(ctx.config, ctx.request.id, "Wrong address")
    assert :ok = Worker.perform(job(ctx.request))
    assert links(ctx.scope_id) == []
  end

  test "a job written before a resend drops itself, even on its last attempt", ctx do
    TestHost.set_delivery_result(ctx.scope_id, {:error, :retry})
    stale = job(ctx.request, attempt: 5)
    stale_reminder = job(ctx.request, reminder: true)
    {:ok, _resent} = Requests.resend(ctx.config, ctx.request.id)

    assert :ok = Worker.perform(stale)
    assert :ok = Worker.perform(stale_reminder)
    assert links(ctx.scope_id) == []
    assert reload(ctx.request).status == :pending
  end

  test "a request past its expiry, not yet swept, sends nothing", ctx do
    past = DateTime.add(DateTime.utc_now(), -1, :minute)
    Repo.update_all(where(Request, id: ^ctx.request.id), set: [expires_at: past])

    assert :ok = Worker.perform(job(ctx.request))
    assert links(ctx.scope_id) == []
  end

  test "while the scope is switched off it snoozes an hour and sends nothing", ctx do
    TestHost.set_enabled(ctx.scope_id, false)
    assert {:snooze, 3600} = Worker.perform(job(ctx.request))
    assert {:snooze, 3600} = Worker.perform(job(ctx.request, reminder: true))
    assert links(ctx.scope_id) == []
    assert reload(ctx.request).status == :pending
  end

  test "a transient failure retries, and on the last attempt fails the request", ctx do
    TestHost.set_delivery_result(ctx.scope_id, {:error, :retry})

    assert {:error, :retry} = Worker.perform(job(ctx.request, attempt: 4))
    assert reload(ctx.request).status == :pending

    assert {:cancel, :max_attempts} = Worker.perform(job(ctx.request, attempt: 5))
    failed = reload(ctx.request)
    assert failed.status == :failed
    assert failed.failed_reason == ":max_attempts"
    assert {:fail, ctx.request.id} in TestHost.recorded(ctx.scope_id, :notifications)
  end

  test "a permanent failure fails the request and cancels", ctx do
    TestHost.set_delivery_result(ctx.scope_id, {:error, {:permanent, :bounced}})

    assert {:cancel, {:permanent, :bounced}} = Worker.perform(job(ctx.request))
    assert reload(ctx.request).status == :failed
    assert reload(ctx.request).failed_reason == ":bounced"
  end
end
