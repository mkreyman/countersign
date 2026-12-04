defmodule Countersign.Seal.CMS do
  @moduledoc false
  # A detached CMS SignedData (RFC 5652) for one signer, as PAdES's
  # ETSI.CAdES.detached sub-filter carries it: no encapsulated content, the
  # signer's certificate included, and signed attributes content-type (id-data),
  # message-digest and signing-certificate-v2 (RFC 5035; PAdES baseline B-B
  # requires it and forbids signing-time, which /M carries instead). The
  # signature is over the DER of the signed attributes as a SET OF.

  alias Countersign.Seal.Alg
  alias Countersign.Seal.Cert
  alias Countersign.Seal.DER

  @signed_data "1.2.840.113549.1.7.2"
  @data "1.2.840.113549.1.7.1"
  @content_type "1.2.840.113549.1.9.3"
  @message_digest "1.2.840.113549.1.9.4"
  @signing_certificate_v2 "1.2.840.113549.1.9.16.2.47"

  @doc "The DER ContentInfo for `digest` of the signed bytes."
  @spec build(Cert.info(), binary(), binary()) :: binary()
  def build(%{alg: alg} = cert, private, digest) do
    hash = Alg.digest(alg)
    digest_alg = DER.seq([DER.oid(Alg.digest_oid(hash))])

    attrs = [
      attribute(@content_type, DER.oid(@data)),
      attribute(@message_digest, DER.octet(digest)),
      attribute(@signing_certificate_v2, signing_certificate(hash, cert.der))
    ]

    signed_attrs = DER.set(attrs)
    <<0x31, attrs_body::binary>> = signed_attrs

    signer_info =
      DER.seq([
        DER.int(1),
        DER.seq([cert.issuer_der, cert.serial_der]),
        digest_alg,
        <<0xA0>> <> attrs_body,
        DER.seq([DER.oid(Alg.oid(alg))]),
        DER.octet(Alg.sign(alg, signed_attrs, private))
      ])

    signed_data =
      DER.seq([
        DER.int(1),
        DER.set([digest_alg]),
        DER.seq([DER.oid(@data)]),
        DER.ctx(0, cert.der),
        DER.set([signer_info])
      ])

    DER.seq([DER.oid(@signed_data), DER.ctx(0, signed_data)])
  end

  defp attribute(oid, value), do: DER.seq([DER.oid(oid), DER.set([value])])

  # SigningCertificateV2 { certs SEQUENCE OF ESSCertIDv2 }, the certificate's
  # hash under the signer's digest; the algorithm is written out unless it is
  # the default SHA-256 (RFC 5035 4).
  defp signing_certificate(hash, cert_der) do
    alg = if hash == :sha256, do: [], else: [DER.seq([DER.oid(Alg.digest_oid(hash))])]
    DER.seq([DER.seq([DER.seq(alg ++ [DER.octet(:crypto.hash(hash, cert_der))])])])
  end

  @typedoc "What `parse/1` reads from one SignedData."
  @type parsed :: %{
          alg: Alg.t(),
          digest: :sha256 | :sha512,
          message_digest: binary(),
          cert_hash: binary() | nil,
          signed_attrs: binary(),
          signature: binary(),
          cert: Cert.info()
        }

  @doc """
  The one signer of a SignedData, from `der` (trailing zero padding, as a
  /Contents placeholder leaves, is ignored); `:unsupported` for a readable
  SignedData whose signer uses another algorithm or digest (an RSA or ECDSA
  signature, not a seal); `:error` for anything else.
  """
  @spec parse(binary()) :: {:ok, parsed()} | :unsupported | :error
  def parse(der) do
    with {:ok, {0x30, info, _}, _padding} <- DER.take(der),
         {:ok, [{0x06, oid, _}, {0xA0, wrapped, _}]} <- DER.children(info),
         @signed_data <- DER.oid_string(oid),
         {:ok, [{0x30, sd, _}]} <- DER.children(wrapped),
         {:ok, fields} <- DER.children(sd),
         {0x31, signers, _} <- List.last(fields),
         {:ok, [{0x30, si, _}]} <- DER.children(signers),
         {:ok, [_v, _sid, {0x30, d_alg, _}, {0xA0, attrs, _}, {0x30, s_alg, _}, {0x04, sig, _}]} <-
           DER.children(si) do
      ours(
        fields,
        oid_in(d_alg, &Alg.digest_from_oid/1),
        oid_in(s_alg, &Alg.from_oid/1),
        attrs,
        sig
      )
    else
      _other -> :error
    end
  end

  defp ours(_fields, digest, alg, _attrs, _sig) when is_nil(digest) or is_nil(alg),
    do: :unsupported

  defp ours(fields, digest, alg, attrs, sig) do
    with {:ok, cert_der} <- certificate(fields),
         {:ok, cert} <- Cert.parse(cert_der),
         {:ok, attr_list} <- DER.children(attrs),
         {:ok, message_digest} <- attr(attr_list, @message_digest) do
      {:ok,
       %{
         alg: alg,
         digest: digest,
         message_digest: message_digest,
         cert_hash: cert_hash(attr_list),
         signed_attrs: DER.tlv(0x31, attrs),
         signature: sig,
         cert: cert
       }}
    else
      _other -> :error
    end
  end

  defp certificate(fields) do
    case Enum.find(fields, &match?({0xA0, _, _}, &1)) do
      {0xA0, certs, _} ->
        case DER.take(certs) do
          {:ok, {0x30, _, raw}, _more} -> {:ok, raw}
          _other -> :error
        end

      nil ->
        :error
    end
  end

  defp oid_in(alg_id, lookup) do
    case DER.children(alg_id) do
      {:ok, [{0x06, oid, _} | _]} -> lookup.(DER.oid_string(oid))
      _other -> nil
    end
  end

  defp attr(attrs, wanted) do
    Enum.find_value(attrs, :error, fn {0x30, a, _} ->
      with {:ok, [{0x06, oid, _}, {0x31, values, _}]} <- DER.children(a),
           true <- DER.oid_string(oid) == wanted,
           {:ok, {0x04, value, _}, <<>>} <- DER.take(values) do
        {:ok, value}
      else
        _other -> nil
      end
    end)
  end

  defp cert_hash(attrs) do
    Enum.find_value(attrs, fn {0x30, a, _} ->
      with {:ok, [{0x06, oid, _}, {0x31, values, _}]} <- DER.children(a),
           @signing_certificate_v2 <- DER.oid_string(oid),
           {:ok, {0x30, scv2, _}, <<>>} <- DER.take(values),
           {:ok, [{0x30, certs, _} | _]} <- DER.children(scv2),
           {:ok, [{0x30, id, _} | _]} <- DER.children(certs),
           {:ok, parts} <- DER.children(id),
           {0x04, hash, _} <- Enum.find(parts, &match?({0x04, _, _}, &1)) do
        hash
      else
        _other -> nil
      end
    end)
  end
end
