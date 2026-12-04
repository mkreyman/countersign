defmodule Countersign.SenderTest do
  @moduledoc """
  The sender's side of `Countersign.Requests`: the send hooks, `resend/3`,
  `revoke/4`, `supersede/4`, and the reads `get_by_token/2`, `list/3` and
  `count/2`.
  """
  use Countersign.DataCase, async: true

  import Ecto.Query

  alias Countersign.Request
  alias Countersign.Requests

  @recipient %{
    role: "client",
    signer_name: "Mary Smith",
    delivery_channel: "email",
    to_address: "mary@example.com"
  }

  @rep %{@recipient | role: "representative", to_address: "rep@example.com"}

  setup %{scope_id: scope_id} do
    TestHost.put_subject(scope_id, "agreement", "a-1")
    %{ref: %{scope_id: scope_id, subject_type: "agreement", subject_id: "a-1"}}
  end

  defp token(config, request) do
    {:ok, url} = Requests.link_url(config, request)
    url |> String.split("/") |> List.last()
  end

  defp events(scope_id, key), do: Enum.map(TestHost.recorded(scope_id, key), &elem(&1, 0))

  describe "send/4 hooks" do
    test "before_insert runs after the lock and can refuse, writing nothing", ctx do
      %{config: config, scope_id: scope_id, ref: ref} = ctx

      hook = fn subject ->
        send(self(), {:before, subject.id, TestHost.recorded(scope_id, :locks)})
        {:error, :envelope_open}
      end

      assert {:error, :envelope_open} =
               Requests.send(config, ref, [@recipient], before_insert: hook)

      assert_received {:before, "a-1", [{"agreement", "a-1", true}]}
      assert Repo.aggregate(Request, :count) == 0
      assert TestHost.recorded(scope_id, :audits) == []
    end

    test "after_insert sees the inserted requests, and its error rolls them back", ctx do
      %{config: config, ref: ref} = ctx

      assert {:ok, [request]} =
               Requests.send(config, ref, [@recipient],
                 after_insert: fn [r] ->
                   send(self(), {:after, r.id})
                   :ok
                 end
               )

      assert_received {:after, id} when id == request.id

      assert {:error, :queue_down} =
               Requests.send(config, ref, [@rep], after_insert: fn _ -> {:error, :queue_down} end)

      assert Repo.aggregate(Request, :count) == 1
    end
  end

  describe "a hook's answer" do
    test "other than :ok or {:error, _} raises rather than becoming the result", ctx do
      %{config: config, ref: ref} = ctx

      assert_raise ArgumentError, ~r/:after_insert hook must answer :ok/, fn ->
        Requests.send(config, ref, [@recipient], after_insert: fn _ -> {:ok, :job} end)
      end

      assert Repo.aggregate(Request, :count) == 0
    end
  end

  describe "resend/3" do
    setup %{config: config, ref: ref} do
      {:ok, [request]} = Requests.send(config, ref, [@recipient])
      %{request: request}
    end

    test "mints a new token, the old one stops resolving, and counts the send", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      old = token(config, request)

      assert {:ok, resent} = Requests.resend(config, request.id)
      assert resent.status == :pending
      assert resent.send_count == 2
      assert resent.resent_times == [resent.last_sent_at]
      assert is_nil(Requests.get_by_token(config, old))
      assert Requests.get_by_token(config, token(config, resent)).id == request.id
      assert {:error, :not_found} = Requests.open(config, old)
      assert :resend in events(scope_id, :audits)
    end

    test "starts the signer over: a code sent for the old link and the reminder are gone", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      :ok = Requests.request_code(config, request)
      old_code = TestHost.last_code(scope_id, request.id)

      Repo.update_all(from(r in Request, where: r.id == ^request.id),
        set: [reminded_at: DateTime.utc_now()]
      )

      assert {:ok, resent} = Requests.resend(config, request.id)
      assert is_nil(resent.reminded_at)
      assert {:error, :invalid_code} = Requests.verify_code(config, resent, old_code)
    end

    test "stops after five sends", %{config: config, request: request} do
      for n <- 2..5, do: assert({:ok, %{send_count: ^n}} = Requests.resend(config, request.id))
      assert {:error, :resend_limit} = Requests.resend(config, request.id)
      assert {:error, :resend_limit} = Requests.resend(config, request.id, max_sends: 5)
      assert {:ok, %{send_count: 6}} = Requests.resend(config, request.id, max_sends: 6)
    end

    test "supersedes, and commits that, when the subject changed since the send", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      TestHost.put_subject(scope_id, "agreement", "a-1", hash: TestHost.hash("v2"))

      assert {:error, :superseded} = Requests.resend(config, request.id)
      assert %Request{status: :superseded, send_count: 1} = Repo.get!(Request, request.id)
      assert [{:supersede, _}] = TestHost.recorded(scope_id, :notifications)
    end

    test "re-opens a failed or expired request, and refuses a finished one", ctx do
      %{config: config, request: request} = ctx

      Repo.update_all(from(r in Request, where: r.id == ^request.id), set: [status: :failed])
      assert {:ok, %{status: :pending, failed_reason: nil}} = Requests.resend(config, request.id)

      Repo.update_all(from(r in Request, where: r.id == ^request.id), set: [status: :expired])
      assert {:ok, %{status: :pending}} = Requests.resend(config, request.id)

      for status <- [:signed, :revoked, :superseded, :declined] do
        Repo.update_all(from(r in Request, where: r.id == ^request.id), set: [status: status])
        assert {:error, :not_resendable} = Requests.resend(config, request.id)
      end
    end

    test "before_resend gets the subject and the locked row and can refuse", ctx do
      %{config: config, request: request} = ctx

      refuse = fn subject, locked ->
        send(self(), {:before, subject.id, locked.id})
        {:error, :envelope_open}
      end

      assert {:error, :envelope_open} =
               Requests.resend(config, request.id, before_resend: refuse)

      assert_received {:before, "a-1", id} when id == request.id
      assert %Request{send_count: 1} = Repo.get!(Request, request.id)
    end

    test "an expired request meeting a newer pending one for its role answers request_open",
         ctx do
      %{config: config, ref: ref, request: request} = ctx
      Repo.update_all(from(r in Request, where: r.id == ^request.id), set: [status: :expired])
      {:ok, [_newer]} = Requests.send(config, ref, [@recipient])

      assert {:error, {:request_open, "client"}} = Requests.resend(config, request.id)
      assert %Request{status: :expired} = Repo.get!(Request, request.id)
    end

    test "refuses a disabled scope and an unknown id", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx
      assert {:error, :not_found} = Requests.resend(config, Ecto.UUID.generate())
      TestHost.set_enabled(scope_id, false)
      assert {:error, :disabled} = Requests.resend(config, request.id)
    end
  end

  describe "revoke/4" do
    setup %{config: config, ref: ref} do
      {:ok, [request]} = Requests.send(config, ref, [@recipient])
      %{request: request}
    end

    test "withdraws a pending request once, with a reason of 3 to 1000 characters", ctx do
      %{config: config, scope_id: scope_id, request: request} = ctx

      assert {:error, :invalid_reason} = Requests.revoke(config, request.id, " no ")
      assert {:error, :invalid_reason} = Requests.revoke(config, request.id, nil)

      assert {:error, :invalid_reason} =
               Requests.revoke(config, request.id, String.duplicate("x", 1001))

      assert {:ok, revoked} =
               Requests.revoke(config, request.id, " Wrong person ", revoked_by_ref: "u-9")

      assert revoked.status == :revoked
      assert revoked.revoke_reason == "Wrong person"
      assert revoked.revoked_by_ref == "u-9"
      assert revoked.revoked_at
      assert is_nil(revoked.last_token_ciphertext)
      assert [:send, :revoke] = events(scope_id, :audits)

      assert {:error, :not_pending} = Requests.revoke(config, request.id, "Again please")
      assert {:error, :not_found} = Requests.revoke(config, Ecto.UUID.generate(), "Nobody")
    end
  end

  describe "supersede/4" do
    setup %{config: config, ref: ref} do
      {:ok, [client, rep]} = Requests.send(config, ref, [@recipient, @rep])
      %{client: client, rep: rep, hash: client.content_sha256}
    end

    test ":stale leaves a request whose hash still matches", ctx do
      %{config: config, ref: ref, hash: hash} = ctx
      assert {:ok, []} = Requests.supersede(config, ref, hash, :stale)
      assert {:ok, [_, _]} = Requests.supersede(config, ref, TestHost.hash("v2"), :stale)
    end

    test ":all moves every pending request, audits each, and notifies only when asked", ctx do
      %{config: config, scope_id: scope_id, ref: ref, hash: hash} = ctx
      assert {:ok, moved} = Requests.supersede(config, ref, hash, :all)
      assert Enum.all?(moved, &(&1.status == :superseded and is_nil(&1.last_token_ciphertext)))
      assert [:send, :send, :supersede, :supersede] = events(scope_id, :audits)
      assert TestHost.recorded(scope_id, :notifications) == []

      assert :ok = Requests.notify_superseded(config, moved)
      assert [{:supersede, _}, {:supersede, _}] = TestHost.recorded(scope_id, :notifications)
    end

    test "{:filled, roles, except} moves the filled roles but not the request that filled one",
         ctx do
      %{config: config, ref: ref, hash: hash, client: client, rep: rep} = ctx

      assert {:ok, [moved]} =
               Requests.supersede(
                 config,
                 ref,
                 hash,
                 {:filled, ["client", "representative"], client.id}
               )

      assert moved.id == rep.id
      assert %Request{status: :pending} = Repo.get!(Request, client.id)
    end

    test "{:filled, roles, nil} moves every pending request for those roles", ctx do
      %{config: config, ref: ref, hash: hash, rep: rep} = ctx

      assert {:ok, [moved]} =
               Requests.supersede(config, ref, hash, {:filled, ["representative"], nil})

      assert moved.id == rep.id
    end

    test "never touches another scope's requests", ctx do
      %{config: config, ref: ref, hash: hash} = ctx
      other = %{ref | scope_id: Ecto.UUID.generate()}
      assert {:ok, []} = Requests.supersede(config, other, hash, :all)
    end
  end

  describe "reads" do
    test "list/3 pages one subject's requests newest first, and count/2 counts them", ctx do
      %{config: config, ref: ref} = ctx
      {:ok, [first]} = Requests.send(config, ref, [@recipient])
      {:ok, _} = Requests.revoke(config, first.id, "Wrong person")
      {:ok, [second]} = Requests.send(config, ref, [@recipient])

      assert [%{id: id}, _] = Requests.list(config, ref)
      assert id == second.id
      assert [%{id: ^id}] = Requests.list(config, ref, limit: 1)
      assert [_] = Requests.list(config, ref, offset: 1)
      assert Requests.count(config, ref) == 2
      assert Requests.count(config, %{ref | subject_id: "other"}) == 0
    end

    test "get_by_token/2 has no side effects and answers nil for a malformed token", ctx do
      %{config: config, ref: ref} = ctx
      {:ok, [request]} = Requests.send(config, ref, [@recipient])

      assert %Request{opened_at: nil} = Requests.get_by_token(config, token(config, request))
      assert is_nil(Requests.get_by_token(config, "short"))
    end
  end
end
