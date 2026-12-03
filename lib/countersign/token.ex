defmodule Countersign.Token do
  @moduledoc """
  Signing-link tokens: 32 random bytes, URL-safe base64 without padding.

  Only the SHA-256 hash of a token is stored (`signing_requests.token_hash`);
  the token itself exists in the link and, encrypted, in
  `last_token_ciphertext` for the reminder.
  """

  @bytes 32
  @encoded_length 43

  @doc "A new token and its hash."
  @spec generate() :: {token :: String.t(), hash :: binary()}
  def generate do
    token = @bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    {token, hash(token)}
  end

  @doc "The SHA-256 hash of `token` (32 bytes)."
  @spec hash(String.t()) :: binary()
  def hash(token) when is_binary(token), do: :crypto.hash(:sha256, token)

  @doc """
  Whether `token` has the shape `generate/0` produces. A lookup checks this
  first, so a malformed path segment never reaches the database.
  """
  @spec valid_format?(term()) :: boolean()
  def valid_format?(token) when is_binary(token) and byte_size(token) == @encoded_length do
    match?({:ok, <<_::binary-size(@bytes)>>}, Base.url_decode64(token, padding: false))
  end

  def valid_format?(_token), do: false
end
