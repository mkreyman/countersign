defmodule Countersign.Requests do
  @moduledoc """
  The signing-request lifecycle.

  This release carries the path a signer walks: `send/3` creates requests,
  `open/2` resolves a link token, `request_code/2` and `verify_code/3` prove
  control of the address, `consent/3` records the electronic-records
  consent and `sign/3` records the signature through the host's
  `c:Countersign.Signable.record_signature/4`. Resend, revoke, supersede,
  decline, reminders and expiry follow in later releases.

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
  """
  @spec send(Config.t(), subject_ref(), [recipient()]) ::
          {:ok, [Request.t()]} | {:error, term()}
  def send(%Config{} = config, %{subject_type: type, subject_id: id} = subject_ref, recipients)
      when is_binary(type) and is_binary(id) and is_list(recipients) and recipients != [] do
    scope_id = Map.get(subject_ref, :scope_id)

    if config.host.enabled?(scope_id) do
      transaction(config, fn ->
        :ok = config.host.lock_subject(config.repo, scope_id, type, id)
        send_locked(config, subject_ref, recipients)
      end)
    else
      {:error, :disabled}
    end
  end

  defp send_locked(config, %{subject_type: type, subject_id: id} = subject_ref, recipients) do
    scope_id = Map.get(subject_ref, :scope_id)

    with {:ok, subject} <- fetch_signable(config, scope_id, type, id),
         base = send_base(config, subject_ref, subject),
         {:ok, requests} <- insert_all_recipients(config, base, recipients) do
      Enum.each(requests, &(:ok = config.host.audit(:send, &1, %{})))
      {:ok, requests}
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
  def open(%Config{} = config, token) do
    with true <- Token.valid_format?(token),
         %Request{} = request <- config.repo.get_by(Request, token_hash: Token.hash(token)) do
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
  Issues a new six-digit code for a live request and delivers it to the
  request's own address and channel.

  Limited to #{@code_window_limit} codes per request per 10 minutes,
  #{@codes_per_request_per_day} per request per day, and the host's
  `c:Countersign.Host.codes_per_day/1` per scope, through
  `c:Countersign.Host.check_rate/3`. Answers `:ok`,
  `{:error, :rate_limited}`, `{:error, :unusable}` or the delivery's error;
  a permanent delivery failure also fails the request (`deliver_link/3`).
  """
  @spec request_code(Config.t(), Request.t()) :: :ok | {:error, term()}
  def request_code(%Config{} = config, %Request{} = request) do
    now = config.host.now()

    with true <- Request.live?(request, now) || {:error, :unusable},
         :ok <- check_code_rates(config, request),
         code = Code.generate(),
         {:ok, _code} <- insert_code(config, request, code, now) do
      config.delivery.deliver_code(with_address(config, request), code)
      |> after_delivery(config, request)
    end
  end

  @doc """
  Checks `code` against the request's newest unexpired, unconsumed code.

  The attempt is spent by a conditional UPDATE before Bcrypt runs, so a
  retried POST never earns an extra guess. On a match the code is consumed
  and `verified_at` is stamped. Answers `{:ok, request}`,
  `{:error, :invalid_code}` or `{:error, :too_many_attempts}`.
  """
  @spec verify_code(Config.t(), Request.t(), String.t()) ::
          {:ok, Request.t()} | {:error, :invalid_code | :too_many_attempts | :unusable}
  def verify_code(%Config{} = config, %Request{} = request, code) when is_binary(code) do
    now = config.host.now()

    with true <- Request.live?(request, now) || {:error, :unusable},
         %Code{} = row <- current_code(config, request, now) || :no_code,
         :ok <- spend_attempt(config, row),
         true <- Bcrypt.verify_pass(code, row.code_hash) || {:error, :invalid_code},
         {1, _} <- consume(config, row, now) do
      request = change(request, verified_at: now) |> config.repo.update!()
      {:ok, request}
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

  A changed subject (by hash, or `{:error, :changed}` from the host) marks
  the request `superseded`, audits and notifies `:supersede`, and answers
  `{:error, :changed}`;
  `{:error, :already_signed}` and any other host error roll back.
  """
  @spec sign(Config.t(), Request.t(), Countersign.Signable.input() | map()) ::
          {:ok, Request.t()} | {:error, term()}
  def sign(%Config{} = config, %Request{} = request, input) when is_map(input) do
    meta = Map.take(input, [:ip_address, :user_agent])
    signature_input = Map.drop(input, [:ip_address, :user_agent])

    result =
      transaction(config, fn ->
        :ok =
          config.host.lock_subject(
            config.repo,
            request.scope_id,
            request.subject_type,
            request.subject_id
          )

        with {:ok, locked} <- lock_request(config, request.id, :sign),
             {:ok, subject} <- fetch_signable(config, locked) do
          record(config, locked, subject, signature_input, meta)
        end
      end)

    case result do
      {:ok, {:superseded, superseded}} ->
        :ok = config.host.notify(:supersede, superseded)
        {:error, :changed}

      {:ok, signed} ->
        :ok = config.host.notify(:sign, signed)
        {:ok, signed}

      error ->
        error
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

  # A permanent failure ends the request: only a pending row moves, so a
  # request signed or failed meanwhile is left as it is and not reported twice.
  defp after_delivery({:error, {:permanent, reason}} = error, config, %Request{id: id}) do
    now = config.host.now()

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

      {0, _} ->
        :ok
    end

    error
  end

  defp after_delivery(result, _config, _request), do: result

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
          signed = mark_signed(config, request, signature_ref, meta)
          :ok = config.host.audit(:sign, signed, meta)
          {:ok, signed}

        {:error, :changed} ->
          {:ok, {:superseded, supersede!(config, request, meta)}}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:ok, {:superseded, supersede!(config, request, meta)}}
    end
  end

  defp mark_signed(config, request, signature_ref, meta) do
    request
    |> change(
      status: :signed,
      signed_at: config.host.now(),
      signature_ref: to_string(signature_ref),
      sign_ip: Map.get(meta, :ip_address),
      sign_user_agent: Map.get(meta, :user_agent),
      last_token_ciphertext: nil
    )
    |> config.repo.update!()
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
