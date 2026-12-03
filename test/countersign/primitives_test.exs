defmodule Countersign.PrimitivesTest do
  use ExUnit.Case, async: true

  alias Countersign.Code
  alias Countersign.Crypto
  alias Countersign.Hint
  alias Countersign.Token

  doctest Countersign.Hint

  defp config, do: Countersign.TestHost.config()

  describe "Token" do
    test "is 32 random bytes, url-safe, hashed with SHA-256" do
      {token, hash} = Token.generate()
      assert byte_size(token) == 43
      assert token =~ ~r/\A[A-Za-z0-9_-]+\z/
      assert hash == :crypto.hash(:sha256, token)
      assert Token.valid_format?(token)
      refute Token.valid_format?("short")
      refute Token.valid_format?(String.duplicate("!", 43))
      refute Token.valid_format?(nil)
      refute elem(Token.generate(), 0) == token
    end
  end

  describe "Hint" do
    test "masks addresses and degrades to the mask alone" do
      assert Hint.email("a@b.co") == "a•••@b.co"
      assert Hint.email("nonsense") == "•••"
      assert Hint.phone("12") == "•••"
    end
  end

  describe "Crypto" do
    test "round-trips each purpose and refuses another purpose's ciphertext" do
      ciphertext = Crypto.encrypt(config(), :address, "mary@example.com")
      refute ciphertext =~ "mary"
      assert {:ok, "mary@example.com"} = Crypto.decrypt(config(), :address, ciphertext)
      assert :error = Crypto.decrypt(config(), :token, ciphertext)
      assert :error = Crypto.decrypt(config(), :token, nil)
    end

    test "refuses a ciphertext made under another secret" do
      other = Countersign.TestHost.config(secret_key_base: String.duplicate("o", 64))
      ciphertext = Crypto.encrypt(other, :address, "mary@example.com")
      assert :error = Crypto.decrypt(config(), :address, ciphertext)
    end

    test "digests the normalised address" do
      assert Crypto.digest(config(), "email", " Mary@Example.COM ") ==
               Crypto.digest(config(), "email", "mary@example.com")

      assert Crypto.digest(config(), "sms", "+1 (303) 555-0142") ==
               Crypto.digest(config(), "sms", "303.555.0142")

      assert byte_size(Crypto.digest(config(), "sms", "3035550142")) == 32

      refute Crypto.digest(config(), "sms", "3035550142") ==
               Crypto.digest(config(), "sms", "3035550143")
    end
  end

  describe "Code" do
    test "is always six digits" do
      for _ <- 1..500, do: assert(Code.generate() =~ ~r/\A\d{6}\z/)
    end
  end
end
