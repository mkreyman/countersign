defmodule Countersign.SealExternalTest do
  # AC-135.11.8: the seal as other tools read it. poppler's pdfsig parses
  # both signatures; OpenSSL's CMS verifier checks both cryptographically.
  # pdfsig's NSS and GnuPG backends verify no Ed25519 CMS today, OpenSSL's
  # own included (the PR shows the control), so its verdict on the Ed25519
  # signature is recorded, not asserted.
  use ExUnit.Case, async: true

  alias Countersign.Seal
  alias Countersign.Seal.Cert
  alias Countersign.Seal.DER

  @moduletag :external_tool
  @moduletag :tmp_dir
  @fixture Path.expand("../fixtures/seal/one_page.pdf", __DIR__)

  setup_all do
    ed = Cert.self_signed(:ed25519, "External Ed25519")
    slh = Cert.self_signed({:slh_dsa, :slh_dsa_sha2_192s}, "External SLH-DSA")
    {:ok, sealed} = Seal.seal(File.read!(@fixture), %{ed25519: ed, slh_dsa: slh})
    %{sealed: sealed}
  end

  test "pdfsig parses both signatures without error", %{sealed: sealed, tmp_dir: dir} do
    path = Path.join(dir, "sealed.pdf")
    File.write!(path, sealed)

    # pdfsig exits non-zero whenever a signature reports invalid, which the
    # Ed25519 one does under every poppler backend today; the parse is the check.
    {out, _status} = System.cmd(tool!("pdfsig"), [path], stderr_to_stdout: true)
    assert out =~ "Digital Signature Info of:", out

    assert out =~ ~r/Signature #1:.*Signature Field Name: Seal \d+ ed25519/s
    assert out =~ ~r/Signer Certificate Common Name: External Ed25519/
    assert out =~ ~r/Signature #2:.*Signature Field Name: Seal \d+ slh_dsa/s
    assert length(Regex.scan(~r/Signature Type: ETSI\.CAdES\.detached/, out)) == 2
    assert out =~ ~r/Signature #2:.*Total document signed/s
    refute out =~ ~r/Syntax Error|Decoding failed/i
  end

  test "openssl cms verifies both signatures over their byte ranges", %{
    sealed: sealed,
    tmp_dir: dir
  } do
    openssl = tool!("openssl")

    ~r/\/ByteRange\s*\[\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*\]/
    |> Regex.scan(sealed, capture: :all_but_first)
    |> Enum.with_index()
    |> Enum.each(fn {nums, i} ->
      [a, b, c, d] = Enum.map(nums, &String.to_integer/1)
      content = Path.join(dir, "content#{i}.bin")
      cms = Path.join(dir, "cms#{i}.der")
      File.write!(content, binary_part(sealed, a, b) <> binary_part(sealed, c, d))

      {:ok, {_, _, der}, _} =
        sealed |> binary_part(b + 1, c - b - 2) |> Base.decode16!() |> DER.take()

      File.write!(cms, der)

      args =
        ~w(cms -verify -binary -inform DER -noverify -out /dev/null -in #{cms} -content #{content})

      {out, status} = System.cmd(openssl, args, stderr_to_stdout: true)
      assert status == 0 and out =~ "Verification successful", "signature #{i + 1}: #{out}"
    end)
  end

  defp tool!(name), do: System.find_executable(name) || flunk("#{name} is not on PATH")
end
