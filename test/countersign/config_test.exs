defmodule Countersign.ConfigTest do
  use ExUnit.Case, async: true

  alias Countersign.Config

  defmodule HalfSignable do
    @moduledoc false
    def fetch(_scope_id, _type, _id), do: {:error, :not_found}
    def content_hash(_subject), do: ""
  end

  defp valid do
    [
      repo: Countersign.Test.Repo,
      host: Countersign.TestHost,
      signable: Countersign.TestHost,
      delivery: Countersign.TestHost,
      base_url: "https://sign.example.test/",
      secret_key_base: String.duplicate("s", 64)
    ]
  end

  test "builds a config and trims the base URL" do
    assert %Config{base_url: "https://sign.example.test", disclosure: disclosure} =
             Config.new!(valid())

    assert disclosure == Countersign.Disclosure.default()
    assert %Config{} = Config.new!(Map.new(valid()))
  end

  test "defaults sign_path to /sign, trims a trailing slash and refuses a relative path" do
    assert %Config{sign_path: "/sign"} = Config.new!(valid())
    assert %Config{sign_path: "/e-sign"} = Config.new!(valid() ++ [sign_path: "/e-sign/"])

    assert_raise ArgumentError, ~r/:sign_path must be an absolute path/, fn ->
      Config.new!(valid() ++ [sign_path: "sign"])
    end
  end

  test "defaults the session key, the code worker and the Oban name, and refuses an empty key" do
    assert %Config{session_key: "countersign", code_worker: nil, oban: Oban} =
             Config.new!(valid())

    assert %Config{session_key: "remote_signing"} =
             Config.new!(valid() ++ [session_key: "remote_signing"])

    assert_raise ArgumentError, ~r/:session_key must be a non-empty string/, fn ->
      Config.new!(valid() ++ [session_key: ""])
    end
  end

  test "takes no client IP session key by default, a non-empty one when given" do
    assert %Config{client_ip_session_key: nil} = Config.new!(valid())

    assert %Config{client_ip_session_key: "client_ip"} =
             Config.new!(valid() ++ [client_ip_session_key: "client_ip"])

    assert_raise ArgumentError, ~r/:client_ip_session_key must be a non-empty string/, fn ->
      Config.new!(valid() ++ [client_ip_session_key: ""])
    end
  end

  test "names a missing key" do
    assert_raise ArgumentError, ~r/missing \[:delivery\]/, fn ->
      valid() |> Keyword.delete(:delivery) |> Config.new!()
    end
  end

  test "names an unknown key" do
    assert_raise ArgumentError, ~r/unknown keys \[:colour\]/, fn ->
      Config.new!(valid() ++ [colour: :blue])
    end
  end

  test "names every callback a module does not export" do
    message =
      assert_raise ArgumentError, fn ->
        valid() |> Keyword.put(:signable, HalfSignable) |> Config.new!()
      end

    assert message.message =~ "does not implement Countersign.Signable"
    assert message.message =~ "signable?/1"
    assert message.message =~ "record_signature/4"
    refute message.message =~ "fetch/3"
  end

  test "refuses a module that does not exist" do
    assert_raise ArgumentError, ~r/:host module Nope cannot be loaded/, fn ->
      valid() |> Keyword.put(:host, Nope) |> Config.new!()
    end
  end

  test "refuses a repo that is not an Ecto.Repo, a relative base URL and a short secret" do
    assert_raise ArgumentError, ~r/is not an Ecto.Repo/, fn ->
      valid() |> Keyword.put(:repo, Enum) |> Config.new!()
    end

    assert_raise ArgumentError, ~r/absolute http\(s\) URL/, fn ->
      valid() |> Keyword.put(:base_url, "/sign") |> Config.new!()
    end

    assert_raise ArgumentError, ~r/at least 64 bytes/, fn ->
      valid() |> Keyword.put(:secret_key_base, "short") |> Config.new!()
    end
  end

  test "computes the disclosure hash and refuses a mismatched one" do
    config = Config.new!(valid() ++ [disclosure: %{version: 2, text: "Sign here."}])

    assert config.disclosure.sha256 ==
             Base.encode16(:crypto.hash(:sha256, "Sign here."), case: :lower)

    assert_raise ArgumentError, ~r/does not match its text/, fn ->
      Config.new!(valid() ++ [disclosure: %{version: 2, text: "Sign here.", sha256: "00"}])
    end
  end
end
