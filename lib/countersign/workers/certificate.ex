defmodule Countersign.Workers.Certificate do
  @moduledoc """
  The Oban worker that renders and stores one signed request's certificate
  (`Countersign.Certificate`). A host `use`s it and names it as the config's
  `:certificate_worker`; `Countersign.Requests.sign/3` then inserts the job in
  the sign transaction.

      defmodule MyApp.Signing.CertificateWorker do
        use Countersign.Workers.Certificate,
          queue: :exports,
          max_attempts: 10,
          time_zone: "America/Denver"

        @impl Countersign.Workers.Certificate
        def config, do: MyApp.Signing.config()
      end

  The job's args are the request's id and its scope; the request is loaded
  in that scope, so a job naming another scope finds nothing and cancels.
  One job per request (unique on the request id).

  When the job runs:

    * a request not found in the job's scope, or not signed, cancels;
    * a request whose `certificate_ref` is set stores nothing and completes;
    * the certificate is rendered (`Countersign.Certificate.render/3`)
      outside any transaction, then, with the request row locked
      `FOR UPDATE`, checked for a `certificate_ref` again, stored through
      `c:Countersign.Signable.store_document/4` and pinned; a rerun after a
      crash finds it pinned and stores nothing;
    * `{:error, :busy}` or `{:error, :timeout}` from rendering or storing
      snoozes the job 30 seconds, `{:cancel, reason}` from storing cancels
      it, and any other error retries it.

  ## Options

    * `:queue` - default `:default`.
    * `:max_attempts` - default 10.
    * `:time_zone` - passed to `Countersign.Certificate` (default UTC only).
  """
  import Ecto.Query, only: [from: 2]

  alias Countersign.Certificate
  alias Countersign.Config
  alias Countersign.Request

  @snooze_seconds 30

  @doc "The config the worker renders and stores with."
  @callback config() :: Config.t()

  defmacro __using__(opts) do
    queue = Keyword.get(opts, :queue, :default)
    max_attempts = Keyword.get(opts, :max_attempts, 10)
    time_zone = Keyword.get(opts, :time_zone)

    quote do
      @behaviour Countersign.Workers.Certificate

      use Oban.Worker,
        queue: unquote(queue),
        max_attempts: unquote(max_attempts),
        unique: [keys: [:request_id], period: :infinity]

      @doc "The certificate job for a signed `request`."
      @spec job(Countersign.Request.t()) :: Ecto.Changeset.t()
      def job(%Countersign.Request{} = request),
        do: new(unquote(__MODULE__).args(request))

      @impl Oban.Worker
      def perform(%Oban.Job{} = job),
        do: unquote(__MODULE__).perform(config(), job, time_zone: unquote(time_zone))
    end
  end

  @doc "A certificate job's args: the request and its scope."
  @spec args(Request.t()) :: map()
  def args(%Request{id: id, scope_id: scope_id}),
    do: %{"request_id" => id, "scope_id" => scope_id}

  @doc "Runs a certificate job (see the moduledoc)."
  @spec perform(Config.t(), Oban.Job.t(), keyword()) ::
          :ok | {:snooze, pos_integer()} | {:cancel, term()} | {:error, term()}
  def perform(
        %Config{} = config,
        %Oban.Job{args: %{"request_id" => id, "scope_id" => scope_id}},
        opts
      ) do
    case load(config, id, scope_id) do
      nil -> {:cancel, :not_found}
      %Request{status: status} when status != :signed -> {:cancel, :not_signed}
      %Request{certificate_ref: ref} when is_binary(ref) -> :ok
      %Request{} = request -> render_and_store(config, request, opts)
    end
  end

  defp render_and_store(config, request, opts) do
    with {:ok, subject} <- fetch(config, request),
         {:ok, pdf} <- Certificate.render(config, request, subject, opts) do
      store(config, request.id, subject, pdf)
    end
    |> answer()
  end

  defp fetch(config, request) do
    case config.signable.fetch(request.scope_id, request.subject_type, request.subject_id) do
      {:ok, subject} -> {:ok, subject}
      {:error, :not_found} -> {:cancel, :subject_not_found}
    end
  end

  # The row locked, the pin read again, the document stored and pinned in one
  # transaction: a second run, or one racing this, stores nothing.
  defp store(config, id, subject, pdf) do
    config.repo.transaction(fn ->
      locked =
        config.repo.one!(from(r in Request, where: r.id == ^id, lock: "FOR UPDATE"))

      if is_binary(locked.certificate_ref),
        do: :already_stored,
        else: store_locked(config, locked, subject, pdf)
    end)
  end

  defp store_locked(config, locked, subject, pdf) do
    case config.signable.store_document(subject, :certificate, pdf, locked) do
      {:ok, ref} ->
        locked
        |> Ecto.Changeset.change(certificate_ref: to_string(ref))
        |> config.repo.update!()

        :stored

      {:cancel, reason} ->
        config.repo.rollback({:cancel, reason})

      {:error, reason} ->
        config.repo.rollback({:error, reason})
    end
  end

  defp answer({:ok, _stored}), do: :ok
  defp answer({:error, {:cancel, reason}}), do: {:cancel, reason}
  defp answer({:cancel, reason}), do: {:cancel, reason}
  defp answer({:error, {:error, reason}}), do: answer({:error, reason})
  defp answer({:error, reason}) when reason in [:busy, :timeout], do: {:snooze, @snooze_seconds}
  defp answer({:error, reason}), do: {:error, reason}

  defp load(config, id, nil),
    do: config.repo.one(from(r in Request, where: r.id == ^id and is_nil(r.scope_id)))

  defp load(config, id, scope_id),
    do: config.repo.one(from(r in Request, where: r.id == ^id and r.scope_id == ^scope_id))
end
