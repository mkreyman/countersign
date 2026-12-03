defmodule Countersign.Code do
  @moduledoc """
  A signing code (`signing_codes`): a six-digit one-time code sent to the
  address the link went to.

  The code is stored as a Bcrypt hash (`code_hash`) and, encrypted, as
  `code_ciphertext`, so it never travels in clear through job arguments. It
  expires 10 minutes after it is issued and allows `max_attempts/0`
  guesses, each spent by a conditional UPDATE before Bcrypt runs.
  """

  use Ecto.Schema

  @ttl_seconds 600
  @max_attempts 5

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          signing_request_id: Ecto.UUID.t() | nil,
          code_hash: String.t() | nil,
          code_ciphertext: binary() | nil,
          channel: :email | :sms | nil,
          expires_at: DateTime.t() | nil,
          attempts: non_neg_integer() | nil,
          consumed_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "signing_codes" do
    belongs_to :signing_request, Countersign.Request
    field :code_hash, :string, redact: true
    field :code_ciphertext, :binary, redact: true
    field :channel, Ecto.Enum, values: [:email, :sms]
    field :expires_at, :utc_datetime_usec
    field :attempts, :integer, default: 0
    field :consumed_at, :utc_datetime_usec

    timestamps()
  end

  @doc "Seconds a code stays valid after it is issued."
  @spec ttl_seconds() :: pos_integer()
  def ttl_seconds, do: @ttl_seconds

  @doc "Guesses allowed per code."
  @spec max_attempts() :: pos_integer()
  def max_attempts, do: @max_attempts

  @doc """
  A uniformly random six-digit code, `"000000"` to `"999999"`.

  Drawn by rejection sampling from 24 random bits, so no value is more
  likely than another (a plain `rem` over 2^24 would favour the low values).
  """
  @spec generate() :: String.t()
  def generate do
    <<n::unsigned-24>> = :crypto.strong_rand_bytes(3)

    # 16_000_000 is the largest multiple of 1_000_000 not above 2^24.
    if n < 16_000_000 do
      n |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
    else
      generate()
    end
  end
end
