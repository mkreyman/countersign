defmodule Countersign.Crypto do
  @moduledoc """
  Encryption and digests under keys derived from the host's
  `secret_key_base` (`Countersign.Config`).

  * Addresses and tokens are encrypted with `Plug.Crypto.MessageEncryptor`
    (AES-256-GCM), each purpose under its own derived key pair, so a token
    ciphertext can never be decrypted as an address or the other way round.
  * An address digest is HMAC-SHA256 of the normalised address under its own
    derived key: equal addresses give equal digests, and the digest reveals
    nothing without the secret.
  """

  alias Countersign.Config
  alias Plug.Crypto.KeyGenerator
  alias Plug.Crypto.MessageEncryptor

  @type purpose :: :address | :token | :code

  @doc "Encrypts `plaintext` for `purpose`."
  @spec encrypt(Config.t(), purpose(), String.t()) :: binary()
  def encrypt(%Config{} = config, purpose, plaintext) when is_binary(plaintext) do
    {secret, sign_secret} = keys(config, purpose)
    MessageEncryptor.encrypt(plaintext, secret, sign_secret)
  end

  @doc "Decrypts what `encrypt/3` produced for the same `purpose`."
  @spec decrypt(Config.t(), purpose(), binary() | nil) :: {:ok, String.t()} | :error
  def decrypt(_config, _purpose, nil), do: :error

  def decrypt(%Config{} = config, purpose, ciphertext) when is_binary(ciphertext) do
    {secret, sign_secret} = keys(config, purpose)
    MessageEncryptor.decrypt(ciphertext, secret, sign_secret)
  end

  @doc """
  HMAC-SHA256 (32 bytes) of the normalised `address` on `channel`.

  An email is trimmed and lowercased; a phone number keeps its digits only,
  with a leading US country code `1` dropped from an 11-digit number.
  """
  @spec digest(Config.t(), String.t(), String.t()) :: binary()
  def digest(%Config{} = config, channel, address) do
    key = derive(config, "countersign address digest")
    :crypto.mac(:hmac, :sha256, key, normalize(channel, address))
  end

  @doc "The normalised form of `address` that `digest/3` hashes."
  @spec normalize(String.t(), String.t()) :: String.t()
  def normalize("email", address), do: address |> String.trim() |> String.downcase()

  def normalize("sms", number) do
    case String.replace(number, ~r/\D/, "") do
      "1" <> rest when byte_size(rest) == 10 -> rest
      digits -> digits
    end
  end

  defp keys(config, purpose) when purpose in [:address, :token, :code] do
    {derive(config, "countersign #{purpose} encryption"),
     derive(config, "countersign #{purpose} signing")}
  end

  defp derive(%Config{secret_key_base: secret}, salt) do
    KeyGenerator.generate(secret, salt, length: 32, cache: Plug.Crypto.Keys)
  end
end
