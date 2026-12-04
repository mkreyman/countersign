defmodule Countersign.Workers.Delivery do
  @moduledoc """
  The Oban worker that delivers a request's link: the first send, a resend
  and the reminder.

      defmodule MyApp.Signing.DeliveryWorker do
        use Countersign.Workers.Delivery, queue: :notifications, max_attempts: 5

        @impl Countersign.Workers.Delivery
        def config, do: MyApp.Signing.config()
      end

  `job/2` builds the job for a request (`reminder: true` for the reminder).
  Its args carry the request id, its scope and its `send_count`, never the
  token or the address: the link is rebuilt from the row's encrypted token
  when the job runs, so a resend's job delivers the newest link. A job is
  unique on the request, its `send_count` and whether it is the reminder.

  When the job runs:

    * a request that is gone, no longer pending, past its `expires_at`, or
      resent since the job was written (its `send_count` moved on) sends
      nothing and
      completes;
    * while `c:Countersign.Host.enabled?/1` answers false for the request's
      scope, it sends nothing and snoozes an hour, so neither a first
      delivery, a reminder nor a retry goes out while signing is switched
      off; the request stays pending, and expiry still ends it on its date;
    * `{:error, :retry}` from the delivery retries, and on the last attempt
      fails the request (`Countersign.Requests.fail/3`, reason
      `:max_attempts`) and cancels;
    * `{:error, {:permanent, reason}}` has already failed the request
      (`Countersign.Requests.deliver_link/3`) and cancels.
  """

  import Ecto.Query, only: [where: 3]

  alias Countersign.Config
  alias Countersign.Request
  alias Countersign.Requests

  @doc "The config the worker delivers with."
  @callback config() :: Config.t()

  @snooze_seconds 3600

  defmacro __using__(opts) do
    queue = Keyword.get(opts, :queue, :default)
    max_attempts = Keyword.get(opts, :max_attempts, 5)

    quote do
      @behaviour Countersign.Workers.Delivery

      use Oban.Worker,
        queue: unquote(queue),
        max_attempts: unquote(max_attempts),
        unique: [
          keys: [:request_id, :send_count, :reminder],
          period: :infinity,
          states: [:available, :scheduled, :executing, :retryable]
        ]

      @doc "The delivery job for `request`; `reminder: true` for its reminder."
      @spec job(Countersign.Request.t(), keyword()) :: Ecto.Changeset.t()
      def job(%Countersign.Request{} = request, opts \\ []),
        do: new(unquote(__MODULE__).args(request, opts))

      @impl Oban.Worker
      def perform(%Oban.Job{} = job), do: unquote(__MODULE__).perform(config(), job)
    end
  end

  @doc "A delivery job's args for `request` (`reminder: true` for the reminder)."
  @spec args(Request.t(), keyword()) :: map()
  def args(%Request{} = request, opts \\ []) do
    %{
      "request_id" => request.id,
      "scope_id" => request.scope_id,
      "send_count" => request.send_count,
      "reminder" => Keyword.get(opts, :reminder, false)
    }
  end

  @doc "Runs a delivery job with `config` (what the generated `perform/1` calls)."
  @spec perform(Config.t(), Oban.Job.t()) ::
          :ok | {:error, :retry} | {:snooze, pos_integer()} | {:cancel, term()}
  def perform(%Config{} = config, %Oban.Job{args: args} = job) do
    with %Request{} = request <- fetch(config, args),
         true <- current?(request, args),
         true <- Request.live?(request, config.host.now()) do
      deliver_enabled(config, request, args, job)
    else
      _gone_finished_superseded_or_expired -> :ok
    end
  end

  # A job written before a resend belongs to a send that is over: the resend
  # wrote its own job, so the older one drops itself rather than deliver the
  # new link again or fail the new send on its last attempt.
  defp current?(%Request{send_count: count}, %{"send_count" => count}), do: true
  defp current?(_request, _args), do: false

  defp deliver_enabled(config, request, args, job) do
    if config.host.enabled?(request.scope_id),
      do: deliver(config, request, args, job),
      else: {:snooze, @snooze_seconds}
  end

  defp deliver(config, request, args, %Oban.Job{attempt: attempt, max_attempts: max}) do
    kind = if args["reminder"] == true, do: :reminder, else: :initial

    case Requests.deliver_link(config, request, kind) do
      :ok ->
        :ok

      {:error, :retry} when attempt >= max ->
        :ok = Requests.fail(config, request, :max_attempts)
        {:cancel, :max_attempts}

      {:error, :retry} ->
        {:error, :retry}

      {:error, {:permanent, reason}} ->
        {:cancel, {:permanent, reason}}

      # The token was cleared after the row was read: it ended meanwhile.
      {:error, :no_token} ->
        :ok
    end
  end

  defp fetch(config, %{"request_id" => id} = args) when is_binary(id) do
    query = where(Request, [r], r.id == ^id)

    query =
      case Map.get(args, "scope_id") do
        nil -> where(query, [r], is_nil(r.scope_id))
        scope_id -> where(query, [r], r.scope_id == ^scope_id)
      end

    config.repo.one(query)
  end

  defp fetch(_config, _args), do: nil
end
