defmodule Countersign.Seal.DER do
  @moduledoc false
  # The DER the seal writes and reads: CMS SignedData and X.509 certificates.
  # Encoding covers the handful of types those use; decoding walks one TLV at
  # a time and leaves the content raw, so a caller re-encodes nothing it read.

  import Bitwise

  @type tlv :: {tag :: byte(), content :: binary(), raw :: binary()}

  # -- encoding ------------------------------------------------------------------

  @spec tlv(byte(), iodata()) :: binary()
  def tlv(tag, content) do
    content = IO.iodata_to_binary(content)
    <<tag>> <> len(byte_size(content)) <> content
  end

  defp len(n) when n < 0x80, do: <<n>>

  defp len(n) do
    bytes = :binary.encode_unsigned(n)
    <<0x80 ||| byte_size(bytes)>> <> bytes
  end

  @spec seq([binary()]) :: binary()
  def seq(items), do: tlv(0x30, items)

  @doc false
  # A DER SET OF is sorted by its elements' encodings (X.690 11.6).
  @spec set([binary()]) :: binary()
  def set(items), do: tlv(0x31, Enum.sort(items))

  @spec oid(String.t()) :: binary()
  def oid(dotted) do
    [a, b | rest] = dotted |> String.split(".") |> Enum.map(&String.to_integer/1)
    tlv(0x06, Enum.map([40 * a + b | rest], &base128/1))
  end

  defp base128(n) when n < 0x80, do: <<n>>

  defp base128(n) do
    digits =
      Stream.unfold(n, fn
        0 -> nil
        x -> {x &&& 0x7F, x >>> 7}
      end)
      |> Enum.reverse()

    {init, [last]} = Enum.split(digits, -1)
    IO.iodata_to_binary(Enum.map(init, &(&1 ||| 0x80)) ++ [last])
  end

  @spec int(non_neg_integer() | binary()) :: binary()
  def int(n) when is_integer(n) and n >= 0, do: int(:binary.encode_unsigned(n))

  def int(<<first, _::binary>> = bytes) when first >= 0x80, do: tlv(0x02, <<0>> <> bytes)
  def int(bytes) when is_binary(bytes), do: tlv(0x02, bytes)

  @spec octet(binary()) :: binary()
  def octet(bin), do: tlv(0x04, bin)

  @spec bits(binary()) :: binary()
  def bits(bin), do: tlv(0x03, <<0>> <> bin)

  @spec utf8(String.t()) :: binary()
  def utf8(str), do: tlv(0x0C, str)

  @spec bool(boolean()) :: binary()
  def bool(true), do: tlv(0x01, <<0xFF>>)
  def bool(false), do: tlv(0x01, <<0>>)

  @doc "UTCTime through 2049, GeneralizedTime after (RFC 5280 4.1.2.5)."
  @spec time(DateTime.t()) :: binary()
  def time(%DateTime{year: year} = dt) when year < 2050,
    do: tlv(0x17, Calendar.strftime(dt, "%y%m%d%H%M%SZ"))

  def time(%DateTime{} = dt), do: tlv(0x18, Calendar.strftime(dt, "%Y%m%d%H%M%SZ"))

  @doc "A context-specific constructed tag `[n]` around `content`."
  @spec ctx(non_neg_integer(), iodata()) :: binary()
  def ctx(n, content), do: tlv(0xA0 + n, content)

  # -- decoding ------------------------------------------------------------------

  @doc "The first TLV of `bin` and what follows it."
  @spec take(binary()) :: {:ok, tlv(), binary()} | :error
  def take(<<tag, rest::binary>> = all) do
    with {:ok, n, hdr, body} <- read_len(rest),
         <<content::binary-size(^n), tail::binary>> <- body do
      {:ok, {tag, content, binary_part(all, 0, 1 + hdr + n)}, tail}
    else
      _short -> :error
    end
  end

  def take(_bin), do: :error

  defp read_len(<<n, rest::binary>>) when n < 0x80, do: {:ok, n, 1, rest}

  defp read_len(<<l, rest::binary>>) when l > 0x80 and l <= 0x84 do
    k = l - 0x80

    case rest do
      <<bytes::binary-size(^k), body::binary>> ->
        {:ok, :binary.decode_unsigned(bytes), 1 + k, body}

      _short ->
        :error
    end
  end

  defp read_len(_bin), do: :error

  @doc "Every TLV inside `content`, in order."
  @spec children(binary()) :: {:ok, [tlv()]} | :error
  def children(content), do: children(content, [])

  defp children(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp children(bin, acc) do
    case take(bin) do
      {:ok, tlv, rest} -> children(rest, [tlv | acc])
      :error -> :error
    end
  end

  @doc "The dotted form of an OBJECT IDENTIFIER's content."
  @spec oid_string(binary()) :: String.t()
  def oid_string(<<first, rest::binary>>) do
    [div(first, 40), rem(first, 40) | arcs(rest, 0, [])] |> Enum.join(".")
  end

  defp arcs(<<>>, _acc, out), do: Enum.reverse(out)
  defp arcs(<<1::1, b::7, rest::binary>>, acc, out), do: arcs(rest, (acc <<< 7) + b, out)
  defp arcs(<<0::1, b::7, rest::binary>>, acc, out), do: arcs(rest, 0, [(acc <<< 7) + b | out])
end
