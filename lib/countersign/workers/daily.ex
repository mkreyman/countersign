defmodule Countersign.Workers.Daily do
  @moduledoc """
  The Oban worker that runs the daily sweep (`Countersign.Sweep`): expiry,
  then one reminder for each request due one.

      defmodule MyApp.Signing.DailyWorker do
        use Countersign.Workers.Daily, delivery: MyApp.Signing.DeliveryWorker

        @impl Countersign.Workers.Daily
        def config, do: MyApp.Signing.config()
      end

  Schedule it with Oban's cron plugin. A job is unique for 23 hours, so a
  second insert the same day is dropped. The sweep's clock is the job's
  `"now"` arg (ISO 8601) when it has one, else `c:Countersign.Host.now/0`.

  A reminder is a delivery job built by the `:delivery` worker's `job/2`
  with `reminder: true`, inserted in the same transaction that marks the
  request reminded (`:oban`, the Oban instance, default `Oban`). Override
  `enqueue_reminder/1` to enqueue it another way.
  """

  alias Countersign.Config
  alias Countersign.Sweep

  @doc "The config the sweep runs with."
  @callback config() :: Config.t()

  @doc "Enqueues the reminder delivery for a request just marked reminded; answers `:ok`."
  @callback enqueue_reminder(Countersign.Request.t()) :: :ok

  defmacro __using__(opts) do
    delivery = Keyword.fetch!(opts, :delivery)
    queue = Keyword.get(opts, :queue, :default)
    oban = Keyword.get(opts, :oban, Oban)

    quote do
      @behaviour Countersign.Workers.Daily

      use Oban.Worker,
        queue: unquote(queue),
        max_attempts: 3,
        unique: [period: 23 * 3600]

      @impl Countersign.Workers.Daily
      def enqueue_reminder(%Countersign.Request{} = request) do
        {:ok, _job} = Oban.insert(unquote(oban), unquote(delivery).job(request, reminder: true))
        :ok
      end

      defoverridable enqueue_reminder: 1

      @impl Oban.Worker
      def perform(%Oban.Job{args: args}) do
        {:ok, _counts} = unquote(__MODULE__).run(config(), &enqueue_reminder/1, args)
        :ok
      end
    end
  end

  @doc """
  Runs the sweep with `config`: expiry first, so a reminder whose enqueue
  fails can never hold back a link's end, then reminders through `enqueue`.
  Answers how many requests it reminded and expired.
  """
  @spec run(Config.t(), (Countersign.Request.t() -> :ok), map()) ::
          {:ok, %{reminded: non_neg_integer(), expired: non_neg_integer()}}
  def run(%Config{} = config, enqueue, args \\ %{}) when is_function(enqueue, 1) do
    now = now(config, args)
    expired = Sweep.expire(config, now)
    reminded = Sweep.remind(config, now, enqueue)
    {:ok, %{reminded: reminded, expired: expired}}
  end

  defp now(_config, %{"now" => now}) when is_binary(now) do
    case DateTime.from_iso8601(now) do
      {:ok, datetime, _offset} ->
        datetime

      {:error, _} ->
        raise ArgumentError, "the daily job's \"now\" is not ISO 8601: #{inspect(now)}"
    end
  end

  defp now(config, _args), do: config.host.now()
end
