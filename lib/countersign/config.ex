defmodule Countersign.Config do
  @moduledoc """
  Everything Countersign needs from its host, passed to every call.

  A host builds it in one function at its boundary and passes it on;
  Countersign itself reads no application or OS environment and keeps no
  global state of its own.

      def config do
        Countersign.Config.new!(
          repo: MyApp.Repo,
          host: MyApp.Signing.Host,
          signable: MyApp.Signing.Signable,
          delivery: MyApp.Signing.Delivery,
          base_url: MyAppWeb.Endpoint.url(),
          secret_key_base: MyAppWeb.Endpoint.config(:secret_key_base)
        )
      end

  `:disclosure`, when given, is `%{version: pos_integer, text: String.t}`
  (an optional `:sha256` must match the text); it is the electronic-records
  disclosure a signer accepts before signing.
  """

  @enforce_keys [:repo, :host, :signable, :delivery, :base_url, :secret_key_base]
  defstruct @enforce_keys ++ [:disclosure]

  @type disclosure :: %{version: pos_integer(), text: String.t(), sha256: String.t()}

  @type t :: %__MODULE__{
          repo: module(),
          host: module(),
          signable: module(),
          delivery: module(),
          base_url: String.t(),
          secret_key_base: String.t(),
          disclosure: disclosure() | nil
        }

  @behaviours [
    host: Countersign.Host,
    signable: Countersign.Signable,
    delivery: Countersign.Delivery
  ]

  @min_secret_bytes 64

  @doc """
  Builds and validates a config from a keyword list or map.

  Raises `ArgumentError` naming any missing key, any unknown key, a module
  that cannot be loaded or does not export every callback of its behaviour,
  a repo that is not an `Ecto.Repo`, a `base_url` that is not an absolute
  http(s) URL, a `secret_key_base` shorter than #{@min_secret_bytes} bytes,
  or a malformed `:disclosure`.
  """
  @spec new!(keyword() | map()) :: t()
  def new!(opts) when is_list(opts) or is_map(opts) do
    opts = Map.new(opts)
    allowed = @enforce_keys ++ [:disclosure]

    case Enum.reject(@enforce_keys, &(Map.get(opts, &1) != nil)) do
      [] -> :ok
      missing -> raise ArgumentError, "Countersign.Config: missing #{inspect(missing)}"
    end

    case Map.keys(opts) -- allowed do
      [] -> :ok
      unknown -> raise ArgumentError, "Countersign.Config: unknown keys #{inspect(unknown)}"
    end

    Enum.each(@behaviours, fn {key, behaviour} ->
      check_behaviour!(key, Map.fetch!(opts, key), behaviour)
    end)

    check_repo!(opts.repo)
    check_base_url!(opts.base_url)
    check_secret!(opts.secret_key_base)

    %__MODULE__{
      repo: opts.repo,
      host: opts.host,
      signable: opts.signable,
      delivery: opts.delivery,
      base_url: String.trim_trailing(opts.base_url, "/"),
      secret_key_base: opts.secret_key_base,
      disclosure: disclosure!(Map.get(opts, :disclosure))
    }
  end

  @doc "The callbacks of `behaviour` that `module` does not export, as `name/arity` strings."
  @spec missing_callbacks(module(), module()) :: [String.t()]
  def missing_callbacks(module, behaviour) do
    for {name, arity} <- behaviour.behaviour_info(:callbacks),
        not function_exported?(module, name, arity),
        do: "#{name}/#{arity}"
  end

  defp check_behaviour!(key, module, behaviour) when is_atom(module) do
    case Code.ensure_loaded(module) do
      {:module, ^module} ->
        case missing_callbacks(module, behaviour) do
          [] ->
            :ok

          missing ->
            raise ArgumentError,
                  "Countersign.Config: #{inspect(key)} module #{inspect(module)} does not " <>
                    "implement #{inspect(behaviour)}: missing #{Enum.join(missing, ", ")}"
        end

      {:error, reason} ->
        raise ArgumentError,
              "Countersign.Config: #{inspect(key)} module #{inspect(module)} " <>
                "cannot be loaded (#{inspect(reason)})"
    end
  end

  defp check_behaviour!(key, other, _behaviour) do
    raise ArgumentError,
          "Countersign.Config: #{inspect(key)} must be a module, got #{inspect(other)}"
  end

  defp check_repo!(repo) when is_atom(repo) do
    if Code.ensure_loaded?(repo) and function_exported?(repo, :__adapter__, 0) do
      :ok
    else
      raise ArgumentError, "Countersign.Config: :repo #{inspect(repo)} is not an Ecto.Repo"
    end
  end

  defp check_repo!(other),
    do: raise(ArgumentError, "Countersign.Config: :repo must be a module, got #{inspect(other)}")

  defp check_base_url!(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        :ok

      _ ->
        raise ArgumentError,
              "Countersign.Config: :base_url must be an absolute http(s) URL, got #{inspect(url)}"
    end
  end

  defp check_base_url!(other),
    do:
      raise(
        ArgumentError,
        "Countersign.Config: :base_url must be a string, got #{inspect(other)}"
      )

  defp check_secret!(secret) when is_binary(secret) and byte_size(secret) >= @min_secret_bytes,
    do: :ok

  defp check_secret!(_secret) do
    raise ArgumentError,
          "Countersign.Config: :secret_key_base must be a string of at least " <>
            "#{@min_secret_bytes} bytes"
  end

  defp disclosure!(nil), do: nil

  defp disclosure!(%{version: version, text: text} = disclosure)
       when is_integer(version) and version > 0 and is_binary(text) and text != "" do
    sha256 = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

    case Map.get(disclosure, :sha256) do
      nil ->
        %{version: version, text: text, sha256: sha256}

      ^sha256 ->
        %{version: version, text: text, sha256: sha256}

      other ->
        raise ArgumentError,
              "Countersign.Config: :disclosure sha256 #{inspect(other)} does not match its text"
    end
  end

  defp disclosure!(other) do
    raise ArgumentError,
          "Countersign.Config: :disclosure must be %{version: pos_integer, text: string}, " <>
            "got #{inspect(other)}"
  end
end
