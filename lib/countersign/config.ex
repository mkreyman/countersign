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

  `:disclosure` is the electronic-records disclosure a signer accepts before
  signing: `%{version: pos_integer, text: String.t}` (an optional `:sha256`
  must match the text). Left out, it is `Countersign.Disclosure.default/0`;
  `nil` turns consent off, and then nothing can be signed.

  `:signature_pad`, when given, is `{module, function}`: a function component
  the signing page renders, with an `:id` assign, to capture a drawn
  signature. It must push `"signature_captured"` with `%{"image_data" =>
  "data:image/png;base64,..."}`. Left out, the page offers a typed signature
  only.

  `:sign_path`, default `"/sign"`, is where the host mounts the signing page;
  a link is `base_url <> sign_path <> "/" <> token`.

  `:session_key`, default `"countersign"`, is the session key
  `Countersign.Web.LinkController` keeps a verified code under.

  `:client_ip_session_key`, when given, is the session key under which the
  host's own plug keeps the signer's client IP, derived from a header the
  host's proxy sets and a client cannot forge. The signing page records that
  IP when the session holds one, and the socket's peer address otherwise. A
  page served behind a proxy needs it: the peer there is the proxy.

  `:code_worker`, when given, is a module that `use`s
  `Countersign.Workers.Code`: `Countersign.Requests.request_code/2` then
  enqueues the code's delivery on `:oban` (default `Oban`) in the transaction
  that wrote the code, instead of delivering it in the caller's process.

  `:certificate_worker`, when given, is a module that `use`s
  `Countersign.Workers.Certificate`: `Countersign.Requests.sign/3` then
  enqueues the signing certificate on `:oban` in the sign transaction.
  """

  @enforce_keys [:repo, :host, :signable, :delivery, :base_url, :secret_key_base]
  defstruct @enforce_keys ++
              [
                :disclosure,
                :code_worker,
                :certificate_worker,
                :signature_pad,
                :client_ip_session_key,
                sign_path: "/sign",
                session_key: "countersign",
                oban: Oban
              ]

  @type disclosure :: %{version: pos_integer(), text: String.t(), sha256: String.t()}

  @type t :: %__MODULE__{
          repo: module(),
          host: module(),
          signable: module(),
          delivery: module(),
          base_url: String.t(),
          secret_key_base: String.t(),
          disclosure: disclosure() | nil,
          sign_path: String.t(),
          session_key: String.t(),
          code_worker: module() | nil,
          certificate_worker: module() | nil,
          oban: Oban.name(),
          signature_pad: {module(), atom()} | nil,
          client_ip_session_key: String.t() | nil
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
  a malformed `:disclosure`, or a `:sign_path` that is not an absolute path.
  """
  @spec new!(keyword() | map()) :: t()
  def new!(opts) when is_list(opts) or is_map(opts) do
    opts = Map.new(opts)

    allowed =
      @enforce_keys ++
        [
          :disclosure,
          :sign_path,
          :session_key,
          :code_worker,
          :certificate_worker,
          :oban,
          :signature_pad,
          :client_ip_session_key
        ]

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
      disclosure: disclosure!(Map.get(opts, :disclosure, :default)),
      sign_path: sign_path!(Map.get(opts, :sign_path, "/sign")),
      session_key: session_key!(Map.get(opts, :session_key, "countersign")),
      code_worker: Map.get(opts, :code_worker),
      certificate_worker: Map.get(opts, :certificate_worker),
      oban: Map.get(opts, :oban, Oban),
      signature_pad: signature_pad!(Map.get(opts, :signature_pad)),
      client_ip_session_key: client_ip_session_key!(Map.get(opts, :client_ip_session_key))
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

  defp sign_path!(path) when is_binary(path) do
    trimmed = String.trim_trailing(path, "/")

    if String.starts_with?(trimmed, "/") and not String.contains?(trimmed, ["?", "#", " "]) do
      trimmed
    else
      raise ArgumentError,
            "Countersign.Config: :sign_path must be an absolute path such as \"/sign\", " <>
              "got #{inspect(path)}"
    end
  end

  defp sign_path!(other) do
    raise ArgumentError,
          "Countersign.Config: :sign_path must be a string, got #{inspect(other)}"
  end

  defp signature_pad!(nil), do: nil

  defp signature_pad!({module, function} = pad) when is_atom(module) and is_atom(function),
    do: pad

  defp signature_pad!(other) do
    raise ArgumentError,
          "Countersign.Config: :signature_pad must be {module, function}, got #{inspect(other)}"
  end

  defp client_ip_session_key!(nil), do: nil
  defp client_ip_session_key!(key) when is_binary(key) and key != "", do: key

  defp client_ip_session_key!(other) do
    raise ArgumentError,
          "Countersign.Config: :client_ip_session_key must be a non-empty string, got #{inspect(other)}"
  end

  defp session_key!(key) when is_binary(key) and key != "", do: key

  defp session_key!(other) do
    raise ArgumentError,
          "Countersign.Config: :session_key must be a non-empty string, got #{inspect(other)}"
  end

  defp disclosure!(:default), do: Countersign.Disclosure.default()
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
