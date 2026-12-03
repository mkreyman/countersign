defmodule Demo.Signing.Host do
  @moduledoc """
  The demo's `Countersign.Host`: one scope (`nil`), fixed settings, audit and
  notifications to the log, and a transaction-scoped advisory lock per subject.
  """

  @behaviour Countersign.Host

  require Logger

  @impl true
  def enabled?(_scope_id), do: true

  @impl true
  def link_days(_scope_id), do: 14

  @impl true
  def reminder_days(_scope_id), do: 3

  @impl true
  def codes_per_day(_scope_id), do: 200

  @impl true
  def display_name(_scope_id), do: "Countersign Demo"

  # A real host counts hits in a shared store (Postgres, Redis) so the limit
  # holds across nodes. The demo runs on one machine for one person.
  @impl true
  def check_rate(_key, _scale_ms, _limit), do: :ok

  @impl true
  def audit(event, request, meta) do
    Logger.info("countersign #{event} request=#{request.id} ip=#{meta[:ip_address]}")
  end

  @impl true
  def notify(event, request) do
    Logger.info("countersign notify #{event} request=#{request.id} status=#{request.status}")
  end

  @impl true
  def html_to_pdf(_html), do: {:error, :not_supported}

  @impl true
  def now, do: DateTime.utc_now()

  @impl true
  def lock_subject(repo, _scope_id, subject_type, subject_id) do
    repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["#{subject_type}:#{subject_id}"])
    :ok
  end
end
