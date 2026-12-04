defmodule Countersign.Seal.Alg do
  @moduledoc false
  # The seal's two signature families and their identifiers.
  #
  #   * Ed25519: id-Ed25519 1.3.101.112 (RFC 8410), digest id-sha512 in CMS
  #     (RFC 8419 3.1: "the digestAlgorithm MUST be id-sha512").
  #   * SLH-DSA (FIPS 205): id-slh-dsa-* under NIST CSOR sigAlgs
  #     2.16.840.1.101.3.4.3, arcs 20 to 31 (RFC 9814 3). With signed
  #     attributes the digest must be at least twice the tree hash's security:
  #     SHA-256 for the 128 sets, SHA-512 for 192 and 256 (RFC 9814 4).
  #
  # Every algorithm identifier is written with its parameters absent, as both
  # RFCs require. No RSA, ECDSA or lattice-based algorithm exists here.

  @type t :: :ed25519 | {:slh_dsa, atom()}

  @ed25519_oid "1.3.101.112"
  @sha256 "2.16.840.1.101.3.4.2.1"
  @sha512 "2.16.840.1.101.3.4.2.3"

  @slh_dsa %{
    slh_dsa_sha2_128s: {20, :sha256},
    slh_dsa_sha2_128f: {21, :sha256},
    slh_dsa_sha2_192s: {22, :sha512},
    slh_dsa_sha2_192f: {23, :sha512},
    slh_dsa_sha2_256s: {24, :sha512},
    slh_dsa_sha2_256f: {25, :sha512},
    slh_dsa_shake_128s: {26, :sha256},
    slh_dsa_shake_128f: {27, :sha256},
    slh_dsa_shake_192s: {28, :sha512},
    slh_dsa_shake_192f: {29, :sha512},
    slh_dsa_shake_256s: {30, :sha512},
    slh_dsa_shake_256f: {31, :sha512}
  }

  # Signature bytes per parameter set (FIPS 205 table 2); SHAKE and SHA2 match.
  @signature_sizes %{
    "128s" => 7_856,
    "128f" => 17_088,
    "192s" => 16_224,
    "192f" => 35_664,
    "256s" => 29_792,
    "256f" => 49_856
  }

  @doc "An SLH-DSA set's signature size in bytes."
  @spec signature_size(atom()) :: pos_integer()
  def signature_size(variant) do
    unless slh_dsa?(variant), do: raise(ArgumentError, "not an SLH-DSA set: #{inspect(variant)}")
    Map.fetch!(@signature_sizes, variant |> Atom.to_string() |> String.slice(-4, 4))
  end

  @doc "The twelve SLH-DSA parameter sets, by their OTP name."
  @spec slh_dsa_variants() :: [atom()]
  def slh_dsa_variants, do: @slh_dsa |> Map.keys() |> Enum.sort()

  @spec slh_dsa?(atom()) :: boolean()
  def slh_dsa?(variant), do: Map.has_key?(@slh_dsa, variant)

  @doc "The signature algorithm's OID."
  @spec oid(t()) :: String.t()
  def oid(:ed25519), do: @ed25519_oid

  def oid({:slh_dsa, variant}) do
    {arc, _digest} = Map.fetch!(@slh_dsa, variant)
    "2.16.840.1.101.3.4.3.#{arc}"
  end

  @doc "The algorithm an OID names, or nil."
  @spec from_oid(String.t()) :: t() | nil
  def from_oid(@ed25519_oid), do: :ed25519

  def from_oid("2.16.840.1.101.3.4.3." <> arc) do
    Enum.find_value(@slh_dsa, fn {variant, {n, _}} ->
      if Integer.to_string(n) == arc, do: {:slh_dsa, variant}
    end)
  end

  def from_oid(_oid), do: nil

  @doc "The CMS digest the algorithm signs with, as a `:crypto` hash name."
  @spec digest(t()) :: :sha256 | :sha512
  def digest(:ed25519), do: :sha512
  def digest({:slh_dsa, variant}), do: @slh_dsa |> Map.fetch!(variant) |> elem(1)

  @spec digest_oid(:sha256 | :sha512) :: String.t()
  def digest_oid(:sha256), do: @sha256
  def digest_oid(:sha512), do: @sha512

  @spec digest_from_oid(String.t()) :: :sha256 | :sha512 | nil
  def digest_from_oid(@sha256), do: :sha256
  def digest_from_oid(@sha512), do: :sha512
  def digest_from_oid(_oid), do: nil

  @doc "A fresh key pair: `{public, private}` in `:crypto`'s raw form."
  @spec generate(t()) :: {binary(), binary()}
  def generate(:ed25519), do: :crypto.generate_key(:eddsa, :ed25519)
  def generate({:slh_dsa, variant}), do: :crypto.generate_key(variant, [])

  @spec sign(t(), binary(), binary()) :: binary()
  def sign(:ed25519, message, private),
    do: :crypto.sign(:eddsa, :none, message, [private, :ed25519])

  def sign({:slh_dsa, variant}, message, private),
    do: :crypto.sign(variant, :none, message, private)

  @spec verify(t(), binary(), binary(), binary()) :: boolean()
  def verify(:ed25519, message, signature, public),
    do: :crypto.verify(:eddsa, :none, message, signature, [public, :ed25519])

  def verify({:slh_dsa, variant}, message, signature, public),
    do: :crypto.verify(variant, :none, message, signature, public)

  @doc "The atom the seal's keys map and `verify/1`'s entries name the family by."
  @spec family(t()) :: :ed25519 | :slh_dsa
  def family(:ed25519), do: :ed25519
  def family({:slh_dsa, _variant}), do: :slh_dsa
end
