defmodule Countersign.SweepTest do
  use Countersign.DataCase, async: true

  import Ecto.Query

  alias Countersign.Request
  alias Countersign.Requests
  alias Countersign.Workers.Daily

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

  defp sent_days_ago(request, days) do
    at = DateTime.add(DateTime.utc_now(), -days, :day)
    Repo.update_all(from(r in Request, where: r.id == ^request.id), set: [last_sent_at: at])
  end

  defp enqueue_to(pid) do
    fn request ->
      send(pid, {:reminder, request.id})
      :ok
    end
  end

  defp run(config, args \\ %{}), do: Daily.run(config, enqueue_to(self()), args)

  defp reload(request), do: Repo.get!(Request, request.id)

  describe "reminders" do
    test "one reminder for a request sent reminder_days ago, then none", ctx do
      sent_days_ago(ctx.request, 3)

      assert {:ok, %{reminded: 1, expired: 0}} = run(ctx.config)
      assert_received {:reminder, id} when id == ctx.request.id
      assert %DateTime{} = reload(ctx.request).reminded_at

      assert {:ok, %{reminded: 0}} = run(ctx.config)
      refute_received {:reminder, _}
    end

    test "a request sent more recently is not reminded yet", ctx do
      sent_days_ago(ctx.request, 2)
      assert {:ok, %{reminded: 0}} = run(ctx.config)
      assert reload(ctx.request).reminded_at == nil
    end

    test "reminder days 0 sends none", ctx do
      TestHost.set_reminder_days(ctx.scope_id, 0)
      sent_days_ago(ctx.request, 10)
      assert {:ok, %{reminded: 0}} = run(ctx.config)
    end

    test "a scope switched off gets none, and its reminder goes out once it is back on", ctx do
      sent_days_ago(ctx.request, 4)
      TestHost.set_enabled(ctx.scope_id, false)

      assert {:ok, %{reminded: 0}} = run(ctx.config)
      assert reload(ctx.request).reminded_at == nil

      TestHost.set_enabled(ctx.scope_id, true)
      assert {:ok, %{reminded: 1}} = run(ctx.config)
    end

    test "a request no longer pending is not reminded", ctx do
      sent_days_ago(ctx.request, 4)
      {:ok, _} = Requests.revoke(ctx.config, ctx.request.id, "Wrong address")
      assert {:ok, %{reminded: 0}} = run(ctx.config)
    end

    test "an enqueue that does not answer :ok rolls the reminder back", ctx do
      sent_days_ago(ctx.request, 4)

      assert_raise ArgumentError, ~r/not :ok/, fn ->
        Daily.run(ctx.config, fn _request -> {:error, :down} end)
      end

      assert reload(ctx.request).reminded_at == nil
    end

    test "the job's now arg is the sweep's clock", ctx do
      later = DateTime.utc_now() |> DateTime.add(3, :day) |> DateTime.to_iso8601()
      assert {:ok, %{reminded: 1}} = run(ctx.config, %{"now" => later})
    end
  end

  describe "expiry" do
    test "a pending request past its expiry is expired, its token cleared, and reported",
         ctx do
      later = DateTime.utc_now() |> DateTime.add(15, :day) |> DateTime.to_iso8601()

      assert {:ok, %{reminded: 0, expired: 1}} = run(ctx.config, %{"now" => later})

      expired = reload(ctx.request)
      assert expired.status == :expired
      assert expired.last_token_ciphertext == nil
      assert {:expire, ctx.request.id, %{}} in TestHost.recorded(ctx.scope_id, :audits)
      assert {:expire, ctx.request.id} in TestHost.recorded(ctx.scope_id, :notifications)

      assert {:ok, %{expired: 0}} = run(ctx.config, %{"now" => later})
    end

    test "expiry runs while the scope is switched off", ctx do
      TestHost.set_enabled(ctx.scope_id, false)
      later = DateTime.utc_now() |> DateTime.add(15, :day) |> DateTime.to_iso8601()

      assert {:ok, %{expired: 1}} = run(ctx.config, %{"now" => later})
    end

    test "expiry runs before reminders, so a failing enqueue cannot hold it back", ctx do
      {:ok, [due]} =
        Requests.send(
          ctx.config,
          %{scope_id: ctx.scope_id, subject_type: "agreement", subject_id: "a-1"},
          [%{@recipient | role: "witness"}]
        )

      sent_days_ago(due, 4)
      past = DateTime.add(DateTime.utc_now(), -1, :minute)
      Repo.update_all(from(r in Request, where: r.id == ^ctx.request.id), set: [expires_at: past])

      assert_raise ArgumentError, fn -> Daily.run(ctx.config, fn _ -> {:error, :down} end) end
      assert reload(ctx.request).status == :expired
    end

    test "a request not yet at its expiry stays pending", ctx do
      assert {:ok, %{expired: 0}} = run(ctx.config)
      assert reload(ctx.request).status == :pending
    end
  end
end
