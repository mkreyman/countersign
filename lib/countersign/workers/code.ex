defmodule Countersign.Workers.Code do
  @moduledoc """
  The Oban worker that delivers one signing code. A host `use`s it and names
  it as the config's `:code_worker`; `Countersign.Requests.request_code/2`
  then inserts the job in the transaction that wrote the code.

      defmodule MyApp.Signing.CodeWorker do
        use Countersign.Workers.Code, queue: :notifications, max_attempts: 3

        @impl Countersign.Workers.Code
        def config, do: MyApp.Signing.config()
      end

  The job's args are the code's id, the request's id and its scope, never the
  code: the worker decrypts it from `code_ciphertext` when it runs
  (`Countersign.Requests.deliver_code/3`). One job per code.

  When the job runs:

    * a code already used or past its 10 minutes, or a request the signer
      may no longer open, sends nothing and completes;
    * `{:error, :retry}` from the delivery retries, and on the last attempt
      gives up without failing the request: the signer can ask for a new
      code;
    * a permanent failure cancels the job, and has already failed a pending
      request (`Countersign.Requests.fail/3`).
  """
  import Ecto.Query, only: [where: 3]

  alias Countersign.Code
  alias Countersign.Config
  alias Countersign.Request
  alias Countersign.Requests

  @doc "The config the worker delivers with."
  @callback config() :: Config.t()

  defmacro __using__(opts) do
    queue = Keyword.get(opts, :queue, :default)
    max_attempts = Keyword.get(opts, :max_attempts, 3)

    quote do
      @behaviour Countersign.Workers.Code

      use Oban.Worker,
        queue: unquote(queue),
        max_attempts: unquote(max_attempts),
        unique: [keys: [:code_id], period: :infinity]

      @doc "The delivery job for `code`, a code of `request`."
      @spec job(Countersign.Code.t(), Countersign.Request.t()) :: Ecto.Changeset.t()
      def job(%Countersign.Code{} = code, %Countersign.Request{} = request),
        do: new(unquote(__MODULE__).args(code, request))

      @impl Oban.Worker
      def perform(%Oban.Job{} = job), do: unquote(__MODULE__).perform(config(), job)
    end
  end

  @doc "A code job's args: the code, its request and the request's scope."
  @spec args(Code.t(), Request.t()) :: map()
  def args(%Code{id: code_id}, %Request{id: request_id, scope_id: scope_id}),
    do: %{"code_id" => code_id, "request_id" => request_id, "scope_id" => scope_id}

  @doc "Runs a code job with `config` (what the generated `perform/1` calls)."
  @spec perform(Config.t(), Oban.Job.t()) :: :ok | {:error, :retry} | {:cancel, term()}
  def perform(%Config{} = config, %Oban.Job{args: args} = job) do
    case fetch(config, args) do
      %Request{} = request -> deliver(config, request, args["code_id"], job)
      nil -> :ok
    end
  end

  defp deliver(config, request, code_id, %Oban.Job{attempt: attempt, max_attempts: max}) do
    case Requests.deliver_code(config, request, code_id) do
      :ok -> :ok
      {:error, :retry} when attempt >= max -> {:cancel, :max_attempts}
      {:error, :retry} -> {:error, :retry}
      {:error, {:permanent, reason}} -> {:cancel, {:permanent, reason}}
    end
  end

  defp fetch(config, %{"request_id" => id, "code_id" => code_id} = args)
       when is_binary(id) and is_binary(code_id) do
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
