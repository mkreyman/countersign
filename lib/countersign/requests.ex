defmodule Countersign.Requests do
  @moduledoc """
  The signing-request lifecycle.

  This release carries the path a signer walks: `send/3` creates requests,
  `open/2` resolves a link token, `request_code/2` and `verify_code/3` prove
  control of the address, `consent/3` records the electronic-records
  consent and `sign/3` records the signature through the host's
  `c:Countersign.Signable.record_signature/4`. The sender's side: `resend/3`
  mints a new link, `revoke/4` withdraws one, `supersede/4` retires the
  requests a changed or filled subject left behind, and `get_by_token/2`,
  `list/3` and `count/2` read them. Decline, reminders and expiry follow in
  later releases.

  Every function takes a `Countersign.Config` first and reads nothing else.
  """

  import Ecto.Changeset
  import Ecto.Query

  alias Countersign.Code
  alias Countersign.Config
  alias Countersign.Crypto
  alias Countersign.Hint
  alias Countersign.Request
  alias Countersign.Token

  @code_window_ms :timer.minutes(10)
  @code_window_limit 3
  @day_ms :timer.hours(24)
  @codes_per_request_per_day 10
  @verification_seconds 30 * 60

  @typedoc "Which subject a send is for, and who sent it."
  @type subject_ref :: %{
          required(:scope_id) => Ecto.UUID.t() | nil,
          required(:subject_type) => String.t(),
          required(:subject_id) => String.t(),
          optional(:sent_by_ref) => String.t() | nil
        }

  @typedoc """
  One recipient of a send: the `role` they sign, their name, and where the
  link goes (`delivery_channel` `"email"` or `"sms"`, and `to_address`).
  """
  @type recipient :: %{
          required(:role) => String.t(),
          required(:signer_name) => String.t(),
          required(:delivery_channel) => String.t() | :email | :sms,
          required(:to_address) => String.t(),
          optional(:signer_relationship) => String.t() | nil,
          optional(:signer_ref) => String.t() | nil
        }

  @typedoc "The signer's HTTP request facts: `:ip_address` and `:user_agent`."
  @type meta :: %{optional(:ip_address) => String.t(), optional(:user_agent) => String.t()}

  @doc """
  Creates one pending request per recipient for one subject, in one
  transaction that first takes the host's subject lock
  (`c:Countersign.Host.lock_subject/4`).

  Refuses with `{:error, :disabled}` when the host has signing off for the
  scope, `{:error, :not_found}` or `{:error, :not_signable}` for the subject,
  `{:error, {:request_open, role}}` when the role already has a pending
  request (the `signing_requests_one_pending_per_role_index`), and
  `{:error, %Ecto.Changeset{}}` for an invalid recipient. Nothing is
  inserted unless every recipient is.

  The link token is not returned; it is kept encrypted on the row, and
  `link_url/2` rebuilds the link for delivery.

  ## Options

    * `:before_insert` - `(subject -> :ok | {:error, reason})`, run in the
      transaction after the lock and the fetch, before any insert: the
      host's own existence checks (another channel's open request, a line
      signed elsewhere) belong here, so they and the insert serialise on the
      subject lock. An error rolls back and is answered as is.
    * `:after_insert` - `([Request.t()] -> :ok | {:error, reason})`, run in
      the same transaction after the inserts and their audits: the host
      enqueues its delivery jobs here, so a request and its job commit
      together.
  """
  @spec send(Config.t(), subject_ref(), [recipient()], keyword()) ::
          {:ok, [Request.t()]} | {:error, term()}
  def send(config, subject_ref, recipients, opts \\ [])

  def send(
        %Config{} = config,
        %{subject_type: type, subject_id: id} = subject_ref,
        recipients,
        opts
      )
      when is_binary(type) and is_binary(id) and is_list(recipients) and recipients != [] do
    scope_id = Map.get(subject_ref, :scope_id)

    if config.host.enabled?(scope_id) do
      transaction(config, fn ->
        :ok = config.host.lock_subject(config.repo, scope_id, type, id)
        send_locked(config, subject_ref, recipients, opts)
      end)
    else
      {:error, :disabled}
    end
  end

  defp send_locked(config, %{subject_type: type, subject_id: id} = subject_ref, recipients, opts) do
    scope_id = Map.get(subject_ref, :scope_id)

    with {:ok, subject} <- fetch_signable(config, scope_id, type, id),
         :ok <- run_hook(opts, :before_insert, [subject]),
         base = send_base(config, subject_ref, subject),
         {:ok, requests} <- insert_all_recipients(config, base, recipients),
         :ok <- Enum.each(requests, &(:ok = config.host.audit(:send, &1, %{}))),
         :ok <- run_hook(opts, :after_insert, [requests]) do
      {:ok, requests}
    end
  end

  @max_sends 5

  @doc """
  Sends a pending, failed or expired request again under a new link.

  In one transaction: the host's subject lock, then the request row locked
  `FOR UPDATE`. A request no longer pending, failed or expired answers
  `{:error, :not_resendable}`; one already sent `:max_sends` times (default
  #{@max_sends}, the first send included) answers `{:error, :resend_limit}`.
  The subject is fetched (`{:error, :not_found}` or `{:error, :not_signable}`);
  when its content hash no longer equals the request's, the request is marked
  `superseded` (that commits, with its `:supersede` audit and notice) and the
  answer is `{:error, :superseded}`. Otherwise a new token replaces the old,
  which stops resolving, and the request turns `pending` with a new
  `expires_at`, `send_count` one higher and `last_sent_at` now, audited as
  `:resend`. Refused `{:error, :disabled}` while the host has signing off.

  ## Options

    * `:max_sends` - the send limit, default #{@max_sends}.
    * `:before_resend` - `(subject, Request.t() -> :ok | {:error, reason})`,
      run after the checks above and before the update, with the locked row:
      the host re-checks there what may have changed while a failed or
      expired request sat (another channel opened, the line signed).
    * `:after_resend` - `(Request.t() -> :ok | {:error, reason})`, run after
      the update in the same transaction, for the delivery job.
  """
  @spec resend(Config.t(), Ecto.UUID.t(), keyword()) :: {:ok, Request.t()} | {:error, term()}
  def resend(%Config{} = config, request_id, opts \\ []) do
    with %Request{} = request <- config.repo.get(Request, request_id) || {:error, :not_found},
         true <- config.host.enabled?(request.scope_id) || {:error, :disabled} do
      result =
        transaction(config, fn ->
          :ok =
            config.host.lock_subject(
              config.repo,
              request.scope_id,
              request.subject_type,
              request.subject_id
            )

          resend_locked(config, request_id, opts)
        end)

      case result do
        {:ok, {:superseded, superseded}} ->
          :ok = config.host.notify(:supersede, superseded)
          {:error, :superseded}

        other ->
          other
      end
    end
  end

  defp resend_locked(config, request_id, opts) do
    max_sends = Keyword.get(opts, :max_sends, @max_sends)
    locked = config.repo.one(from(r in Request, where: r.id == ^request_id, lock: "FOR UPDATE"))

    with %Request{} <- locked || {:error, :not_found},
         true <- locked.status in [:pending, :failed, :expired] || {:error, :not_resendable},
         true <- locked.send_count < max_sends || {:error, :resend_limit},
         {:ok, subject} <- fetch_signable(config, locked) do
      if config.signable.content_hash(subject) == locked.content_sha256,
        do: mint_resend(config, subject, locked, opts),
        else: {:ok, {:superseded, supersede!(config, locked, %{})}}
    end
  end

  defp mint_resend(config, subject, locked, opts) do
    with :ok <- run_hook(opts, :before_resend, [subject, locked]),
         {:ok, resent} <- mint_again(config, locked),
         :ok <- config.host.audit(:resend, resent, %{}),
         :ok <- run_hook(opts, :after_resend, [resent]) do
      {:ok, resent}
    end
  end

  # A failed or expired request turning pending again can meet another pending
  # request for its role (sent while it sat), which the partial unique index
  # refuses: that is `{:request_open, role}`, never a raise. A new link starts
  # the signer over: the old link's open, reminder, verification and consent
  # are cleared, and its unspent codes are consumed so none verifies the new one.
  defp mint_again(config, request) do
    {token, token_hash} = Token.generate()
    now = config.host.now()

    {_, _} =
      config.repo.update_all(
        from(c in Code, where: c.signing_request_id == ^request.id and is_nil(c.consumed_at)),
        set: [consumed_at: now, updated_at: now]
      )

    request
    |> change(
      status: :pending,
      token_hash: token_hash,
      last_token_ciphertext: Crypto.encrypt(config, :token, token),
      expires_at: DateTime.add(now, config.host.link_days(request.scope_id), :day),
      send_count: request.send_count + 1,
      last_sent_at: now,
      resent_times: request.resent_times ++ [now],
      failed_reason: nil,
      opened_at: nil,
      reminded_at: nil,
      verified_at: nil,
      consented_at: nil,
      consent_version: nil,
      consent_sha256: nil
    )
    |> unique_constraint(:role, name: :signing_requests_one_pending_per_role_index)
    |> config.repo.update()
    |> case do
      {:ok, resent} -> {:ok, resent}
      {:error, %Ecto.Changeset{}} -> {:error, {:request_open, request.role}}
    end
  end

  @doc """
  Withdraws a pending request: `revoked`, `revoked_at`, `revoked_by_ref`
  (option `:revoked_by_ref`) and `revoke_reason`, with its token cleared and
  a `:revoke` audit. The reason is trimmed and must be 3 to 1000 characters
  (`{:error, :invalid_reason}`); a request in any other status answers
  `{:error, :not_pending}`, and an unknown id `{:error, :not_found}`. Only a
  row still pending moves, so a revoke racing a signature or a resend never
  turns a finished row back.
  """
  @spec revoke(Config.t(), Ecto.UUID.t(), String.t(), keyword()) ::
          {:ok, Request.t()} | {:error, :invalid_reason | :not_pending | :not_found}
  def revoke(%Config{} = config, request_id, reason, opts \\ []) do
    reason = if is_binary(reason), do: String.trim(reason), else: ""
    now = config.host.now()

    with true <- String.length(reason) in 3..1000 || {:error, :invalid_reason} do
      case config.repo.update_all(
             from(r in Request,
               where: r.id == ^request_id and r.status == ^:pending,
               select: r
             ),
             set: [
               status: :revoked,
               revoked_at: now,
               revoked_by_ref: Keyword.get(opts, :revoked_by_ref),
               revoke_reason: reason,
               last_token_ciphertext: nil,
               updated_at: now
             ]
           ) do
        {1, [revoked]} ->
          :ok = config.host.audit(:revoke, revoked, %{})
          {:ok, revoked}

        {0, _} ->
          not_pending_or_missing(config, request_id)
      end
    end
  end

  defp not_pending_or_missing(config, request_id) do
    if config.repo.get(Request, request_id),
      do: {:error, :not_pending},
      else: {:error, :not_found}
  end

  @doc """
  Marks `superseded` the pending requests of one subject that a change left
  behind, in one statement, each with a `:supersede` audit. Answers the
  requests it moved; notify them with `notify_superseded/2` once the
  caller's transaction has committed, so a rollback never leaves a notice
  for a supersede that did not happen.

  `content_hash` is the subject's hash now. `mode`:

    * `:all` - every pending request (the subject was withdrawn or
      redrafted);
    * `:stale` - those whose `content_sha256` differs from `content_hash`;
    * `{:filled, roles, except_id}` - the stale ones, and every pending
      request for one of `roles` (a line just filled, with any role that
      excludes it), except the request `except_id` (nil for none) whose own
      signature filled it.

  Call it inside the transaction that changed the subject, after the
  host's subject lock, so a send racing the change sees one or the other.
  """
  @spec supersede(
          Config.t(),
          subject_ref(),
          String.t(),
          :all | :stale | {:filled, [String.t()], Ecto.UUID.t() | nil}
        ) ::
          {:ok, [Request.t()]}
  def supersede(%Config{} = config, subject_ref, content_hash, mode)
      when is_binary(content_hash) do
    now = config.host.now()

    query =
      from(r in Request,
        where:
          r.subject_type == ^subject_ref.subject_type and
            r.subject_id == ^subject_ref.subject_id and r.status == ^:pending,
        select: r
      )
      |> where_scope(Map.get(subject_ref, :scope_id))
      |> supersede_mode(content_hash, mode)

    {_count, superseded} =
      config.repo.update_all(query,
        set: [status: :superseded, last_token_ciphertext: nil, updated_at: now]
      )

    Enum.each(superseded, &(:ok = config.host.audit(:supersede, &1, %{})))
    {:ok, superseded}
  end

  @doc """
  Reports `:supersede` to `c:Countersign.Host.notify/2` for each request
  `supersede/4` moved. Call it after the transaction that called
  `supersede/4` commits.
  """
  @spec notify_superseded(Config.t(), [Request.t()]) :: :ok
  def notify_superseded(%Config{} = config, requests) when is_list(requests) do
    Enum.each(requests, &(:ok = config.host.notify(:supersede, &1)))
  end

  defp where_scope(query, nil), do: where(query, [r], is_nil(r.scope_id))
  defp where_scope(query, scope_id), do: where(query, [r], r.scope_id == ^scope_id)

  defp supersede_mode(query, _hash, :all), do: query
  defp supersede_mode(query, hash, :stale), do: where(query, [r], r.content_sha256 != ^hash)

  defp supersede_mode(query, hash, {:filled, roles, nil}) when is_list(roles),
    do: where(query, [r], r.content_sha256 != ^hash or r.role in ^roles)

  defp supersede_mode(query, hash, {:filled, roles, except_id}) when is_list(roles),
    do: where(query, [r], (r.content_sha256 != ^hash or r.role in ^roles) and r.id != ^except_id)

  @doc """
  The request a link token names, read without side effects; `nil` for a
  malformed or unknown token, or one a resend replaced.
  """
  @spec get_by_token(Config.t(), String.t()) :: Request.t() | nil
  def get_by_token(%Config{} = config, token) do
    if Token.valid_format?(token),
      do: config.repo.get_by(Request, token_hash: Token.hash(token)),
      else: nil
  end

  @doc """
  The requests of one subject, newest first. Options `:limit` (default 20,
  at most 100) and `:offset` (default 0).
  """
  @spec list(Config.t(), subject_ref(), keyword()) :: [Request.t()]
  def list(%Config{} = config, subject_ref, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 20) |> max(1) |> min(100)
    offset = opts |> Keyword.get(:offset, 0) |> max(0)

    subject_ref
    |> subject_query()
    |> order_by([r], desc: r.inserted_at, desc: r.id)
    |> limit(^limit)
    |> offset(^offset)
    |> config.repo.all()
  end

  @doc "How many requests one subject has, for paging `list/3`."
  @spec count(Config.t(), subject_ref()) :: non_neg_integer()
  def count(%Config{} = config, subject_ref),
    do: subject_ref |> subject_query() |> config.repo.aggregate(:count)

  defp subject_query(subject_ref) do
    from(r in Request,
      where:
        r.subject_type == ^subject_ref.subject_type and r.subject_id == ^subject_ref.subject_id
    )
    |> where_scope(Map.get(subject_ref, :scope_id))
  end

  # A host hook from `opts`, called with `args`; an absent hook passes. A hook
  # answers `:ok` or `{:error, reason}`, nothing else: any other value would
  # flow into the caller's `with` as its result, so it raises instead.
  defp run_hook(opts, key, args) when is_list(args) do
    case Keyword.fetch(opts, key) do
      :error ->
        :ok

      {:ok, fun} when is_function(fun, length(args)) ->
        case apply(fun, args) do
          :ok ->
            :ok

          {:error, _reason} = error ->
            error

          other ->
            raise ArgumentError,
                  "the #{inspect(key)} hook must answer :ok or {:error, reason}, got: " <>
                    inspect(other, limit: 5)
        end
    end
  end

  @doc """
  Resolves a link token to its request and stamps `opened_at` on the first
  open.

  Answers `{:error, :not_found}` for a malformed or unknown token and
  `{:error, {:unusable, request}}` for a request that is not pending or is
  past its expiry, so the page can name the sender without showing more.
  """
  @spec open(Config.t(), String.t()) ::
          {:ok, Request.t()} | {:error, :not_found | {:unusable, Request.t()}}
  def open(%Config{} = config, token) when is_binary(token) do
    # Looked up whatever the token's shape, so a malformed token costs the
    # same as an unknown one.
    found = config.repo.get_by(Request, token_hash: Token.hash(token))

    with true <- Token.valid_format?(token),
         %Request{} = request <- found do
      now = config.host.now()

      cond do
        not Request.live?(request, now) ->
          {:error, {:unusable, request}}

        request.opened_at ->
          {:ok, request}

        true ->
          {_, _} =
            config.repo.update_all(
              from(r in Request, where: r.id == ^request.id and is_nil(r.opened_at)),
              set: [opened_at: now, updated_at: now]
            )

          {:ok, %{request | opened_at: now}}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Resolves a link token for the page a signer lands on: `{:ok, request}`
  for a live request (stamping `opened_at` on the first open, as `open/2`)
  and for a signed request still inside its copy window
  (`Countersign.Request.copyable?/2`), so a signer whose session ended can
  come back for the copy. Otherwise as `open/2`: `{:error, :not_found}` for
  a malformed or unknown token, `{:error, {:unusable, request}}` for any
  other known request.
  """
  @spec landing(Config.t(), String.t()) ::
          {:ok, Request.t()} | {:error, :not_found | {:unusable, Request.t()}}
  def landing(%Config{} = config, token) do
    case open(config, token) do
      {:error, {:unusable, request}} = unusable ->
        if Request.copyable?(request, config.host.now()), do: {:ok, request}, else: unusable

      other ->
        other
    end
  end

  @doc """
  Issues a new six-digit code for a request the signer may open
  (`landing/2`: live, or signed and still copyable) and sends it to the
  request's own address and channel.

  Refuses with `{:error, :disabled}` while `c:Countersign.Host.enabled?/1`
  answers false for the scope, with `{:error, {:unreachable, reason}}` when
  `c:Countersign.Delivery.reachable/1` says the address can no longer be
  reached (a number that opted out), and with `{:error, :rate_limited}` past
  #{@code_window_limit} codes per request per 10 minutes,
  #{@codes_per_request_per_day} per request per day, or the host's
  `c:Countersign.Host.codes_per_day/1` per scope (all through
  `c:Countersign.Host.check_rate/3`).

  With a `:code_worker` in the config the code's delivery job is inserted
  in the transaction that wrote the code, and `:ok` means it is queued.
  Without one the code is delivered here: `:ok`, `{:error, :retry}`, or a
  permanent failure, which also fails a pending request (`fail/3`).
  """
  @spec request_code(Config.t(), Request.t()) :: :ok | {:error, term()}
  def request_code(%Config{} = config, %Request{} = request) do
    now = config.host.now()

    with true <- openable?(request, now) || {:error, :unusable},
         true <- config.host.enabled?(request.scope_id) || {:error, :disabled},
         :ok <- reachable(config, request),
         :ok <- check_code_rates(config, request) do
      issue_code(config, request, Code.generate(), now)
    end
  end

  defp openable?(request, now), do: Request.live?(request, now) or Request.copyable?(request, now)

  defp reachable(config, request) do
    case config.delivery.reachable(with_address(config, request)) do
      :ok -> :ok
      {:error, reason} -> {:error, {:unreachable, reason}}
    end
  end

  defp issue_code(%Config{code_worker: nil} = config, request, code, now) do
    with {:ok, _code} <- insert_code(config, request, code, now) do
      config.delivery.deliver_code(with_address(config, request), code)
      |> after_delivery(config, request)
    end
  end

  defp issue_code(%Config{code_worker: worker} = config, request, code, now) do
    transaction(config, fn ->
      with {:ok, row} <- insert_code(config, request, code, now),
           {:ok, _job} <- Oban.insert(config.oban, worker.job(row, request)) do
        {:ok, :queued}
      end
    end)
    |> case do
      {:ok, :queued} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Delivers the code `code_id` of `request` (a `Countersign.Workers.Code`
  job's work): decrypts it and hands it to
  `c:Countersign.Delivery.deliver_code/2`. A code consumed or past its
  expiry, or a request the signer may no longer open, sends nothing and
  answers `:ok`, and so does a scope switched off since the code was asked
  for (`c:Countersign.Host.enabled?/1`): the code lives 10 minutes, so it is
  dropped rather than held. A permanent failure fails a pending request
  (`fail/3`).
  """
  @spec deliver_code(Config.t(), Request.t(), Ecto.UUID.t()) :: :ok | {:error, term()}
  def deliver_code(%Config{} = config, %Request{} = request, code_id) do
    now = config.host.now()

    with true <- openable?(request, now),
         true <- config.host.enabled?(request.scope_id),
         %Code{} = row <-
           config.repo.one(
             from(c in Code,
               where:
                 c.id == ^code_id and c.signing_request_id == ^request.id and
                   is_nil(c.consumed_at) and c.expires_at > ^now
             )
           ),
         {:ok, code} <- Crypto.decrypt(config, :code, row.code_ciphertext) do
      config.delivery.deliver_code(with_address(config, request), code)
      |> after_delivery(config, request)
    else
      _spent_expired_or_closed -> :ok
    end
  end

  @doc """
  The guesses left on the request's newest unexpired, unconsumed code, `0`
  when it has none.
  """
  @spec code_attempts_left(Config.t(), Request.t()) :: non_neg_integer()
  def code_attempts_left(%Config{} = config, %Request{} = request) do
    case current_code(config, request, config.host.now()) do
      %Code{attempts: attempts} -> max(Code.max_attempts() - attempts, 0)
      nil -> 0
    end
  end

  @doc """
  Checks `code` against the request's newest unexpired, unconsumed code.

  The attempt is spent by a conditional UPDATE before Bcrypt runs, so a
  retried POST never earns an extra guess. On a match the code is consumed
  and `verified_at` is stamped. A signed request inside its copy window
  verifies too, for the copy, and keeps its `verified_at`, the time the
  signer proved the address before signing. Answers `{:ok, request}`,
  `{:error, :invalid_code}` or `{:error, :too_many_attempts}`.
  """
  @spec verify_code(Config.t(), Request.t(), String.t()) ::
          {:ok, Request.t()} | {:error, :invalid_code | :too_many_attempts | :unusable}
  def verify_code(%Config{} = config, %Request{} = request, code) when is_binary(code) do
    now = config.host.now()

    with true <- openable?(request, now) || {:error, :unusable},
         %Code{} = row <- current_code(config, request, now) || :no_code,
         :ok <- spend_attempt(config, row),
         true <- Bcrypt.verify_pass(code, row.code_hash) || {:error, :invalid_code},
         {1, _} <- consume(config, row, now) do
      {:ok, stamp_verified(config, request, now)}
    else
      :no_code ->
        Bcrypt.no_user_verify()
        {:error, :invalid_code}

      {0, _} ->
        {:error, :invalid_code}

      {:error, _} = error ->
        error
    end
  end

  # `verified_at` is the time the signer proved control of the address before
  # signing, part of the signing evidence. A code checked for the copy of a
  # signed request admits the signer to the copy and changes no evidence.
  defp stamp_verified(_config, %Request{status: :signed} = request, _now), do: request

  # The row is not locked here, so the time is appended in the database: two
  # verifications at once both land in `verified_times`. A row signed since
  # this one was read is left alone, as a signed one is above: its evidence
  # never gains a verification after the signature.
  defp stamp_verified(config, request, now) do
    case config.repo.update_all(
           from(r in Request, where: r.id == ^request.id and r.status != :signed, select: r),
           set: [verified_at: now, updated_at: now],
           push: [verified_times: now]
         ) do
      {1, [stamped]} -> stamped
      {0, _} -> config.repo.get!(Request, request.id)
    end
  end

  @doc """
  Records that the signer accepted the configured electronic-records
  disclosure (`Countersign.Config` `:disclosure`): `consented_at`,
  `consent_version` and `consent_sha256`.

  The request row is locked `FOR UPDATE` and re-checked, so a request
  signed or superseded since the caller loaded it is refused. It must be
  live and its code verified within the last
  #{div(@verification_seconds, 60)} minutes. Answers
  `{:error, :no_disclosure}` when the config carries none, and
  `{:error, :not_verified}` before a code was verified or once the
  verification is older than that.

  A verification belongs to the row, not to a caller: the host must bind it
  to the signer's session (the demo keeps the verified request id in the
  session) so that only the browser that entered the code can consent and
  sign.
  """
  @spec consent(Config.t(), Request.t(), meta()) :: {:ok, Request.t()} | {:error, term()}
  def consent(%Config{disclosure: nil}, %Request{}, _meta), do: {:error, :no_disclosure}

  def consent(%Config{disclosure: disclosure} = config, %Request{id: id}, meta) do
    transaction(config, fn ->
      with {:ok, locked} <- lock_request(config, id, :consent) do
        request =
          locked
          |> change(
            consented_at: config.host.now(),
            consent_version: disclosure.version,
            consent_sha256: disclosure.sha256
          )
          |> config.repo.update!()

        :ok = config.host.audit(:consent, request, meta)
        {:ok, request}
      end
    end)
  end

  @doc "How long a verified code lets a signer consent and sign, in seconds."
  @spec verification_seconds() :: pos_integer()
  def verification_seconds, do: @verification_seconds

  @doc """
  Signs the request.

  In one transaction: the host's subject lock first, then the request row
  locked `FOR UPDATE` and re-checked (live, verified within
  `verification_seconds/0`, consented), the subject
  fetched and its content hash compared with the hash the request was sent
  against, then `c:Countersign.Signable.record_signature/4`, and finally the
  request marked `signed` with the returned `signature_ref`.

  `input` carries `:token`, the token in the URL the signing page was opened
  on: the locked row's `token_hash` must be its hash, so a page opened on a
  link that a resend has since replaced signs nothing (`{:error, :unusable}`).
  While the scope is switched off (`c:Countersign.Host.enabled?/1`) nothing
  is signed, the request stays pending, and the answer is
  `{:error, :disabled}`.

  A changed subject (by hash, `{:error, :changed}` from the host, or a
  subject no longer found or signable) marks the request `superseded`,
  audits and notifies `:supersede`, and answers `{:error, :changed}`; a
  role whose line is already signed (`{:error, :already_signed}` from the
  host) supersedes it the same way and answers `{:error, :already_signed}`.
  Any other host error rolls back.
  """
  @spec sign(Config.t(), Request.t(), Countersign.Signable.input() | map()) ::
          {:ok, Request.t()} | {:error, term()}
  def sign(%Config{} = config, %Request{} = request, %{token: token} = input)
      when is_binary(token) do
    meta = Map.take(input, [:ip_address, :user_agent])
    signature_input = Map.drop(input, [:ip_address, :user_agent, :token])

    result =
      transaction(config, fn ->
        :ok = lock_subject(config, request)

        with {:ok, locked} <- lock_request(config, request.id, :sign),
             :ok <- same_token(locked, token),
             :ok <- enabled(config, locked) do
          sign_locked(config, locked, signature_input, meta)
        end
      end)

    case result do
      {:ok, {:superseded, superseded, reason}} ->
        :ok = config.host.notify(:supersede, superseded)
        {:error, reason}

      {:ok, signed} ->
        :ok = config.host.notify(:sign, signed)
        {:ok, signed}

      error ->
        error
    end
  end

  @decline_reason_max 1000

  @doc """
  Ends the request without a signature: `kind` `:declined` (the signer
  refuses) or `:paper_requested` (the signer wants to sign on paper).

  `meta[:token]` is the token in the URL the page was opened on. The same
  checks as `sign/3` hold: in one transaction the request row is locked
  `FOR UPDATE` and re-checked (live, its code verified within
  `verification_seconds/0`), the token must hash to its `token_hash` (else
  `{:error, :unusable}`), and the scope must be switched on (else
  `{:error, :disabled}`, the request stays pending). The row is then marked
  `declined` with `declined_at`, `decline_kind` and the optional
  `meta[:reason]` (at most #{@decline_reason_max} characters, else
  `{:error, :reason_too_long}`), and its token is dropped. Audits and
  notifies `:decline`.
  """
  @spec decline(Config.t(), Request.t(), :declined | :paper_requested, map()) ::
          {:ok, Request.t()} | {:error, term()}
  def decline(%Config{} = config, %Request{id: id}, kind, %{token: token} = meta)
      when kind in [:declined, :paper_requested] and is_binary(token) do
    reason = meta |> Map.get(:reason) |> blank_to_nil()
    audit_meta = Map.take(meta, [:ip_address, :user_agent])

    with :ok <- reason_fits(reason),
         {:ok, declined} <-
           transaction(config, fn ->
             decline_locked(config, id, token, kind, reason, audit_meta)
           end) do
      :ok = config.host.notify(:decline, declined)
      {:ok, declined}
    end
  end

  defp reason_fits(nil), do: :ok

  defp reason_fits(reason) do
    if String.length(reason) > @decline_reason_max, do: {:error, :reason_too_long}, else: :ok
  end

  defp decline_locked(config, id, token, kind, reason, audit_meta) do
    with {:ok, locked} <- lock_request(config, id, :decline),
         :ok <- same_token(locked, token),
         :ok <- enabled(config, locked) do
      declined =
        locked
        |> change(
          status: :declined,
          declined_at: config.host.now(),
          decline_kind: kind,
          decline_reason: reason,
          last_token_ciphertext: nil
        )
        |> config.repo.update!()

      :ok = config.host.audit(:decline, declined, audit_meta)
      {:ok, declined}
    end
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  @doc """
  The subject a live request's signer is about to read, checked against the
  request: under the host's subject lock and the request row locked
  `FOR UPDATE`, the subject must still be found, signable and hash to the
  request's `content_sha256`. Otherwise the request is superseded (audited
  and notified `:supersede`) and the answer is `{:error, :changed}`. A
  request no longer live answers `{:error, :unusable}`.
  """
  @spec review(Config.t(), Request.t()) ::
          {:ok, Countersign.Signable.subject()} | {:error, :changed | :unusable | :not_found}
  def review(%Config{} = config, %Request{} = request) do
    result =
      transaction(config, fn ->
        :ok = lock_subject(config, request)

        with {:ok, locked} <- lock_request(config, request.id, :review) do
          review_locked(config, locked)
        end
      end)

    case result do
      {:ok, {:current, subject}} ->
        {:ok, subject}

      {:ok, {:superseded, superseded, reason}} ->
        :ok = config.host.notify(:supersede, superseded)
        {:error, reason}

      error ->
        error
    end
  end

  @doc """
  The subject of a signed request still inside its copy window
  (`Countersign.Request.copyable?/2`), as it stands now, for the signer's
  copy. Answers `{:error, :unusable}` outside the window.
  """
  @spec copy_subject(Config.t(), Request.t()) ::
          {:ok, Countersign.Signable.subject()} | {:error, :unusable | :not_found}
  def copy_subject(%Config{} = config, %Request{} = request) do
    if Request.copyable?(request, config.host.now()) do
      config.signable.fetch(request.scope_id, request.subject_type, request.subject_id)
    else
      {:error, :unusable}
    end
  end

  @doc """
  The signing link for `request`, rebuilt from its encrypted last token:
  `base_url`, then `sign_path` (`Countersign.Config`, default `"/sign"`),
  then the token.
  """
  @spec link_url(Config.t(), Request.t()) :: {:ok, String.t()} | :error
  def link_url(%Config{} = config, %Request{last_token_ciphertext: ciphertext}) do
    with {:ok, token} <- Crypto.decrypt(config, :token, ciphertext) do
      {:ok, config.base_url <> config.sign_path <> "/" <> token}
    end
  end

  @doc """
  Delivers the request's link through `c:Countersign.Delivery.deliver_link/3`.
  The delivery job of a later release calls this; a host may call it
  directly after `send/3`.

  `{:error, {:permanent, reason}}` from the delivery marks a still-pending
  request `failed` with `failed_reason`, clears its token, audits and
  notifies `:fail`, and is answered as is; the role is then free for a new
  `send/3`. `{:error, :retry}` changes nothing.
  """
  @spec deliver_link(Config.t(), Request.t(), Countersign.Delivery.link_kind()) ::
          Countersign.Delivery.result() | {:error, :no_token}
  def deliver_link(%Config{} = config, %Request{} = request, kind \\ :initial) do
    case link_url(config, request) do
      {:ok, url} ->
        config.delivery.deliver_link(with_address(config, request), url, kind)
        |> after_delivery(config, request)

      :error ->
        {:error, :no_token}
    end
  end

  @doc "The request with its virtual `address` field set to the decrypted address."
  @spec with_address(Config.t(), Request.t()) :: Request.t()
  def with_address(%Config{} = config, %Request{to_address: ciphertext} = request) do
    {:ok, address} = Crypto.decrypt(config, :address, ciphertext)
    %{request | address: address}
  end

  # -- delivery ---------------------------------------------------------------

  defp after_delivery({:error, {:permanent, reason}} = error, config, request) do
    :ok = fail(config, request, reason)
    error
  end

  defp after_delivery(result, _config, _request), do: result

  @doc """
  Ends a still-pending request as `failed` with `reason` (written to
  `failed_reason`), clears its token, and reports `:fail` to
  `c:Countersign.Host.audit/3` and `c:Countersign.Host.notify/2`. A request
  that is no longer pending is left as it is and not reported twice. A
  permanent delivery failure calls it, and so does a delivery job out of
  attempts (`Countersign.Workers.Delivery`).
  """
  @spec fail(Config.t(), Request.t(), term()) :: :ok
  def fail(%Config{} = config, %Request{id: id}, reason) do
    now = config.host.now()

    transaction(config, fn ->
      case config.repo.update_all(
             from(r in Request, where: r.id == ^id and r.status == ^:pending, select: r),
             set: [
               status: :failed,
               failed_reason: inspect(reason),
               last_token_ciphertext: nil,
               updated_at: now
             ]
           ) do
        {1, [failed]} ->
          :ok = config.host.audit(:fail, failed, %{})
          :ok = config.host.notify(:fail, failed)
          {:ok, :failed}

        {0, _} ->
          {:ok, :unchanged}
      end
    end)

    :ok
  end

  # -- send -------------------------------------------------------------------

  defp send_base(config, subject_ref, subject) do
    scope_id = Map.get(subject_ref, :scope_id)
    now = config.host.now()

    %{
      scope_id: scope_id,
      subject_type: subject_ref.subject_type,
      subject_id: subject_ref.subject_id,
      sent_by_ref: Map.get(subject_ref, :sent_by_ref),
      content_sha256: config.signable.content_hash(subject),
      expires_at: DateTime.add(now, config.host.link_days(scope_id), :day),
      last_sent_at: now
    }
  end

  defp insert_all_recipients(config, base, recipients) do
    Enum.reduce_while(recipients, {:ok, []}, fn recipient, {:ok, acc} ->
      case insert_request(config, base, recipient) do
        {:ok, request} -> {:cont, {:ok, [request | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, requests} -> {:ok, Enum.reverse(requests)}
      error -> error
    end
  end

  defp insert_request(config, base, recipient) do
    {token, token_hash} = Token.generate()
    changeset = recipient_changeset(config, base, recipient, token, token_hash)

    case config.repo.insert(changeset) do
      {:ok, request} ->
        {:ok, request}

      {:error, %Ecto.Changeset{errors: errors} = changeset} ->
        if Keyword.has_key?(errors, :role) and
             match?({_, [constraint: :unique, constraint_name: _]}, errors[:role]) do
          {:error, {:request_open, get_field(changeset, :role)}}
        else
          {:error, changeset}
        end
    end
  end

  defp recipient_changeset(config, base, recipient, token, token_hash) do
    %Request{}
    |> cast(Map.new(recipient), [
      :role,
      :signer_name,
      :signer_relationship,
      :signer_ref,
      :delivery_channel
    ])
    |> validate_required([:role, :signer_name, :delivery_channel])
    |> validate_length(:signer_name, max: 200)
    |> validate_length(:signer_relationship, max: 100)
    |> validate_length(:signer_ref, max: 100)
    |> put_address(config, Map.get(recipient, :to_address))
    |> change(base)
    |> change(
      token_hash: token_hash,
      last_token_ciphertext: Crypto.encrypt(config, :token, token)
    )
    |> unique_constraint(:role, name: :signing_requests_one_pending_per_role_index)
    |> unique_constraint(:token_hash, name: :signing_requests_token_hash_index)
  end

  defp put_address(changeset, config, address) when is_binary(address) and address != "" do
    case get_field(changeset, :delivery_channel) do
      nil ->
        changeset

      channel ->
        channel = Atom.to_string(channel)

        changeset
        |> validate_address(channel, address)
        |> change(
          to_address: Crypto.encrypt(config, :address, address),
          to_digest: Crypto.digest(config, channel, address),
          to_hint: Hint.hint(channel, address)
        )
    end
  end

  defp put_address(changeset, _config, _address),
    do: add_error(changeset, :to_address, "can't be blank")

  defp validate_address(changeset, "email", address) do
    if address =~ ~r/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/,
      do: changeset,
      else: add_error(changeset, :to_address, "is not an email address")
  end

  defp validate_address(changeset, "sms", address) do
    digits = Crypto.normalize("sms", address)

    if byte_size(digits) in 10..15,
      do: changeset,
      else: add_error(changeset, :to_address, "is not a phone number")
  end

  # -- codes ------------------------------------------------------------------

  defp check_code_rates(config, %Request{id: id, scope_id: scope_id}) do
    scope_key = "countersign:codes:scope:#{scope_id || "none"}"

    with :ok <-
           config.host.check_rate(
             "countersign:codes:request:#{id}:window",
             @code_window_ms,
             @code_window_limit
           ),
         :ok <-
           config.host.check_rate(
             "countersign:codes:request:#{id}:day",
             @day_ms,
             @codes_per_request_per_day
           ) do
      config.host.check_rate(scope_key, @day_ms, config.host.codes_per_day(scope_id))
    end
  end

  defp insert_code(config, request, code, now) do
    channel = request.delivery_channel

    config.repo.insert(%Code{
      signing_request_id: request.id,
      code_hash: Bcrypt.hash_pwd_salt(code),
      code_ciphertext: Crypto.encrypt(config, :code, code),
      channel: channel,
      expires_at: DateTime.add(now, Code.ttl_seconds(), :second)
    })
  end

  defp current_code(config, request, now) do
    config.repo.one(
      from(c in Code,
        where:
          c.signing_request_id == ^request.id and is_nil(c.consumed_at) and
            c.expires_at > ^now,
        order_by: [desc: c.inserted_at, desc: c.id],
        limit: 1
      )
    )
  end

  defp spend_attempt(config, %Code{id: id}) do
    max = Code.max_attempts()

    case config.repo.update_all(
           from(c in Code, where: c.id == ^id and c.attempts < ^max),
           inc: [attempts: 1]
         ) do
      {1, _} -> :ok
      {0, _} -> {:error, :too_many_attempts}
    end
  end

  defp consume(config, %Code{id: id}, now) do
    config.repo.update_all(
      from(c in Code, where: c.id == ^id and is_nil(c.consumed_at)),
      set: [consumed_at: now, updated_at: now]
    )
  end

  # -- sign -------------------------------------------------------------------

  # The request row, locked FOR UPDATE inside the caller's transaction and
  # re-checked there: live, verified recently enough, and for a signature
  # also consented.
  defp lock_request(config, id, step) do
    request = config.repo.one(from(r in Request, where: r.id == ^id, lock: "FOR UPDATE"))
    now = config.host.now()

    cond do
      is_nil(request) -> {:error, :not_found}
      not Request.live?(request, now) -> {:error, :unusable}
      not verified?(request, now) -> {:error, :not_verified}
      step == :sign and is_nil(request.consented_at) -> {:error, :not_consented}
      true -> {:ok, request}
    end
  end

  defp verified?(%Request{verified_at: nil}, _now), do: false

  defp verified?(%Request{verified_at: verified_at}, now),
    do: DateTime.diff(now, verified_at, :second) <= @verification_seconds

  defp record(config, request, subject, input, meta) do
    if config.signable.content_hash(subject) == request.content_sha256 do
      case config.signable.record_signature(subject, request, input, meta) do
        {:ok, signature_ref} ->
          signed = mark_signed(config, request, signature_ref, input, meta)
          :ok = config.host.audit(:sign, signed, meta)
          :ok = enqueue_certificate(config, signed)
          {:ok, signed}

        {:error, reason} when reason in [:changed, :already_signed] ->
          {:ok, {:superseded, supersede!(config, request, meta), reason}}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:ok, {:superseded, supersede!(config, request, meta), :changed}}
    end
  end

  # The locked request signed, or superseded when its subject is gone or no
  # longer signable.
  defp sign_locked(config, locked, input, meta) do
    case fetch_signable(config, locked) do
      {:ok, subject} -> record(config, locked, subject, input, meta)
      {:error, _gone} -> {:ok, {:superseded, supersede!(config, locked, meta), :changed}}
    end
  end

  # The locked request's subject while it is the one that was sent; else the
  # request superseded.
  defp review_locked(config, locked) do
    with {:ok, subject} <- fetch_signable(config, locked),
         true <- config.signable.content_hash(subject) == locked.content_sha256 do
      {:ok, {:current, subject}}
    else
      _changed -> {:ok, {:superseded, supersede!(config, locked, %{}), :changed}}
    end
  end

  defp lock_subject(config, request) do
    config.host.lock_subject(
      config.repo,
      request.scope_id,
      request.subject_type,
      request.subject_id
    )
  end

  # The URL's token against the locked row's hash, compared in constant time.
  defp same_token(%Request{token_hash: hash}, token) when is_binary(hash) do
    if Plug.Crypto.secure_compare(Token.hash(token), hash), do: :ok, else: {:error, :unusable}
  end

  defp same_token(%Request{}, _token), do: {:error, :unusable}

  defp enabled(config, %Request{scope_id: scope_id}) do
    if config.host.enabled?(scope_id), do: :ok, else: {:error, :disabled}
  end

  defp mark_signed(config, request, signature_ref, input, meta) do
    request
    |> change(
      status: :signed,
      signed_at: config.host.now(),
      signature_ref: to_string(signature_ref),
      sign_method: Map.get(input, :method),
      sign_ip: Map.get(meta, :ip_address),
      sign_user_agent: Map.get(meta, :user_agent),
      last_token_ciphertext: nil
    )
    |> config.repo.update!()
  end

  # The certificate job, in the sign transaction, when the config names a
  # `:certificate_worker`; a rollback takes the job with it.
  defp enqueue_certificate(%Config{certificate_worker: nil}, _signed), do: :ok

  defp enqueue_certificate(%Config{certificate_worker: worker} = config, signed) do
    {:ok, _job} = Oban.insert(config.oban, worker.job(signed))
    :ok
  end

  defp supersede!(config, request, meta) do
    superseded =
      request
      |> change(status: :superseded, last_token_ciphertext: nil)
      |> config.repo.update!()

    :ok = config.host.audit(:supersede, superseded, meta)
    superseded
  end

  # -- shared -----------------------------------------------------------------

  defp fetch_signable(config, %Request{} = request),
    do: fetch_signable(config, request.scope_id, request.subject_type, request.subject_id)

  defp fetch_signable(config, scope_id, type, id) do
    with {:ok, subject} <- config.signable.fetch(scope_id, type, id) do
      if config.signable.signable?(subject), do: {:ok, subject}, else: {:error, :not_signable}
    end
  end

  # Runs `fun` in a transaction; an `{:error, _}` result rolls back and is
  # returned as is, anything else commits and is returned as `{:ok, value}`.
  defp transaction(config, fun) do
    config.repo.transaction(fn ->
      case fun.() do
        {:ok, value} -> value
        {:error, reason} -> config.repo.rollback(reason)
      end
    end)
  end
end
