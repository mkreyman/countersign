defmodule Countersign.SealTest do
  use ExUnit.Case, async: true

  alias Countersign.Seal
  alias Countersign.Seal.Alg
  alias Countersign.Seal.Cert
  alias Countersign.Seal.CMS
  alias Countersign.Seal.DER

  @fixture Path.expand("../fixtures/seal/one_page.pdf", __DIR__)
  @slh {:slh_dsa, :slh_dsa_sha2_192s}

  # SLH-DSA keys take a moment to sign with, so the module makes one pair of
  # each and one sealed copy, and every test reads those.
  setup_all do
    pdf = File.read!(@fixture)
    ed = Cert.self_signed(:ed25519, "Seal test Ed25519", org: "Countersign")
    slh = Cert.self_signed(@slh, "Seal test SLH-DSA", org: "Countersign")
    {:ok, sealed} = Seal.seal(pdf, %{ed25519: ed, slh_dsa: slh})
    %{pdf: pdf, ed: ed, slh: slh, sealed: sealed}
  end

  # AC-135.11.5: an OTP that cannot sign with SLH-DSA fails here, never skips.
  test "this OTP signs with SLH-DSA-SHA2-192s" do
    assert :slh_dsa_sha2_192s in :crypto.supports(:public_keys),
           "crypto:info_lib() = #{inspect(:crypto.info_lib())}: SLH-DSA needs OpenSSL 3.5 or later"
  end

  describe "seal/3 (AC-135.11.1)" do
    test "appends one update per key, Ed25519 then SLH-DSA, after the untouched original",
         %{pdf: pdf, sealed: sealed} do
      assert binary_part(sealed, 0, byte_size(pdf)) == pdf
      assert length(Regex.scan(~r/%%EOF/, sealed)) == length(Regex.scan(~r/%%EOF/, pdf)) + 2

      assert [ed_field, slh_field] =
               Regex.scan(~r/\/T \(Seal \d+ (\w+)\)/, sealed, capture: :all_but_first)

      assert {ed_field, slh_field} == {["ed25519"], ["slh_dsa"]}

      for dict <- sig_dicts(sealed) do
        assert dict =~ "/Type /Sig"
        assert dict =~ "/Filter /Adobe.PPKLite"
        assert dict =~ "/SubFilter /ETSI.CAdES.detached"
        assert dict =~ ~r/\/M \(D:\d{14}\+00'00'\)/
      end
    end

    test "each signature field is an invisible widget on page 1 in the catalog's form", %{
      sealed: sealed
    } do
      assert length(Regex.scan(~r/\/FT \/Sig/, sealed)) == 2
      assert length(Regex.scan(~r/\/Rect \[0 0 0 0\]/, sealed)) == 2
      assert length(Regex.scan(~r/\/F 132/, sealed)) == 2

      # The second update's form carries both fields and the page both widgets.
      [last_fields] = sealed |> last_match(~r/\/Fields \[([^\]]*)\]/)
      assert length(Regex.scan(~r/\d+ 0 R/, last_fields)) == 2
      [last_annots] = sealed |> last_match(~r/\/Annots \[([^\]]*)\]/)
      assert length(Regex.scan(~r/\d+ 0 R/, last_annots)) == 2
      assert sealed =~ "/SigFlags 3"
    end

    test "each byte range covers its revision except its own /Contents", %{sealed: sealed} do
      [first, second] = byte_ranges(sealed)

      for [0, b, c, _d] = range <- [first, second] do
        assert binary_part(sealed, b, 1) == "<"
        assert binary_part(sealed, c - 1, 1) == ">"
        assert range_end(range) <= byte_size(sealed)
      end

      assert range_end(second) == byte_size(sealed)
      assert range_end(first) < byte_size(sealed)
      # The first revision ends at its own %%EOF.
      assert binary_part(sealed, range_end(first) - 6, 6) == "%%EOF\n"
    end

    test "the CMS carries the three signed attributes and the signer's certificate",
         %{sealed: sealed, ed: {ed_cert, _}, slh: {slh_cert, _}} do
      [ed_cms, slh_cms] = Enum.map(byte_ranges(sealed), &cms(sealed, &1))

      for {cms, cert} <- [{ed_cms, ed_cert}, {slh_cms, slh_cert}] do
        {:ok, parsed} = CMS.parse(cms)
        assert parsed.cert.der == cert
        assert parsed.digest == :sha512
        assert parsed.cert_hash == :crypto.hash(:sha512, cert)

        attr_oids = oids(parsed.signed_attrs)
        assert "1.2.840.113549.1.9.3" in attr_oids
        assert "1.2.840.113549.1.9.4" in attr_oids
        assert "1.2.840.113549.1.9.16.2.47" in attr_oids
        # PAdES baseline: no signing-time attribute; /M carries the time.
        refute "1.2.840.113549.1.9.5" in attr_oids
      end
    end

    test "a host may pick another SLH-DSA set", %{pdf: pdf} do
      variant = :slh_dsa_sha2_128s
      slh = Cert.self_signed({:slh_dsa, variant}, "Seal test 128s")

      assert {:ok, sealed} = Seal.seal(pdf, %{slh_dsa: slh}, slh_dsa_variant: variant)
      assert {:ok, [%{alg: {:slh_dsa, ^variant}, covers_whole_file: true}]} = Seal.verify(sealed)
    end

    test "either key may be absent", %{pdf: pdf, ed: ed} do
      assert {:ok, sealed} = Seal.seal(pdf, %{ed25519: ed})
      assert {:ok, [%{alg: :ed25519, covers_whole_file: true}]} = Seal.verify(sealed)
    end

    test "/M is the signing time given", %{pdf: pdf, ed: ed} do
      at = ~U[2026-12-04 15:30:07Z]
      {:ok, sealed} = Seal.seal(pdf, %{ed25519: ed}, signed_at: at)
      assert sealed =~ "/M (D:20261204153007+00'00')"
      assert {:ok, [%{signed_at: ^at}]} = Seal.verify(sealed)
    end

    test "sealing a sealed file adds to it and keeps the earlier signatures", %{
      sealed: sealed,
      ed: ed
    } do
      assert {:ok, resealed} = Seal.seal(sealed, %{ed25519: ed})
      assert binary_part(resealed, 0, byte_size(sealed)) == sealed

      assert {:ok,
              [
                %{covers_whole_file: false},
                %{covers_whole_file: false},
                %{alg: :ed25519, covers_whole_file: true}
              ]} =
               Seal.verify(resealed)
    end
  end

  describe "identifiers (AC-135.11.2)" do
    test "Ed25519 is id-Ed25519 with SHA-512, SLH-DSA-SHA2-192s is sigAlgs 22 with SHA-512",
         %{sealed: sealed} do
      [ed_cms, slh_cms] = Enum.map(byte_ranges(sealed), &cms(sealed, &1))

      assert signer_oids(ed_cms) == {"2.16.840.1.101.3.4.2.3", "1.3.101.112"}
      assert signer_oids(slh_cms) == {"2.16.840.1.101.3.4.2.3", "2.16.840.1.101.3.4.3.22"}
    end

    test "each certificate names its algorithm, parameters absent", %{
      ed: {ed_cert, _},
      slh: {slh_cert, _}
    } do
      for {cert, oid} <- [{ed_cert, "1.3.101.112"}, {slh_cert, "2.16.840.1.101.3.4.3.22"}] do
        der_oid = DER.oid(oid)
        # signature algorithm, subject public key algorithm and outer
        # signature algorithm: SEQUENCE { OID } with nothing after the OID
        assert length(:binary.matches(cert, DER.seq([der_oid]))) == 3
      end
    end

    test "the twelve SLH-DSA sets map to sigAlgs 20 to 31 and back" do
      variants = Alg.slh_dsa_variants()
      assert length(variants) == 12

      arcs =
        for v <- variants do
          oid = Alg.oid({:slh_dsa, v})
          assert Alg.from_oid(oid) == {:slh_dsa, v}
          oid |> String.split(".") |> List.last() |> String.to_integer()
        end

      assert Enum.sort(arcs) == Enum.to_list(20..31)
    end

    test "DER OIDs round-trip, multi-byte arcs included" do
      for oid <- ["1.3.101.112", "2.16.840.1.101.3.4.3.22", "1.2.840.113549.1.9.16.2.47"] do
        {:ok, {0x06, content, _}, <<>>} = DER.take(DER.oid(oid))
        assert DER.oid_string(content) == oid
      end
    end
  end

  describe "refusals (AC-135.11.3)" do
    test "not a PDF", %{ed: ed} do
      assert Seal.seal("plain text", %{ed25519: ed}) == {:error, :not_a_pdf}
      assert Seal.seal("%PDF-1.7\nno trailer", %{ed25519: ed}) == {:error, :not_a_pdf}
    end

    test "an encrypted PDF", %{pdf: pdf, ed: ed} do
      encrypted = String.replace(pdf, "/Root 16 0 R", "/Root 16 0 R /Encrypt 1 0 R")
      assert Seal.seal(encrypted, %{ed25519: ed}) == {:error, :encrypted}
    end

    test "a cross-reference stream", %{ed: ed} do
      body =
        "%PDF-1.7\n1 0 obj\n<</Type /XRef /Size 2 /Root 2 0 R /W [1 2 1]>>\nstream\nendstream\nendobj\n"

      pdf = body <> "startxref\n9\n%%EOF\n"
      assert Seal.seal(pdf, %{ed25519: ed}) == {:error, :xref_stream}
    end

    test "no keys", %{pdf: pdf} do
      assert Seal.seal(pdf, %{}) == {:error, :no_keys}
    end

    test "a private key that is not the certificate's", %{
      pdf: pdf,
      ed: {ed_cert, _},
      slh: {slh_cert, slh_key}
    } do
      {_other_cert, other_key} = Cert.self_signed(:ed25519, "Other")

      assert Seal.seal(pdf, %{ed25519: {ed_cert, other_key}}) ==
               {:error, {:key_mismatch, :ed25519}}

      # A certificate of the wrong algorithm is a mismatch too.
      assert Seal.seal(pdf, %{ed25519: {slh_cert, slh_key}}) ==
               {:error, {:key_mismatch, :ed25519}}
    end

    test "an SLH-DSA set this OTP does not list is refused, never sealed with Ed25519 alone",
         %{pdf: pdf, ed: ed, slh: slh} do
      assert Seal.seal(pdf, %{ed25519: ed, slh_dsa: slh}, supports: fn -> [:eddsa] end) ==
               {:error, {:unsupported, :slh_dsa_sha2_192s}}

      assert Seal.seal(pdf, %{slh_dsa: slh}, slh_dsa_variant: :rsa) ==
               {:error, {:unsupported, :rsa}}
    end

    test "a CMS larger than its placeholder", %{pdf: pdf, ed: ed} do
      assert Seal.seal(pdf, %{ed25519: ed}, placeholders: %{ed25519: 64}) ==
               {:error, :contents_overflow}
    end

    test "placeholders are 8 KB for Ed25519 and 40 KB for SLH-DSA-SHA2-192s", %{sealed: sealed} do
      [first, second] = byte_ranges(sealed)
      assert contents_hex_len(first) == 2 * 8 * 1024
      assert contents_hex_len(second) == 2 * 40 * 1024
    end
  end

  describe "verify/1 (AC-135.11.4)" do
    test "lists every signature; only the last covers the whole file", %{sealed: sealed} do
      assert {:ok, [ed, slh]} = Seal.verify(sealed)

      assert %{alg: :ed25519, subject: "Seal test Ed25519", covers_whole_file: false} = ed
      assert %{alg: @slh, subject: "Seal test SLH-DSA", covers_whole_file: true} = slh
      assert %DateTime{} = ed.signed_at
    end

    test "one byte flipped inside a range is a digest mismatch", %{sealed: sealed} do
      # A byte of the original page content, inside both ranges.
      at = 200
      <<before::binary-size(^at), byte, rest::binary>> = sealed
      flipped = before <> <<Bitwise.bxor(byte, 1)>> <> rest

      assert Seal.verify(flipped) == {:error, {:digest_mismatch, :ed25519}}
    end

    test "a byte flipped in the SLH-DSA revision only fails the SLH-DSA signature", %{
      sealed: sealed
    } do
      # A letter of the SLH-DSA widget's /T, after that signature's /Contents.
      [_first, [_, _, c, _]] = byte_ranges(sealed)
      {at, _} = :binary.match(sealed, "slh_dsa)", scope: {c, byte_size(sealed) - c})
      <<before::binary-size(^at), byte, rest::binary>> = sealed
      flipped = before <> <<Bitwise.bxor(byte, 1)>> <> rest

      assert Seal.verify(flipped) == {:error, {:digest_mismatch, @slh}}
    end

    test "a signature that does not verify", %{sealed: sealed} do
      [[_, b, _, _] | _] = byte_ranges(sealed)
      {:ok, parsed} = sealed |> cms(hd(byte_ranges(sealed))) |> CMS.parse()

      # Flip a bit of the Ed25519 signature value inside /Contents.
      sig_hex = Base.encode16(parsed.signature)
      {pos, _} = :binary.match(sealed, sig_hex, scope: {b, 2 * 8 * 1024})
      <<before::binary-size(^pos), h, rest::binary>> = sealed
      swapped = before <> <<if(h == ?0, do: ?1, else: ?0)>> <> rest

      assert Seal.verify(swapped) == {:error, {:bad_signature, :ed25519}}
    end

    test "bytes appended after the last signature leave none covering the whole file", %{
      sealed: sealed
    } do
      assert {:ok, entries} = Seal.verify(sealed <> "\n% appended\n")
      assert Enum.all?(entries, &(not &1.covers_whole_file))
    end

    test "an unsealed PDF has no signatures", %{pdf: pdf} do
      assert Seal.verify(pdf) == {:ok, []}
    end

    test "a /Contents that is not a SignedData is malformed", %{sealed: sealed} do
      [[_, b, _, _] | _] = byte_ranges(sealed)
      <<before::binary-size(^b), "<", _::binary-size(2), rest::binary>> = sealed
      broken = before <> "<FF" <> rest
      assert Seal.verify(broken) == {:error, :malformed}
    end
  end

  describe "review round 1" do
    test "each entry carries the signer's certificate, and :trusted pins it",
         %{sealed: sealed, ed: {ed_cert, _}, slh: {slh_cert, _}} do
      assert {:ok, [%{certificate: ^ed_cert}, %{certificate: ^slh_cert}]} = Seal.verify(sealed)
      assert {:ok, [_, _]} = Seal.verify(sealed, trusted: [ed_cert, slh_cert])
      assert Seal.verify(sealed, trusted: [slh_cert]) == {:error, {:untrusted, :ed25519}}
    end

    test "a forged reseal under the same name is caught by :trusted", %{
      pdf: pdf,
      ed: {ed_cert, _}
    } do
      forged = Cert.self_signed(:ed25519, "Seal test Ed25519", org: "Countersign")
      {:ok, sealed} = Seal.seal(pdf, %{ed25519: forged})

      assert {:ok, [%{subject: "Seal test Ed25519"}]} = Seal.verify(sealed)
      assert Seal.verify(sealed, trusted: [ed_cert]) == {:error, {:untrusted, :ed25519}}
    end

    test "a signature by another algorithm already in the file is left out", %{
      pdf: pdf,
      ed: ed,
      slh: slh
    } do
      {:ok, first} = Seal.seal(pdf, %{ed25519: ed})
      # Rename the SignerInfo's algorithm to id-Ed448 (same length): a
      # readable SignedData that is not a seal.
      foreign = replace_last(first, "300506032B6570", "300506032B6571")
      {:ok, sealed} = Seal.seal(foreign, %{ed25519: ed, slh_dsa: slh})

      assert {:ok, [%{alg: :ed25519}, %{alg: @slh, covers_whole_file: true}]} =
               Seal.verify(sealed)
    end

    test "a /ByteRange outside a signature field is not read", %{sealed: sealed} do
      assert {:ok, [%{covers_whole_file: false}, %{covers_whole_file: false}]} =
               Seal.verify(sealed <> "% /ByteRange [0 10 20 30]\n")
    end

    test "a file that is not a readable PDF is malformed" do
      assert Seal.verify("not a pdf") == {:error, :malformed}
    end

    test "a rewritten catalog keeps its generation", %{pdf: pdf, ed: ed} do
      gen1 = catalog_generation_one(pdf)
      {:ok, sealed} = Seal.seal(gen1, %{ed25519: ed})
      update = binary_part(sealed, byte_size(gen1), byte_size(sealed) - byte_size(gen1))

      assert update =~ "\n16 1 obj\n"
      refute update =~ "\n16 0 obj\n"
      assert update =~ ~r/\d{10} 00001 n\r\n/
      assert {:ok, [%{alg: :ed25519}]} = Seal.verify(sealed)
    end

    test "a certificate made on Feb 29 expires on Feb 28" do
      {cert, _key} = Cert.self_signed(:ed25519, "Leap", now: ~U[2028-02-29 12:00:00Z], years: 10)
      assert cert =~ "380228120000Z"
      refute cert =~ "380229"
    end

    test "/M is written in UTC whatever zone signed_at is in", %{pdf: pdf, ed: ed} do
      denver = %DateTime{
        year: 2026,
        month: 12,
        day: 4,
        hour: 8,
        minute: 0,
        second: 0,
        microsecond: {0, 0},
        time_zone: "America/Denver",
        zone_abbr: "MST",
        utc_offset: -7 * 3600,
        std_offset: 0
      }

      {:ok, sealed} = Seal.seal(pdf, %{ed25519: ed}, signed_at: denver)
      assert sealed =~ "/M (D:20261204150000+00'00')"
      assert {:ok, [%{signed_at: ~U[2026-12-04 15:00:00Z]}]} = Seal.verify(sealed)
    end
  end

  describe "Cert PEM" do
    test "certificate and PKCS #8 key PEMs read back as the pair seal/3 takes", %{
      pdf: pdf,
      ed: ed,
      slh: slh
    } do
      for {alg, {cert, key}} <- [{:ed25519, ed}, {@slh, slh}] do
        assert {:ok, {^alg, {^cert, ^key}}} =
                 Cert.from_pem(Cert.cert_pem(cert), Cert.key_pem(alg, key))
      end

      {:ok, {_, ed_pair}} =
        Cert.from_pem(Cert.cert_pem(elem(ed, 0)), Cert.key_pem(:ed25519, elem(ed, 1)))

      assert {:ok, _} = Seal.seal(pdf, %{ed25519: ed_pair})
    end

    test "refuses a mismatched or unreadable pair", %{ed: {ed_cert, ed_key}, slh: {_, slh_key}} do
      assert Cert.from_pem(Cert.cert_pem(ed_cert), Cert.key_pem(@slh, slh_key)) ==
               {:error, :alg_mismatch}

      assert Cert.from_pem("junk", Cert.key_pem(:ed25519, ed_key)) == {:error, :bad_certificate}
      assert Cert.from_pem(Cert.cert_pem(ed_cert), "junk") == {:error, :bad_key}
      assert Cert.from_pem(nil, nil) == {:error, :bad_certificate}
    end
  end

  # -- helpers -------------------------------------------------------------------

  defp replace_last(bin, hex_from, hex_to) do
    {pos, _} = bin |> :binary.matches(hex_from) |> List.last()

    binary_part(bin, 0, pos) <>
      hex_to <>
      binary_part(bin, pos + byte_size(hex_from), byte_size(bin) - pos - byte_size(hex_from))
  end

  # The fixture with its catalog (object 16) at generation 1: the object
  # header, its xref entry and the trailer's /Root, each the same length.
  defp catalog_generation_one(pdf) do
    [head, table] = :binary.split(pdf, "\nxref\n")
    [first_line | entries] = String.split(table, "\n")
    entries = List.update_at(entries, 16, &String.replace(&1, " 00000 n", " 00001 n"))

    head
    |> String.replace("\n16 0 obj", "\n16 1 obj")
    |> Kernel.<>("\nxref\n")
    |> Kernel.<>(Enum.join([first_line | entries], "\n"))
    |> String.replace("/Root 16 0 R", "/Root 16 1 R")
  end

  defp byte_ranges(pdf) do
    ~r/\/ByteRange\s*\[\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*\]/
    |> Regex.scan(pdf, capture: :all_but_first)
    |> Enum.map(fn nums -> Enum.map(nums, &String.to_integer/1) end)
  end

  defp range_end([_a, _b, c, d]), do: c + d

  defp contents_hex_len([_a, b, c, _d]), do: c - b - 2

  defp cms(pdf, [_a, b, _c, _d] = range),
    do: pdf |> binary_part(b + 1, contents_hex_len(range)) |> Base.decode16!()

  defp sig_dicts(pdf), do: Regex.scan(~r/<<\/Type \/Sig.*?\/ByteRange/s, pdf) |> Enum.map(&hd/1)

  defp last_match(pdf, regex),
    do: regex |> Regex.scan(pdf, capture: :all_but_first) |> List.last()

  defp oids(der) do
    {:ok, {0x31, content, _}, _} = DER.take(der)
    {:ok, attrs} = DER.children(content)

    Enum.map(attrs, fn {0x30, attr, _} ->
      {:ok, [{0x06, oid, _} | _]} = DER.children(attr)
      DER.oid_string(oid)
    end)
  end

  # {digestAlgorithm, signatureAlgorithm} of the one SignerInfo, each checked
  # to carry no parameters.
  defp signer_oids(cms) do
    {:ok, {0x30, info, _}, _} = DER.take(cms)
    {:ok, [_, {0xA0, wrapped, _}]} = DER.children(info)
    {:ok, [{0x30, sd, _}]} = DER.children(wrapped)
    {:ok, fields} = DER.children(sd)
    {0x31, signers, _} = List.last(fields)
    {:ok, [{0x30, si, _}]} = DER.children(signers)
    {:ok, [_v, _sid, {0x30, d_alg, _}, _attrs, {0x30, s_alg, _}, _sig]} = DER.children(si)
    {only_oid(d_alg), only_oid(s_alg)}
  end

  defp only_oid(alg_id) do
    {:ok, [{0x06, oid, _}]} = DER.children(alg_id)
    DER.oid_string(oid)
  end
end
