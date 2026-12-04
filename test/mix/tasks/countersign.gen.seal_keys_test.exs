defmodule Mix.Tasks.Countersign.Gen.SealKeysTest do
  # Mix.shell is global, and the migration task test (async) resets it.
  use ExUnit.Case, async: false

  alias Countersign.Seal
  alias Countersign.Seal.Cert
  alias Mix.Tasks.Countersign.Gen.SealKeys

  @moduletag :tmp_dir
  @fixture Path.expand("../../fixtures/seal/one_page.pdf", __DIR__)

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  test "writes both pairs, keys private, that seal/3 takes and verify/1 names", %{tmp_dir: dir} do
    SealKeys.run(["--out", dir, "--subject", "Acme seal", "--org", "Acme Care", "--years", "2"])

    read = &File.read!(Path.join(dir, &1))

    assert {:ok, {:ed25519, ed}} =
             Cert.from_pem(read.("ed25519_cert.pem"), read.("ed25519_key.pem"))

    assert {:ok, {{:slh_dsa, :slh_dsa_sha2_192s}, slh}} =
             Cert.from_pem(read.("slh_dsa_cert.pem"), read.("slh_dsa_key.pem"))

    for key <- ~w(ed25519_key.pem slh_dsa_key.pem) do
      assert File.stat!(Path.join(dir, key)).mode |> Bitwise.band(0o777) == 0o600
    end

    {:ok, sealed} = Seal.seal(File.read!(@fixture), %{ed25519: ed, slh_dsa: slh})

    assert {:ok, [%{subject: "Acme seal (Ed25519)"}, %{subject: "Acme seal (SLH-DSA-SHA2-192S)"}]} =
             Seal.verify(sealed)

    assert_received {:mix_shell, :info, ["Wrote " <> _]}
  end

  test "refuses to overwrite and refuses an unknown set", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "ed25519_key.pem"), "keep me")

    assert_raise Mix.Error, ~r/already holds ed25519_key.pem/, fn ->
      SealKeys.run(["--out", dir])
    end

    assert File.read!(Path.join(dir, "ed25519_key.pem")) == "keep me"

    assert_raise Mix.Error, ~r/--variant must be one of/, fn ->
      SealKeys.run(["--out", Path.join(dir, "new"), "--variant", "rsa_4096"])
    end

    assert_raise Mix.Error, ~r/--out is required/, fn -> SealKeys.run([]) end

    assert_raise Mix.Error, ~r/--years must be positive/, fn ->
      SealKeys.run(["--out", Path.join(dir, "new"), "--years", "0"])
    end
  end
end
