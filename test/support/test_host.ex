defmodule Countersign.TestHost do
  @moduledoc """
  An in-memory host for the package's own tests, implementing
  `Countersign.Host`, `Countersign.Signable` and `Countersign.Delivery`.

  Each test starts its own Agent under its own scope id:

      scope_id = Ecto.UUID.generate()
      start_supervised!({Countersign.TestHost, scope_id})
      config = Countersign.TestHost.config()
      Countersign.TestHost.put_subject(scope_id, "agreement", "a-1")

  The Agent is registered under a name derived from the scope id, and every
  callback finds it from the scope id it is given (directly, through the
  subject, or through the request). Two tests never share a scope id, so
  they never share state: there is no shared ETS table, no process
  dictionary and no application env, and tests run `async: true`.
  """

  @behaviour Countersign.Host
  @behaviour Countersign.Signable
  @behaviour Countersign.Delivery

  use Agent

  alias Countersign.Request

  @secret String.duplicate("countersign-test-secret-", 4)

  @doc "Starts the state Agent for `scope_id`."
  def start_link(scope_id) do
    Agent.start_link(fn -> initial_state() end, name: agent(scope_id))
  end

  @doc "The child spec `start_supervised!/1` uses; the id is per scope."
  def child_spec(scope_id) do
    %{id: {__MODULE__, scope_id}, start: {__MODULE__, :start_link, [scope_id]}}
  end

  @doc "A config wired to this host, the test repo and a test disclosure."
  def config(overrides \\ []) do
    [
      repo: Countersign.Test.Repo,
      host: __MODULE__,
      signable: __MODULE__,
      delivery: __MODULE__,
      base_url: "https://sign.example.test",
      secret_key_base: @secret,
      disclosure: %{version: 1, text: "You agree to sign electronically."}
    ]
    |> Keyword.merge(overrides)
    |> Countersign.Config.new!()
  end

  @doc "Adds or replaces a subject. `attrs`: `:hash` (default a fixed hash), `:signable` (default true)."
  def put_subject(scope_id, type, id, attrs \\ []) do
    subject = %{
      scope_id: scope_id,
      type: type,
      id: id,
      hash: Keyword.get(attrs, :hash, hash("#{type}:#{id}:v1")),
      signable: Keyword.get(attrs, :signable, true)
    }

    update(scope_id, &put_in(&1, [:subjects, {type, id}], subject))
    subject
  end

  @doc "Records a signature on `{type, id, role}` made outside Countersign (paper, another channel)."
  def put_signature(scope_id, {_type, _id, _role} = line) do
    signature = %{ref: "outside", line: line, request_id: nil, input: %{}, meta: %{}}
    update(scope_id, &%{&1 | signatures: [signature | &1.signatures]})
  end

  @doc "The reminder days the scope answers (default 3)."
  def set_reminder_days(scope_id, days), do: update(scope_id, &%{&1 | reminder_days: days})

  @doc "What `store_document/4` answers: `:ok` (store) or the error to answer instead."
  def set_store_result(scope_id, result), do: update(scope_id, &%{&1 | store_result: result})

  @doc "Turns signing on or off for the scope."
  def set_enabled(scope_id, enabled?), do: update(scope_id, &%{&1 | enabled: enabled?})

  @doc "What `reachable/1` answers for the scope's requests (default `:ok`)."
  def set_reachable(scope_id, result), do: update(scope_id, &%{&1 | reachable: result})

  @doc "What the scope's code bucket answers (default `:ok`)."
  def set_rate(scope_id, result), do: update(scope_id, &%{&1 | rate: result})

  @doc "What every delivery for the scope answers from now on (default `:ok`)."
  def set_delivery_result(scope_id, result),
    do: update(scope_id, &%{&1 | delivery_result: result})

  defp delivery_result(scope_id), do: Agent.get(agent(scope_id), & &1.delivery_result)

  @doc "The 64-character hex SHA-256 of `content`."
  def hash(content), do: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

  @doc "Everything recorded under `key` for the scope, oldest first."
  def recorded(scope_id, key), do: Agent.get(agent(scope_id), &Enum.reverse(Map.fetch!(&1, key)))

  @doc "The last code delivered for `request_id`."
  def last_code(scope_id, request_id) do
    scope_id
    |> recorded(:deliveries)
    |> Enum.reverse()
    |> Enum.find_value(fn
      {:code, ^request_id, _address, code} -> code
      _ -> nil
    end)
  end

  # -- Countersign.Host ---------------------------------------------------------

  @impl Countersign.Host
  def enabled?(scope_id), do: Agent.get(agent(scope_id), & &1.enabled)

  @impl Countersign.Host
  def link_days(_scope_id), do: 14

  @impl Countersign.Host
  def reminder_days(scope_id), do: Agent.get(agent(scope_id), & &1.reminder_days)

  @impl Countersign.Host
  def codes_per_day(_scope_id), do: 200

  @impl Countersign.Host
  def display_name(_scope_id), do: "Test Agency"

  @impl Countersign.Host
  def check_rate(key, _scale_ms, _limit) do
    # Only the per-scope bucket names its scope, so a test limits a scope
    # through it (`set_rate/2`); the per-request buckets always pass here.
    case Regex.run(~r/^countersign:codes:scope:(.+)$/, key) do
      [_, scope_id] -> Agent.get(agent(scope_id), & &1.rate)
      nil -> :ok
    end
  end

  @impl Countersign.Host
  def audit(event, %Request{} = request, meta) do
    record(request.scope_id, :audits, {event, request.id, meta})
  end

  @impl Countersign.Host
  def notify(event, %Request{} = request) do
    record(request.scope_id, :notifications, {event, request.id})
  end

  @impl Countersign.Host
  def html_to_pdf(html), do: {:ok, "%PDF-1.7 test\n" <> IO.iodata_to_binary(html)}

  @impl Countersign.Host
  def now, do: DateTime.utc_now()

  @impl Countersign.Host
  def lock_subject(repo, scope_id, subject_type, subject_id) do
    record(scope_id, :locks, {subject_type, subject_id, repo.in_transaction?()})
  end

  # -- Countersign.Signable -----------------------------------------------------

  @impl Countersign.Signable
  def fetch(scope_id, subject_type, subject_id) do
    case Agent.get(agent(scope_id), &get_in(&1, [:subjects, {subject_type, subject_id}])) do
      nil -> {:error, :not_found}
      subject -> {:ok, subject}
    end
  end

  @impl Countersign.Signable
  def content_hash(subject), do: subject.hash

  @impl Countersign.Signable
  def signable?(subject), do: subject.signable

  @impl Countersign.Signable
  def render_pdf(subject, purpose),
    do: {:ok, "%PDF-1.7 #{purpose} #{subject.type} #{subject.id}"}

  @impl Countersign.Signable
  def type_label(subject), do: "Test #{subject.type}"

  @impl Countersign.Signable
  def role_label(_subject, role), do: String.capitalize(role)

  @impl Countersign.Signable
  def record_signature(subject, %Request{} = request, input, request_meta) do
    Agent.get_and_update(agent(subject.scope_id), fn state ->
      line = {subject.type, subject.id, request.role}

      if Enum.any?(state.signatures, &(&1.line == line)) do
        {{:error, :already_signed}, state}
      else
        ref = "sig-#{length(state.signatures) + 1}"

        signature = %{
          ref: ref,
          line: line,
          request_id: request.id,
          input: input,
          meta: request_meta
        }

        {{:ok, ref}, %{state | signatures: [signature | state.signatures]}}
      end
    end)
  end

  @impl Countersign.Signable
  def store_document(subject, :certificate, pdf, %Request{} = request) do
    case Agent.get(agent(subject.scope_id), & &1.store_result) do
      :ok ->
        record(subject.scope_id, :documents, {request.id, pdf})
        {:ok, "doc-#{request.id}"}

      other ->
        other
    end
  end

  # -- Countersign.Delivery -----------------------------------------------------

  @impl Countersign.Delivery
  def deliver_link(%Request{} = request, url, kind) do
    record(request.scope_id, :deliveries, {:link, request.id, request.address, url, kind})
    delivery_result(request.scope_id)
  end

  @impl Countersign.Delivery
  def deliver_code(%Request{} = request, code) do
    record(request.scope_id, :deliveries, {:code, request.id, request.address, code})
    delivery_result(request.scope_id)
  end

  @impl Countersign.Delivery
  def reachable(%Request{scope_id: scope_id}), do: Agent.get(agent(scope_id), & &1.reachable)

  # -- state --------------------------------------------------------------------

  defp initial_state do
    %{
      enabled: true,
      reminder_days: 3,
      delivery_result: :ok,
      store_result: :ok,
      reachable: :ok,
      rate: :ok,
      subjects: %{},
      signatures: [],
      deliveries: [],
      audits: [],
      notifications: [],
      locks: [],
      documents: []
    }
  end

  defp record(scope_id, key, entry),
    do: update(scope_id, &Map.update!(&1, key, fn l -> [entry | l] end))

  defp update(scope_id, fun), do: Agent.update(agent(scope_id), fun)

  # One registered name per scope id, so each test's Agent is its own.
  defp agent(scope_id) when is_binary(scope_id), do: :"#{__MODULE__}.#{scope_id}"
end
