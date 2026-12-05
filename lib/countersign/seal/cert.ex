defmodule Countersign.Seal.Cert do
  @moduledoc """
  The seal's certificates and keys: a self-signed X.509 certificate for an
  Ed25519 or SLH-DSA key, what the seal reads from one, and their PEM form.

  A private key's PEM is PKCS #8 (`PRIVATE KEY`): for Ed25519 the private key
  is wrapped as RFC 8410 7 says (an OCTET STRING holding the 32-byte key),
  for SLH-DSA it is the raw key in the OCTET STRING (RFC 9909 6). The
  certificate's subject public key and signature carry the same algorithm's
  OID, with parameters absent.
  """
  alias Countersign.Seal.Alg
  alias Countersign.Seal.DER

  @cn "2.5.4.3"
  @org "2.5.4.10"

  @typedoc "What `parse/1` reads from a certificate."
  @type info :: %{
          alg: Countersign.Seal.alg(),
          public_key: binary(),
          subject: String.t(),
          issuer_der: binary(),
          serial_der: binary(),
          der: binary()
        }

  @doc """
  A self-signed certificate for a fresh key of `alg`, valid for `years` from
  now: `{cert_der, private_key}`. `subject` is the common name; `:org` adds
  an organization.
  """
  @spec self_signed(Countersign.Seal.alg(), String.t(), keyword()) :: {binary(), binary()}
  def self_signed(alg, subject, opts \\ []) do
    {public, private} = Alg.generate(alg)
    now = opts[:now] || DateTime.utc_now() |> DateTime.truncate(:second)
    years = opts[:years] || 10
    name = name(subject, opts[:org])
    alg_id = DER.seq([DER.oid(Alg.oid(alg))])

    tbs =
      DER.seq([
        DER.ctx(0, DER.int(2)),
        DER.int(serial()),
        alg_id,
        name,
        DER.seq([DER.time(now), DER.time(DateTime.shift(now, year: years))]),
        name,
        DER.seq([alg_id, DER.bits(public)]),
        DER.ctx(3, DER.seq([key_usage(), basic_constraints()]))
      ])

    {DER.seq([tbs, alg_id, DER.bits(Alg.sign(alg, tbs, private))]), private}
  end

  # A positive 16-byte serial (RFC 5280 4.1.2.2: at most 20 octets).
  defp serial do
    <<first, rest::binary>> = :crypto.strong_rand_bytes(16)
    <<Bitwise.bor(Bitwise.band(first, 0x7F), 0x01)>> <> rest
  end

  defp name(cn, nil), do: DER.seq([rdn(@cn, cn)])
  defp name(cn, org), do: DER.seq([rdn(@org, org), rdn(@cn, cn)])

  defp rdn(oid, value), do: DER.set([DER.seq([DER.oid(oid), DER.utf8(value)])])

  # keyUsage, critical: digitalSignature and nonRepudiation (contentCommitment).
  defp key_usage,
    do: DER.seq([DER.oid("2.5.29.15"), DER.bool(true), DER.octet(DER.tlv(0x03, <<6, 0xC0>>))])

  defp basic_constraints,
    do: DER.seq([DER.oid("2.5.29.19"), DER.bool(true), DER.octet(DER.seq([]))])

  @doc "What the seal needs from a certificate, or `:error` for one it cannot read."
  @spec parse(binary()) :: {:ok, info()} | :error
  def parse(der) when is_binary(der) do
    with {:ok, {0x30, cert, _}, <<>>} <- DER.take(der),
         {:ok, [{0x30, tbs, _} | _]} <- DER.children(cert),
         {:ok, fields} <- DER.children(tbs),
         [{0x02, _, serial}, _sig_alg, {0x30, _, issuer}, _validity, {0x30, subject, _}, spki | _] <-
           drop_version(fields),
         {:ok, alg, public} <- spki(spki) do
      {:ok,
       %{
         alg: alg,
         public_key: public,
         subject: common_name(subject),
         issuer_der: issuer,
         serial_der: serial,
         der: der
       }}
    else
      _unreadable -> :error
    end
  end

  def parse(_der), do: :error

  defp drop_version([{0xA0, _, _} | rest]), do: rest
  defp drop_version(fields), do: fields

  defp spki({0x30, content, _}) do
    with {:ok, [{0x30, alg_id, _}, {0x03, <<0, public::binary>>, _}]} <- DER.children(content),
         {:ok, [{0x06, oid, _} | _]} <- DER.children(alg_id),
         alg when not is_nil(alg) <- Alg.from_oid(DER.oid_string(oid)) do
      {:ok, alg, public}
    else
      _other -> :error
    end
  end

  defp spki(_other), do: :error

  defp common_name(name) do
    with {:ok, rdns} <- DER.children(name),
         value when is_binary(value) <-
           Enum.find_value(rdns, fn {0x31, set, _} -> attribute(set, @cn) end) do
      value
    else
      _none -> ""
    end
  end

  defp attribute(set, wanted) do
    with {:ok, [{0x30, pair, _}]} <- DER.children(set),
         {:ok, [{0x06, oid, _}, {_string, value, _}]} <- DER.children(pair) do
      if DER.oid_string(oid) == wanted, do: value
    else
      _other -> nil
    end
  end

  # -- PEM -----------------------------------------------------------------------

  @doc "A certificate's PEM."
  @spec cert_pem(binary()) :: String.t()
  def cert_pem(der), do: :public_key.pem_encode([{:Certificate, der, :not_encrypted}])

  @doc "A private key's PKCS #8 PEM."
  @spec key_pem(Countersign.Seal.alg(), binary()) :: String.t()
  def key_pem(alg, private) do
    inner = if alg == :ed25519, do: DER.octet(private), else: private
    der = DER.seq([DER.int(0), DER.seq([DER.oid(Alg.oid(alg))]), DER.octet(inner)])
    :public_key.pem_encode([{:PrivateKeyInfo, der, :not_encrypted}])
  end

  @doc """
  The `{cert_der, private_key}` pair a certificate PEM and a PKCS #8 key PEM
  hold, as `Countersign.Seal.seal/3` takes it, checked to be of the same
  algorithm: `{:error, :bad_certificate | :bad_key | :alg_mismatch}`
  otherwise. Whether the key matches the certificate is `seal/3`'s check.
  """
  @spec from_pem(String.t(), String.t()) ::
          {:ok, {Countersign.Seal.alg(), {binary(), binary()}}}
          | {:error, :bad_certificate | :bad_key | :alg_mismatch}
  def from_pem(cert_pem, key_pem) do
    with {:ok, cert_der} <- pem_der(cert_pem, :Certificate, :bad_certificate),
         {:ok, %{alg: alg}} <- cert_info(cert_der),
         {:ok, key_der} <- pem_der(key_pem, :PrivateKeyInfo, :bad_key),
         {:ok, key_alg, private} <- private_key(key_der) do
      if key_alg == alg, do: {:ok, {alg, {cert_der, private}}}, else: {:error, :alg_mismatch}
    end
  end

  defp cert_info(der) do
    case parse(der) do
      {:ok, info} -> {:ok, info}
      :error -> {:error, :bad_certificate}
    end
  end

  defp pem_der(pem, type, error) when is_binary(pem) do
    case safe_pem_decode(pem) do
      [{^type, der, :not_encrypted}] -> {:ok, der}
      _other -> {:error, error}
    end
  end

  defp pem_der(_pem, _type, error), do: {:error, error}

  defp safe_pem_decode(pem) do
    :public_key.pem_decode(pem)
  rescue
    _bad -> []
  end

  defp private_key(der) do
    with {:ok, {0x30, content, _}, <<>>} <- DER.take(der),
         {:ok, [{0x02, _version, _}, {0x30, alg_id, _}, {0x04, field, _} | _]} <-
           DER.children(content),
         {:ok, [{0x06, oid, _} | _]} <- DER.children(alg_id),
         alg when not is_nil(alg) <- Alg.from_oid(DER.oid_string(oid)),
         {:ok, private} <- unwrap(alg, field) do
      {:ok, alg, private}
    else
      _other -> {:error, :bad_key}
    end
  end

  defp unwrap(:ed25519, field) do
    case DER.take(field) do
      {:ok, {0x04, private, _}, <<>>} -> {:ok, private}
      _other -> :error
    end
  end

  defp unwrap(_slh_dsa, field), do: {:ok, field}
end
