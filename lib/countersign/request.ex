defmodule Countersign.Request do
  @moduledoc """
  A signing request (`signing_requests`): one invitation to one remote signer
  to sign one role of one subject.

  The delivery address is stored encrypted (`to_address`), as a keyed digest
  (`to_digest`) and as a masked hint (`to_hint`). The link token is stored
  only as its SHA-256 hash (`token_hash`) and, encrypted, as
  `last_token_ciphertext` while the request is pending. The virtual
  `address` field holds the decrypted address only while Countersign hands
  the request to a `Countersign.Delivery` callback; it is never persisted
  and is redacted from `inspect/2`.
  """

  use Ecto.Schema

  @statuses [:pending, :signed, :declined, :expired, :revoked, :superseded, :failed]
  @copy_days 30
  @channels [:email, :sms]
  @decline_kinds [:declined, :paper_requested]

  @type status :: :pending | :signed | :declined | :expired | :revoked | :superseded | :failed

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          scope_id: Ecto.UUID.t() | nil,
          subject_type: String.t() | nil,
          subject_id: String.t() | nil,
          role: String.t() | nil,
          signer_name: String.t() | nil,
          signer_relationship: String.t() | nil,
          signer_ref: String.t() | nil,
          delivery_channel: :email | :sms | nil,
          to_address: binary() | nil,
          to_digest: binary() | nil,
          to_hint: String.t() | nil,
          address: String.t() | nil,
          token_hash: binary() | nil,
          last_token_ciphertext: binary() | nil,
          content_sha256: String.t() | nil,
          status: status() | nil,
          expires_at: DateTime.t() | nil,
          sent_by_ref: String.t() | nil,
          send_count: non_neg_integer() | nil,
          last_sent_at: DateTime.t() | nil,
          reminded_at: DateTime.t() | nil,
          opened_at: DateTime.t() | nil,
          verified_at: DateTime.t() | nil,
          consented_at: DateTime.t() | nil,
          consent_version: pos_integer() | nil,
          consent_sha256: String.t() | nil,
          signed_at: DateTime.t() | nil,
          signature_ref: String.t() | nil,
          declined_at: DateTime.t() | nil,
          decline_reason: String.t() | nil,
          decline_kind: :declined | :paper_requested | nil,
          revoked_at: DateTime.t() | nil,
          revoked_by_ref: String.t() | nil,
          revoke_reason: String.t() | nil,
          failed_reason: String.t() | nil,
          certificate_ref: String.t() | nil,
          resent_times: [DateTime.t()],
          verified_times: [DateTime.t()],
          sign_method: :drawn | :typed | nil,
          sign_ip: String.t() | nil,
          sign_user_agent: String.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "signing_requests" do
    field :scope_id, :binary_id
    field :subject_type, :string
    field :subject_id, :string
    field :role, :string
    field :signer_name, :string
    field :signer_relationship, :string
    field :signer_ref, :string
    field :delivery_channel, Ecto.Enum, values: @channels
    field :to_address, :binary, redact: true
    field :to_digest, :binary, redact: true
    field :to_hint, :string
    field :address, :string, virtual: true, redact: true
    field :token_hash, :binary, redact: true
    field :last_token_ciphertext, :binary, redact: true
    field :content_sha256, :string
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :expires_at, :utc_datetime_usec
    field :sent_by_ref, :string
    field :send_count, :integer, default: 1
    field :last_sent_at, :utc_datetime_usec
    field :reminded_at, :utc_datetime_usec
    field :opened_at, :utc_datetime_usec
    field :verified_at, :utc_datetime_usec
    field :consented_at, :utc_datetime_usec
    field :consent_version, :integer
    field :consent_sha256, :string
    field :signed_at, :utc_datetime_usec
    field :signature_ref, :string
    field :declined_at, :utc_datetime_usec
    field :decline_reason, :string
    field :decline_kind, Ecto.Enum, values: @decline_kinds
    field :revoked_at, :utc_datetime_usec
    field :revoked_by_ref, :string
    field :revoke_reason, :string
    field :failed_reason, :string
    field :certificate_ref, :string
    field :resent_times, {:array, :utc_datetime_usec}, default: []
    field :verified_times, {:array, :utc_datetime_usec}, default: []
    field :sign_method, Ecto.Enum, values: [:drawn, :typed]
    field :sign_ip, :string
    field :sign_user_agent, :string

    has_many :codes, Countersign.Code, foreign_key: :signing_request_id

    timestamps()
  end

  @doc "Every status a request can hold."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc "The delivery channels a request can use."
  @spec channels() :: [:email | :sms]
  def channels, do: @channels

  @doc "Whether the request is pending and not yet past `expires_at` at `now`."
  @spec live?(t(), DateTime.t()) :: boolean()
  def live?(%__MODULE__{status: :pending, expires_at: expires_at}, now),
    do: DateTime.compare(expires_at, now) == :gt

  def live?(%__MODULE__{}, _now), do: false

  @doc """
  Whether a signed request's signer may still get a copy at `now`: within
  #{@copy_days} days of `signed_at`.
  """
  @spec copyable?(t(), DateTime.t()) :: boolean()
  def copyable?(%__MODULE__{status: :signed, signed_at: %DateTime{} = signed_at}, now),
    do: DateTime.diff(now, signed_at, :second) < @copy_days * 86_400

  def copyable?(%__MODULE__{}, _now), do: false

  @doc "Days after signing that the signer may get a copy through the link."
  @spec copy_days() :: pos_integer()
  def copy_days, do: @copy_days
end
