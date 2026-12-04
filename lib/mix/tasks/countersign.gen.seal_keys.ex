defmodule Mix.Tasks.Countersign.Gen.SealKeys do
  @shortdoc "Generates the Ed25519 and SLH-DSA keys and certificates Countersign.Seal signs with"

  @moduledoc """
  Writes two self-signed certificates and their PKCS #8 private keys, one
  Ed25519 and one SLH-DSA, as PEM files `Countersign.Seal.Cert.from_pem/2`
  reads back:

      $ mix countersign.gen.seal_keys --out ~/seal_keys --subject "Acme Care seal" --org "Acme Care"

  writes `ed25519_cert.pem`, `ed25519_key.pem`, `slh_dsa_cert.pem` and
  `slh_dsa_key.pem` into the output directory, the keys with mode 0600.
  Keep the keys out of version control: put their contents in the host's
  secret store and delete the files.

  ## Options

    * `--out` - the directory to write into (required): pick one outside the
      project, since a key under `priv/` is committed and ships in a release
    * `--subject` - the certificates' common name (default `Countersign seal`)
    * `--org` - an organization for the certificates' subject
    * `--variant` - the SLH-DSA parameter set, as its OTP name (default
      `slh_dsa_sha2_192s`)
    * `--years` - how long the certificates are valid (default 10)

  Refuses to overwrite a file that exists, and stops when this OTP cannot
  sign with the SLH-DSA set (`:crypto.supports(:public_keys)`).
  """

  use Mix.Task

  alias Countersign.Seal.Alg
  alias Countersign.Seal.Cert

  @switches [out: :string, subject: :string, org: :string, variant: :string, years: :integer]
  @files ~w(ed25519_cert.pem ed25519_key.pem slh_dsa_cert.pem slh_dsa_key.pem)

  @impl Mix.Task
  def run(args) do
    {opts, _argv} = OptionParser.parse!(args, strict: @switches)

    out =
      opts[:out] ||
        Mix.raise(
          "--out is required: a directory outside the project, so the keys are neither committed nor shipped in a release"
        )

    subject = Keyword.get(opts, :subject, "Countersign seal")
    variant = variant!(Keyword.get(opts, :variant, "slh_dsa_sha2_192s"))
    years = Keyword.get(opts, :years, 10)

    unless years > 0, do: Mix.raise("--years must be positive, got #{years}")

    refuse_existing!(out)
    File.mkdir_p!(out)

    cert_opts = [org: opts[:org], years: years]

    for alg <- [:ed25519, {:slh_dsa, variant}] do
      {cert, key} = Cert.self_signed(alg, "#{subject} (#{label(alg)})", cert_opts)
      name = Atom.to_string(Alg.family(alg))
      write!(Path.join(out, "#{name}_cert.pem"), Cert.cert_pem(cert), 0o644)
      write!(Path.join(out, "#{name}_key.pem"), Cert.key_pem(alg, key), 0o600)
    end

    Mix.shell().info("Wrote #{Enum.join(@files, ", ")} to #{out}")
  end

  defp variant!(name) do
    variant = Enum.find(Alg.slh_dsa_variants(), &(Atom.to_string(&1) == name))

    cond do
      is_nil(variant) ->
        Mix.raise(
          "--variant must be one of #{Enum.map_join(Alg.slh_dsa_variants(), ", ", &Atom.to_string/1)}, got #{inspect(name)}"
        )

      variant not in :crypto.supports(:public_keys) ->
        Mix.raise(
          "this OTP cannot sign with #{name}: crypto:supports(public_keys) does not list it " <>
            "(it needs OpenSSL 3.5 or later; crypto:info_lib() is #{inspect(:crypto.info_lib())})"
        )

      true ->
        variant
    end
  end

  defp label(:ed25519), do: "Ed25519"

  defp label({:slh_dsa, variant}),
    do: variant |> Atom.to_string() |> String.upcase() |> String.replace("_", "-")

  defp refuse_existing!(out) do
    case Enum.filter(@files, &File.exists?(Path.join(out, &1))) do
      [] -> :ok
      found -> Mix.raise("#{out} already holds #{Enum.join(found, ", ")}; move them away first")
    end
  end

  # Created empty and exclusively, narrowed, then filled: a key is never
  # readable by others, and a file that appeared since the check is not
  # overwritten.
  defp write!(path, contents, mode) do
    File.write!(path, "", [:exclusive])
    File.chmod!(path, mode)
    File.write!(path, contents)
  end
end
