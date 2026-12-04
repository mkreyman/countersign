defmodule Countersign.Sweep do
  @moduledoc """
  The daily sweep over pending requests (`Countersign.Workers.Daily` runs
  it): one reminder for each request sent long enough ago, then expiry for
  each request past its `expires_at`.

  Both walk one scope at a time, in pages of #{500} rows along
  `signing_requests_due_index`, and move each row with a conditional update
  that only matches a request that is still pending. A request signed,
  revoked or reminded meanwhile is left as it is, so two sweeps running at
  once never remind or expire one request twice.
  """

  import Ecto.Query

  alias Countersign.Config
  alias Countersign.Request

  @page 500

  @doc """
  Sends one reminder to every pending request whose `reminded_at` is nil and
  whose `last_sent_at` is at least `c:Countersign.Host.reminder_days/1` days
  before `now`. A scope whose reminder days are `0`, or whose
  `c:Countersign.Host.enabled?/1` answers false, gets none, and its requests
  keep `reminded_at` nil so a later sweep reminds them once it is back on.

  For each request reminded, `reminded_at` is set and `enqueue` is called
  with the request in the same transaction, so a reminder whose delivery job
  could not be written is not marked sent. `enqueue` answers `:ok`; anything
  else rolls the row back and raises. Answers how many were reminded.
  """
  @spec remind(Config.t(), DateTime.t(), (Request.t() -> :ok)) :: non_neg_integer()
  def remind(%Config{} = config, %DateTime{} = now, enqueue) when is_function(enqueue, 1) do
    config
    |> pending_scopes()
    |> Enum.reduce(0, fn scope_id, count ->
      count + remind_scope(config, scope_id, now, enqueue)
    end)
  end

  @doc """
  Marks every pending request whose `expires_at` is at or before `now`
  expired, clears its token, and reports `:expire` to
  `c:Countersign.Host.audit/3` and `c:Countersign.Host.notify/2`. Expiry runs
  whatever `c:Countersign.Host.enabled?/1` answers: a link switched off must
  still stop working on its date. Answers how many expired.
  """
  @spec expire(Config.t(), DateTime.t()) :: non_neg_integer()
  def expire(%Config{} = config, %DateTime{} = now) do
    config
    |> pending_scopes()
    |> Enum.reduce(0, fn scope_id, count -> count + expire_scope(config, scope_id, now) end)
  end

  # -- reminders --------------------------------------------------------------

  defp remind_scope(config, scope_id, now, enqueue) do
    days = config.host.reminder_days(scope_id)

    if days > 0 and config.host.enabled?(scope_id) do
      cutoff = DateTime.add(now, -days, :day)

      query =
        Request
        |> pending_in(scope_id)
        |> where([r], is_nil(r.reminded_at) and r.last_sent_at <= ^cutoff and r.expires_at > ^now)

      each_page(config, query, fn id -> remind_one(config, id, now, enqueue) end)
    else
      0
    end
  end

  defp remind_one(config, id, now, enqueue) do
    transaction(config, fn ->
      case config.repo.update_all(
             from(r in Request,
               where: r.id == ^id and r.status == ^:pending and is_nil(r.reminded_at),
               select: r
             ),
             set: [reminded_at: now, updated_at: now]
           ) do
        {1, [request]} -> enqueued!(enqueue.(request))
        {0, _} -> 0
      end
    end)
  end

  defp enqueued!(:ok), do: 1

  defp enqueued!(other),
    do: raise(ArgumentError, "the reminder enqueue answered #{inspect(other)}, not :ok")

  # -- expiry -----------------------------------------------------------------

  defp expire_scope(config, scope_id, now) do
    query = Request |> pending_in(scope_id) |> where([r], r.expires_at <= ^now)
    each_page(config, query, fn id -> expire_one(config, id, now) end)
  end

  defp expire_one(config, id, now) do
    transaction(config, fn ->
      case config.repo.update_all(
             from(r in Request, where: r.id == ^id and r.status == ^:pending, select: r),
             set: [status: :expired, last_token_ciphertext: nil, updated_at: now]
           ) do
        {1, [expired]} ->
          :ok = config.host.audit(:expire, expired, %{})
          :ok = config.host.notify(:expire, expired)
          1

        {0, _} ->
          0
      end
    end)
  end

  # -- paging -----------------------------------------------------------------

  defp pending_scopes(config) do
    config.repo.all(
      from(r in Request, where: r.status == ^:pending, distinct: true, select: r.scope_id)
    )
  end

  defp pending_in(query, nil),
    do: where(query, [r], is_nil(r.scope_id) and r.status == ^:pending)

  defp pending_in(query, scope_id),
    do: where(query, [r], r.scope_id == ^scope_id and r.status == ^:pending)

  # Walks the query's ids in pages, keyed past the last id seen, so a row
  # moved out of the query by `fun` never shifts the next page.
  defp each_page(config, query, fun, after_id \\ nil, count \\ 0) do
    ids =
      query
      |> after_id(after_id)
      |> order_by([r], asc: r.id)
      |> limit(@page)
      |> select([r], r.id)
      |> config.repo.all()

    count = Enum.reduce(ids, count, fn id, acc -> acc + fun.(id) end)

    if length(ids) == @page,
      do: each_page(config, query, fun, List.last(ids), count),
      else: count
  end

  defp after_id(query, nil), do: query
  defp after_id(query, id), do: where(query, [r], r.id > ^id)

  defp transaction(config, fun) do
    {:ok, result} = config.repo.transaction(fun)
    result
  end
end
