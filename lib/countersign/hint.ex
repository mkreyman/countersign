defmodule Countersign.Hint do
  @moduledoc """
  The masked form of a delivery address, the only form a screen shows:
  `m•••@gmail.com` for an email, `•••-•••-0142` for a phone number.
  """

  @mask "•••"

  @doc """
  The hint for `address` on `channel` (`"email"` or `"sms"`).

      iex> Countersign.Hint.hint("email", "Mary.Smith@Gmail.com")
      "m•••@gmail.com"

      iex> Countersign.Hint.hint("sms", "+1 (303) 555-0142")
      "•••-•••-0142"
  """
  @spec hint(String.t(), String.t()) :: String.t()
  def hint("email", address), do: email(address)
  def hint("sms", address), do: phone(address)

  @doc "Masks an email address down to its first character and its domain."
  @spec email(String.t()) :: String.t()
  def email(address) when is_binary(address) do
    case address |> String.trim() |> String.downcase() |> String.split("@") do
      [local, domain] when local != "" and domain != "" ->
        String.first(local) <> @mask <> "@" <> domain

      _ ->
        @mask
    end
  end

  @doc "Masks a phone number down to its last four digits."
  @spec phone(String.t()) :: String.t()
  def phone(number) when is_binary(number) do
    digits = String.replace(number, ~r/\D/, "")

    if byte_size(digits) >= 4 do
      @mask <> "-" <> @mask <> "-" <> String.slice(digits, -4, 4)
    else
      @mask
    end
  end
end
