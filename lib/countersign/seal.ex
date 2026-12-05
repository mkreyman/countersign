defmodule Countersign.Seal do
  @moduledoc """
  Seals a PDF so it proves by itself that it was not altered, and checks such
  a seal.

  A seal is one PAdES signature (`/SubFilter /ETSI.CAdES.detached`) per key,
  each in its own incremental update after the original bytes, which stay
  untouched: Ed25519 first, then SLH-DSA (FIPS 205), whose security rests on
  hash functions alone. Each adds an invisible signature field on page 1 and
  a `/Sig` dictionary whose `/Contents` is a detached CMS SignedData carrying
  the signer's certificate and the signed attributes content-type,
  message-digest and signing-certificate-v2.

    * Ed25519: id-Ed25519 (1.3.101.112) with SHA-512, as RFC 8419 requires.
    * SLH-DSA: SLH-DSA-SHA2-192s (2.16.840.1.101.3.4.3.22, NIST category 3)
      by default, or any of the twelve parameter sets through
      `:slh_dsa_variant`; SHA-512 for the 192 and 256 sets and SHA-256 for
      the 128 sets, as RFC 9814 4 requires of signed attributes.

  No RSA, ECDSA or lattice-based code path exists, and the seal depends on
  OTP's `:crypto` and `:public_key` alone. `verify/1` is the verifier of
  record for both signatures: today's PDF readers verify neither (poppler's
  NSS and GnuPG backends verify no Ed25519 CMS, and nothing reads SLH-DSA),
  and OpenSSL 3.5's `cms -verify` checks both.

  Keys are passed in, never read here: `Countersign.Seal.Cert.from_pem/2`
  turns the PEM files `mix countersign.gen.seal_keys` writes into the pairs
  `seal/3` takes.
  """

  alias Countersign.Seal.Alg
  alias Countersign.Seal.Cert
  alias Countersign.Seal.CMS
  alias Countersign.Seal.PDF

  @default_variant :slh_dsa_sha2_192s

  # The /Contents each signature reserves, in bytes of DER (twice that in
  # hex): 8 KB for Ed25519; for SLH-DSA twice the set's signature size (the
  # CMS signature and the self-signed certificate's) plus 8 KB, and never
  # under 40 KB, the size for SHA2-192s, whose signature is 16,224 bytes.
  @ed25519_placeholder 8 * 1024
  @slh_dsa_overhead 8 * 1024
  @slh_dsa_floor 40 * 1024

  @typedoc """
  A seal algorithm: `:ed25519`, or `{:slh_dsa, variant}` with one of the
  twelve SLH-DSA parameter sets (`:slh_dsa_sha2_192s` by default).
  """
  @type alg :: :ed25519 | {:slh_dsa, atom()}

  @typedoc "A certificate's DER and the matching private key, as `:crypto` holds it."
  @type key_pair :: {cert_der :: binary(), private_key :: binary()}

  @type keys :: %{optional(:ed25519) => key_pair(), optional(:slh_dsa) => key_pair()}

  @type error ::
          :not_a_pdf
          | :encrypted
          | :xref_stream
          | :no_keys
          | :contents_overflow
          | {:key_mismatch, alg()}
          | {:unsupported, atom()}

  @doc """
  `pdf` followed by one incremental update per key in `keys`, Ed25519 first:
  `{:ok, sealed}`, whose prefix is `pdf` byte for byte.

  ## Options

    * `:slh_dsa_variant` - the SLH-DSA parameter set (default
      `:slh_dsa_sha2_192s`); its certificate must be of that set
    * `:signed_at` - the `DateTime` written as each signature's `/M`
      (default: now)
    * `:placeholders` - `%{ed25519: bytes, slh_dsa: bytes}` overriding the
      `/Contents` each reserves
    * `:supports` - a zero-arity function answering
      `:crypto.supports(:public_keys)` (for tests)

  Refusals: `:not_a_pdf`, `:encrypted`, `:xref_stream` (classic tables only),
  `:no_keys`, `{:key_mismatch, alg}` when a private key does not match its
  certificate, `{:unsupported, variant}` when this OTP cannot sign with the
  SLH-DSA set (never a quiet fall back to Ed25519 alone), and
  `:contents_overflow` when a signature outgrows its placeholder.
  """
  @spec seal(binary(), keys(), keyword()) :: {:ok, binary()} | {:error, error()}
  def seal(pdf, keys, opts \\ []) when is_binary(pdf) and is_map(keys) do
    variant = Keyword.get(opts, :slh_dsa_variant, @default_variant)

    signed_at = opts |> Keyword.get_lazy(:signed_at, &DateTime.utc_now/0) |> utc_second()

    placeholders = Keyword.get(opts, :placeholders, %{})

    plan =
      [{:ed25519, keys[:ed25519]}, {{:slh_dsa, variant}, keys[:slh_dsa]}]
      |> Enum.reject(fn {_alg, pair} -> is_nil(pair) end)

    with {:ok, _doc} <- PDF.open(pdf),
         :ok <- non_empty(plan),
         :ok <- supported(plan, opts),
         {:ok, signers} <- check_keys(plan) do
      Enum.reduce_while(signers, {:ok, pdf}, fn {alg, cert, private}, {:ok, acc} ->
        acc
        |> add_signature(alg, cert, private, signed_at, placeholder(alg, placeholders))
        |> continue()
      end)
    end
  end

  defp continue({:ok, _sealed} = ok), do: {:cont, ok}
  defp continue({:error, _reason} = error), do: {:halt, error}

  # /M is written in UTC, whatever zone the caller's DateTime is in.
  defp utc_second(dt), do: dt |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second)

  defp non_empty([]), do: {:error, :no_keys}
  defp non_empty(_plan), do: :ok

  defp supported(plan, opts) do
    case Enum.find(plan, &match?({{:slh_dsa, _}, _}, &1)) do
      nil ->
        :ok

      {{:slh_dsa, variant}, _pair} ->
        supports = Keyword.get(opts, :supports, fn -> :crypto.supports(:public_keys) end)

        if Alg.slh_dsa?(variant) and variant in supports.(),
          do: :ok,
          else: {:error, {:unsupported, variant}}
    end
  end

  # Every key is checked before anything is written: the certificate must be
  # of the expected algorithm, and a trial signature by the private key must
  # verify under the certificate's public key.
  defp check_keys(plan) do
    Enum.reduce_while(plan, {:ok, []}, fn {alg, pair}, {:ok, acc} ->
      case check_key(alg, pair) do
        {:ok, signer} -> {:cont, {:ok, acc ++ [signer]}}
        :error -> {:halt, {:error, {:key_mismatch, alg}}}
      end
    end)
  end

  defp check_key(alg, {cert_der, private}) when is_binary(cert_der) and is_binary(private) do
    probe = :crypto.strong_rand_bytes(32)

    with {:ok, %{alg: ^alg} = cert} <- Cert.parse(cert_der),
         true <- Alg.verify(alg, probe, Alg.sign(alg, probe, private), cert.public_key) do
      {:ok, {alg, cert, private}}
    else
      _mismatch -> :error
    end
  rescue
    _bad_key -> :error
  end

  defp check_key(_alg, _pair), do: :error

  defp placeholder(:ed25519, placeholders),
    do: Map.get(placeholders, :ed25519, @ed25519_placeholder)

  defp placeholder({:slh_dsa, variant}, placeholders),
    do:
      Map.get_lazy(placeholders, :slh_dsa, fn ->
        max(@slh_dsa_floor, 2 * Alg.signature_size(variant) + @slh_dsa_overhead)
      end)

  # -- one signature -------------------------------------------------------------

  defp add_signature(pdf, alg, cert, private, signed_at, reserve) do
    with {:ok, doc} <- PDF.open(pdf),
         {:ok, root, catalog} <- catalog(doc),
         {:ok, {page_num, page_gen} = page_id, page} <- page(doc, catalog),
         {:ok, form} <- acro_form(doc, catalog),
         {:ok, size} <- size(doc) do
      sig_num = size
      widget_num = size + 1
      form_num = size + 2
      hex_len = 2 * reserve

      {byte_range_pos, contents_pos, sig_text} = sig_dict(signed_at, hex_len)

      widget =
        {:dict,
         [
           {"Type", {:name, "Annot"}},
           {"Subtype", {:name, "Widget"}},
           {"FT", {:name, "Sig"}},
           {"T", {:raw, "(Seal #{sig_num} #{Alg.family(alg)})"}},
           {"V", {:ref, sig_num, 0}},
           {"F", {:raw, "132"}},
           {"Rect", {:array, Enum.map(1..4, fn _ -> {:raw, "0"} end)}},
           {"P", {:ref, page_num, page_gen}}
         ]}

      form_dict =
        form.dict
        |> PDF.put("Fields", {:array, form.fields ++ [{:ref, widget_num, 0}]})
        |> PDF.put("SigFlags", {:raw, "3"})

      catalog = PDF.put(catalog, "AcroForm", {:ref, form_num, 0})

      with {:ok, annots_objects} <- annots(doc, page_id, page, widget_num) do
        objects =
          [
            {{sig_num, 0}, sig_text},
            {{widget_num, 0}, PDF.write(widget)},
            {{form_num, 0}, PDF.write({:dict, form_dict})}
          ] ++ annots_objects ++ [{root, PDF.write({:dict, catalog})}]

        {bin, offsets} = PDF.append(doc, objects, size + 3)
        sign(bin, offsets[sig_num], byte_range_pos, contents_pos, hex_len, alg, cert, private)
      end
    end
  end

  defp size(doc) do
    with {:raw, raw} <- PDF.get(doc.trailer, "Size"),
         {n, ""} when n > 0 <- raw |> String.trim() |> Integer.parse() do
      {:ok, n}
    else
      _other -> {:error, :not_a_pdf}
    end
  end

  defp catalog(doc) do
    case PDF.catalog(doc) do
      {:ok, num, dict} -> {:ok, num, dict}
      :error -> {:error, :not_a_pdf}
    end
  end

  defp page(doc, catalog) do
    case PDF.first_page(doc, catalog) do
      {:ok, num, dict} -> {:ok, num, dict}
      :error -> {:error, :not_a_pdf}
    end
  end

  # The catalog's existing form, inline or by reference: its keys are kept and
  # its fields carried into the new form object.
  defp acro_form(doc, catalog) do
    with {:ok, value} <- resolve_or_nil(doc, PDF.get(catalog, "AcroForm")),
         {:ok, dict} <- dict_or_empty(value),
         {:ok, fields} <- resolve_or_nil(doc, PDF.get(dict, "Fields")) do
      case fields do
        nil -> {:ok, %{dict: dict, fields: []}}
        {:array, items} -> {:ok, %{dict: dict, fields: items}}
        _other -> {:error, :not_a_pdf}
      end
    else
      _other -> {:error, :not_a_pdf}
    end
  end

  defp resolve_or_nil(_doc, nil), do: {:ok, nil}
  defp resolve_or_nil(doc, value), do: PDF.resolve(doc, value)

  defp dict_or_empty(nil), do: {:ok, []}
  defp dict_or_empty({:dict, dict}), do: {:ok, dict}
  defp dict_or_empty(_other), do: :error

  # The page's /Annots gains the widget: an inline array is rewritten with the
  # page, an array held in its own object is rewritten in place.
  defp annots(doc, page_id, page, widget_num) do
    widget = {:ref, widget_num, 0}

    case PDF.get(page, "Annots") do
      nil ->
        {:ok, [{page_id, PDF.write({:dict, PDF.put(page, "Annots", {:array, [widget]})})}]}

      {:array, items} ->
        {:ok,
         [{page_id, PDF.write({:dict, PDF.put(page, "Annots", {:array, items ++ [widget]})})}]}

      {:ref, num, gen} ->
        case PDF.object(doc, num) do
          {:ok, {:array, items}} -> {:ok, [{{num, gen}, PDF.write({:array, items ++ [widget]})}]}
          _other -> {:error, :not_a_pdf}
        end

      _other ->
        {:error, :not_a_pdf}
    end
  end

  @byte_range_width 10

  # The /Sig dictionary with a /ByteRange and a /Contents of fixed width, and
  # where each sits in its text.
  defp sig_dict(signed_at, hex_len) do
    head =
      "<</Type /Sig\n/Filter /Adobe.PPKLite\n/SubFilter /ETSI.CAdES.detached\n/M (#{pdf_date(signed_at)})\n/ByteRange "

    byte_range =
      "[" <> Enum.map_join(1..4, " ", fn _ -> String.duplicate(" ", @byte_range_width) end) <> "]"

    middle = "\n/Contents "
    contents = "<" <> String.duplicate("0", hex_len) <> ">"
    text = head <> byte_range <> middle <> contents <> ">>"
    {byte_size(head), byte_size(head) + byte_size(byte_range) + byte_size(middle), text}
  end

  defp pdf_date(%DateTime{} = dt), do: Calendar.strftime(dt, "D:%Y%m%d%H%M%S+00'00'")

  # The sig object is at `at` in `bin`, prefixed by its "N 0 obj\n" header.
  defp sign(bin, at, byte_range_pos, contents_pos, hex_len, alg, cert, private) do
    header = :binary.match(binary_part(bin, at, 32), "\n") |> elem(0)
    base = at + header + 1
    lt = base + contents_pos
    after_gt = lt + hex_len + 2
    range = [0, lt, after_gt, byte_size(bin) - after_gt]

    byte_range =
      "[" <>
        Enum.map_join(range, " ", &String.pad_trailing(Integer.to_string(&1), @byte_range_width)) <>
        "]"

    bin = splice(bin, base + byte_range_pos, byte_range)

    signed = binary_part(bin, 0, lt) <> binary_part(bin, after_gt, byte_size(bin) - after_gt)
    cms = CMS.build(cert, private, :crypto.hash(Alg.digest(alg), signed))
    hex = Base.encode16(cms)

    if byte_size(hex) > hex_len,
      do: {:error, :contents_overflow},
      else: {:ok, splice(bin, lt + 1, String.pad_trailing(hex, hex_len, "0"))}
  end

  defp splice(bin, at, text),
    do:
      binary_part(bin, 0, at) <>
        text <> binary_part(bin, at + byte_size(text), byte_size(bin) - at - byte_size(text))

  # -- verifying -----------------------------------------------------------------

  @typedoc """
  One signature `verify/1` checked: `certificate` is the signer's DER, for a
  host to compare with the certificate it sealed with (or pass as
  `:trusted`); the subject alone proves nothing, since anyone can make a
  self-signed certificate with any name.
  """
  @type entry :: %{
          alg: alg(),
          subject: String.t(),
          certificate: binary(),
          signed_at: DateTime.t() | nil,
          covers_whole_file: boolean()
        }

  @type verify_error ::
          :malformed
          | {:digest_mismatch | :bad_signature | :certificate_mismatch | :untrusted, alg()}

  @doc """
  Every Ed25519 and SLH-DSA signature in `pdf`'s signature fields, in the
  order they were added, when each byte range's digest equals its
  message-digest attribute, the certificate is the one its
  signing-certificate-v2 attribute names, and the signature verifies under
  that certificate's key: `{:ok, entries}`. Only the last signature can cover
  the whole file, and only if nothing was appended after it. A signature by
  another algorithm (an RSA or ECDSA signature the PDF already carried) is
  not a seal and is left out.

  ## Options

    * `:trusted` - certificate DERs; a signature by any other certificate is
      `{:error, {:untrusted, alg}}`. Without it the caller must compare each
      entry's `certificate` itself.

  `{:error, {:digest_mismatch, alg}}` when the signed bytes changed,
  `{:error, {:bad_signature, alg}}` or `{:error, {:certificate_mismatch, alg}}`
  for a signature that does not hold, and `{:error, :malformed}` for a file or
  a signature that cannot be read.
  """
  @spec verify(binary(), keyword()) :: {:ok, [entry()]} | {:error, verify_error()}
  def verify(pdf, opts \\ []) when is_binary(pdf) do
    trusted = Keyword.get(opts, :trusted)

    with {:ok, doc} <- open_signed(pdf),
         {:ok, sigs} <- signatures(doc) do
      sigs
      |> Enum.sort_by(fn %{range: [_a, b, _c, _d]} -> b end)
      |> Enum.reduce_while({:ok, []}, fn sig, {:ok, acc} ->
        pdf |> verify_one(sig, trusted) |> gather(acc)
      end)
    end
  end

  defp gather({:ok, entry}, acc), do: {:cont, {:ok, acc ++ [entry]}}
  defp gather(:skip, acc), do: {:cont, {:ok, acc}}
  defp gather({:error, _} = error, _acc), do: {:halt, error}

  defp open_signed(pdf) do
    case PDF.open(pdf) do
      {:ok, doc} -> {:ok, doc}
      {:error, _reason} -> {:error, :malformed}
    end
  end

  # The /Sig dictionaries the newest catalog's form reaches.
  defp signatures(doc) do
    with {:ok, _root, catalog} <- PDF.catalog(doc),
         {:ok, form} <- resolve_or_nil(doc, PDF.get(catalog, "AcroForm")),
         {:ok, fields} <- form_fields(doc, form) do
      collect(doc, fields, nil, 0, [])
    else
      _unreadable -> {:error, :malformed}
    end
  end

  defp form_fields(_doc, nil), do: {:ok, []}

  defp form_fields(doc, {:dict, form}) do
    case resolve_or_nil(doc, PDF.get(form, "Fields")) do
      {:ok, nil} -> {:ok, []}
      {:ok, {:array, items}} -> {:ok, items}
      _other -> :error
    end
  end

  defp form_fields(_doc, _other), do: :error

  defp collect(_doc, _fields, _ft, depth, _acc) when depth > 8, do: {:error, :malformed}

  defp collect(doc, fields, inherited_ft, depth, acc) do
    Enum.reduce_while(fields, {:ok, acc}, fn ref, {:ok, acc} ->
      case field(doc, ref, inherited_ft, depth) do
        {:ok, found} -> {:cont, {:ok, acc ++ found}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp field(doc, ref, inherited_ft, depth) do
    case PDF.resolve(doc, ref) do
      {:ok, {:dict, dict}} -> field_kind(doc, dict, PDF.get(dict, "FT") || inherited_ft, depth)
      _unreadable -> {:error, :malformed}
    end
  end

  defp field_kind(doc, dict, ft, depth) do
    case {PDF.get(dict, "Kids"), ft, PDF.get(dict, "V")} do
      {nil, {:name, "Sig"}, nil} -> {:ok, []}
      {nil, {:name, "Sig"}, value} -> sig_value(doc, value)
      {nil, _other, _value} -> {:ok, []}
      {kids, _ft, _value} -> kids(doc, kids, ft, depth)
    end
  end

  defp kids(doc, kids, ft, depth) do
    case PDF.resolve(doc, kids) do
      {:ok, {:array, items}} -> collect(doc, items, ft, depth + 1, [])
      _other -> {:error, :malformed}
    end
  end

  defp sig_value(doc, value) do
    with {:ok, {:dict, sig}} <- PDF.resolve(doc, value),
         {:array, items} <- PDF.get(sig, "ByteRange"),
         {:ok, range} <- integers(items) do
      {:ok, [%{range: range, m: PDF.get(sig, "M")}]}
    else
      _unreadable -> {:error, :malformed}
    end
  end

  defp integers(items) do
    ints =
      Enum.map(items, fn
        {:raw, raw} ->
          case Integer.parse(raw) do
            {n, ""} when n >= 0 -> n
            _other -> nil
          end

        _other ->
          nil
      end)

    if length(ints) == 4 and Enum.all?(ints, &is_integer/1), do: {:ok, ints}, else: :error
  end

  defp verify_one(pdf, %{range: [0, b, c, d], m: m}, trusted)
       when b > 0 and c > b and c + d <= byte_size(pdf) do
    with <<"<", hex::binary>> <- binary_part(pdf, b, c - b),
         {:ok, der} <- Base.decode16(String.trim_trailing(hex, ">"), case: :mixed) do
      case CMS.parse(der) do
        {:ok, cms} -> check(pdf, cms, [b, c, d], m, trusted)
        :unsupported -> :skip
        :error -> {:error, :malformed}
      end
    else
      _unreadable -> {:error, :malformed}
    end
  end

  defp verify_one(_pdf, _sig, _trusted), do: {:error, :malformed}

  defp check(pdf, %{alg: alg} = cms, [b, c, d], m, trusted) do
    signed = binary_part(pdf, 0, b) <> binary_part(pdf, c, d)

    cond do
      :crypto.hash(cms.digest, signed) != cms.message_digest ->
        {:error, {:digest_mismatch, alg}}

      cms.cert_hash != :crypto.hash(cms.digest, cms.cert.der) ->
        {:error, {:certificate_mismatch, alg}}

      not safe_verify(cms) ->
        {:error, {:bad_signature, alg}}

      is_list(trusted) and cms.cert.der not in trusted ->
        {:error, {:untrusted, alg}}

      true ->
        {:ok,
         %{
           alg: alg,
           subject: cms.cert.subject,
           certificate: cms.cert.der,
           signed_at: pdf_time(m),
           covers_whole_file: c + d == byte_size(pdf)
         }}
    end
  end

  defp safe_verify(cms) do
    Alg.verify(cms.alg, cms.signed_attrs, cms.signature, cms.cert.public_key)
  rescue
    _bad -> false
  end

  # A PDF date string (ISO 32000-1 7.9.4), with its offset applied.
  defp pdf_time({:raw, raw}) do
    with [_, y, mo, d, h, mi, s | zone] <-
           Regex.run(
             ~r/\A\(D:(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(Z|[+-]\d{2}'?\d{2}'?)?/,
             raw
           ),
         {:ok, naive} <- NaiveDateTime.new(int(y), int(mo), int(d), int(h), int(mi), int(s)),
         {:ok, offset} <- offset_seconds(List.first(zone, "")) do
      naive |> NaiveDateTime.add(-offset) |> DateTime.from_naive!("Etc/UTC")
    else
      _none -> nil
    end
  end

  defp pdf_time(_other), do: nil

  defp offset_seconds(zone) when zone in ["", "Z"], do: {:ok, 0}

  defp offset_seconds(<<sign, hh::binary-size(2), rest::binary>>) do
    mm = rest |> String.replace("'", "") |> then(&if(&1 == "", do: "0", else: &1))
    seconds = int(hh) * 3600 + int(mm) * 60
    {:ok, if(sign == ?-, do: -seconds, else: seconds)}
  end

  defp int(s), do: String.to_integer(s)
end
