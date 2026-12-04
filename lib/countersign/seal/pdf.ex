defmodule Countersign.Seal.PDF do
  @moduledoc false
  # Just enough PDF to add a signature as an incremental update (ISO 32000-1
  # 7.5.6): read the classic cross-reference sections back through /Prev, find
  # the catalog and the first page, and append objects, a cross-reference
  # section and a trailer after the original bytes, which stay untouched.
  #
  # Objects are parsed into a small tree and written back from it; strings,
  # numbers and keywords keep their source text, so nothing read is re-encoded.

  @type value ::
          {:dict, [{String.t(), value()}]}
          | {:array, [value()]}
          | {:ref, non_neg_integer(), non_neg_integer()}
          | {:name, String.t()}
          | {:raw, binary()}

  @type doc :: %{
          bin: binary(),
          startxref: non_neg_integer(),
          trailer: [{String.t(), value()}],
          offsets: %{non_neg_integer() => non_neg_integer()}
        }

  @ws [0, ?\t, ?\n, ?\f, ?\r, ?\s]
  @delims ~c"()<>[]{}/%"

  # -- reading -------------------------------------------------------------------

  @doc "The document's last cross-reference chain and trailer."
  @spec open(binary()) :: {:ok, doc()} | {:error, :not_a_pdf | :xref_stream | :encrypted}
  def open(<<"%PDF-", _::binary>> = bin) do
    with {:ok, startxref} <- startxref(bin),
         {:ok, trailer, offsets} <- read_chain(bin, startxref, %{}, %{}) do
      cond do
        has?(trailer, "Encrypt") -> {:error, :encrypted}
        has?(trailer, "XRefStm") -> {:error, :xref_stream}
        not has?(trailer, "Root") or not has?(trailer, "Size") -> {:error, :not_a_pdf}
        true -> {:ok, %{bin: bin, startxref: startxref, trailer: trailer, offsets: offsets}}
      end
    end
  end

  def open(_bin), do: {:error, :not_a_pdf}

  defp startxref(bin) do
    tail = binary_part(bin, max(byte_size(bin) - 1024, 0), min(byte_size(bin), 1024))

    case Regex.scan(~r/startxref\s+(\d+)\s+%%EOF/, tail) do
      [] -> {:error, :not_a_pdf}
      matches -> {:ok, matches |> List.last() |> List.last() |> String.to_integer()}
    end
  end

  # Newest section first: an offset already read is not replaced by an older one.
  defp read_chain(bin, offset, offsets, seen) do
    cond do
      Map.has_key?(seen, offset) or offset >= byte_size(bin) ->
        {:error, :not_a_pdf}

      match?(<<"xref", _::binary>>, binary_part(bin, offset, byte_size(bin) - offset)) ->
        with {:ok, entries, trailer} <-
               read_section(binary_part(bin, offset + 4, byte_size(bin) - offset - 4)) do
          follow_prev(bin, trailer, Map.merge(entries, offsets), Map.put(seen, offset, true))
        end

      Regex.match?(
        ~r/\A\s*\d+\s+\d+\s+obj/,
        binary_part(bin, offset, min(64, byte_size(bin) - offset))
      ) ->
        {:error, :xref_stream}

      true ->
        {:error, :not_a_pdf}
    end
  end

  # The section's trailer with every offset of the chain behind it.
  defp follow_prev(bin, trailer, offsets, seen) do
    case get(trailer, "Prev") do
      {:raw, prev} -> older_offsets(bin, trailer, read_chain(bin, int(prev), offsets, seen))
      nil -> {:ok, trailer, offsets}
      _other -> {:error, :not_a_pdf}
    end
  end

  defp older_offsets(_bin, trailer, {:ok, _older_trailer, offsets}), do: {:ok, trailer, offsets}
  defp older_offsets(_bin, _trailer, error), do: error

  defp read_section(rest), do: read_subsections(skip_ws(rest), %{})

  defp read_subsections(<<"trailer", rest::binary>>, entries) do
    case parse_value(rest) do
      {:ok, {:dict, trailer}, _rest} -> {:ok, entries, trailer}
      _other -> {:error, :not_a_pdf}
    end
  end

  defp read_subsections(rest, entries) do
    case Regex.run(~r/\A(\d+)\s+(\d+)[ \t]*\r?\n?/, rest) do
      [header, first, count] ->
        rest = binary_part(rest, byte_size(header), byte_size(rest) - byte_size(header))

        {entries, rest} =
          read_entries(rest, String.to_integer(first), String.to_integer(count), entries)

        read_subsections(skip_ws(rest), entries)

      nil ->
        {:error, :not_a_pdf}
    end
  end

  defp read_entries(rest, _num, 0, entries), do: {entries, rest}

  defp read_entries(rest, num, count, entries) do
    case Regex.run(~r/\A\s*(\d{10})\s(\d{5})\s([nf])/, rest) do
      [line, offset, _gen, kind] ->
        entries =
          if kind == "n", do: Map.put_new(entries, num, String.to_integer(offset)), else: entries

        read_entries(
          binary_part(rest, byte_size(line), byte_size(rest) - byte_size(line)),
          num + 1,
          count - 1,
          entries
        )

      nil ->
        {entries, rest}
    end
  end

  @doc "Object `num`'s value, or `:error`."
  @spec object(doc(), non_neg_integer()) :: {:ok, value()} | :error
  def object(%{bin: bin, offsets: offsets}, num) do
    with offset when is_integer(offset) <- Map.get(offsets, num),
         rest = binary_part(bin, offset, byte_size(bin) - offset),
         [header] <- Regex.run(~r/\A\s*#{num}\s+\d+\s+obj/, rest),
         {:ok, value, _rest} <-
           parse_value(binary_part(rest, byte_size(header), byte_size(rest) - byte_size(header))) do
      {:ok, value}
    else
      _other -> :error
    end
  end

  @doc "`value`, or the object it refers to."
  @spec resolve(doc(), value()) :: {:ok, value()} | :error
  def resolve(doc, {:ref, num, _gen}), do: object(doc, num)
  def resolve(_doc, value), do: {:ok, value}

  @typedoc "An object's number and generation."
  @type id :: {non_neg_integer(), non_neg_integer()}

  @doc "The catalog's object id and dictionary."
  @spec catalog(doc()) :: {:ok, id(), [{String.t(), value()}]} | :error
  def catalog(%{trailer: trailer} = doc) do
    with {:ref, num, gen} <- get(trailer, "Root"),
         {:ok, {:dict, dict}} <- object(doc, num) do
      {:ok, {num, gen}, dict}
    else
      _other -> :error
    end
  end

  @doc "The first page's object id and dictionary."
  @spec first_page(doc(), [{String.t(), value()}]) ::
          {:ok, id(), [{String.t(), value()}]} | :error
  def first_page(doc, catalog), do: descend(doc, get(catalog, "Pages"), 0)

  defp descend(_doc, _node, depth) when depth > 32, do: :error

  defp descend(doc, {:ref, num, gen}, depth) do
    case object(doc, num) do
      {:ok, {:dict, dict}} -> page_or_kids(doc, {num, gen}, dict, depth)
      _other -> :error
    end
  end

  defp descend(_doc, _node, _depth), do: :error

  defp page_or_kids(doc, id, dict, depth) do
    case get(dict, "Type") do
      {:name, "Page"} -> {:ok, id, dict}
      {:name, "Pages"} -> kids(doc, dict, depth)
      _other -> :error
    end
  end

  defp kids(doc, dict, depth) do
    case resolve(doc, get(dict, "Kids")) do
      {:ok, {:array, [first | _]}} -> descend(doc, first, depth + 1)
      _other -> :error
    end
  end

  # -- dictionaries ----------------------------------------------------------------

  @spec get([{String.t(), value()}], String.t()) :: value() | nil
  def get(dict, key), do: Enum.find_value(dict, fn {k, v} -> if k == key, do: v end)

  defp has?(dict, key), do: get(dict, key) != nil

  @spec put([{String.t(), value()}], String.t(), value()) :: [{String.t(), value()}]
  def put(dict, key, value) do
    if has?(dict, key),
      do: Enum.map(dict, &replace(&1, key, value)),
      else: dict ++ [{key, value}]
  end

  defp replace({key, _old}, key, value), do: {key, value}
  defp replace(pair, _key, _value), do: pair

  @spec delete([{String.t(), value()}], String.t()) :: [{String.t(), value()}]
  def delete(dict, key), do: Enum.reject(dict, fn {k, _} -> k == key end)

  defp int(raw), do: raw |> String.trim() |> String.to_integer()

  # -- parsing ---------------------------------------------------------------------

  @doc false
  @spec parse_value(binary()) :: {:ok, value(), binary()} | :error
  def parse_value(bin) do
    case skip_ws(bin) do
      <<"<<", rest::binary>> ->
        parse_dict(rest, [])

      <<"[", rest::binary>> ->
        parse_array(rest, [])

      <<"/", rest::binary>> ->
        {name, rest} = take_regular(rest, "")
        {:ok, {:name, name}, rest}

      <<"(", _::binary>> = s ->
        raw(take_string(s))

      <<"<", _::binary>> = s ->
        raw(take_hex(s))

      s ->
        scalar(s)
    end
  end

  defp raw({:ok, raw, rest}), do: {:ok, {:raw, raw}, rest}
  defp raw(:error), do: :error

  defp scalar(<<c, _::binary>> = s) when c in ?0..?9 or c in [?+, ?-, ?.], do: number_or_ref(s)

  defp scalar(<<c, _::binary>> = s) when c in ?a..?z do
    {word, rest} = take_regular(s, "")
    {:ok, {:raw, word}, rest}
  end

  defp scalar(_other), do: :error

  defp number_or_ref(s) do
    case Regex.run(~r/\A(\d+)\s+(\d+)\s+R(?=[\s\/\[\]<>()%]|\z)/, s) do
      [whole, num, gen] ->
        {:ok, {:ref, String.to_integer(num), String.to_integer(gen)},
         binary_part(s, byte_size(whole), byte_size(s) - byte_size(whole))}

      nil ->
        {number, rest} = take_regular(s, "")
        {:ok, {:raw, number}, rest}
    end
  end

  defp parse_dict(bin, acc) do
    case skip_ws(bin) do
      <<">>", rest::binary>> ->
        {:ok, {:dict, Enum.reverse(acc)}, rest}

      <<"/", rest::binary>> ->
        {key, rest} = take_regular(rest, "")

        case parse_value(rest) do
          {:ok, value, rest} -> parse_dict(rest, [{key, value} | acc])
          :error -> :error
        end

      _other ->
        :error
    end
  end

  defp parse_array(bin, acc) do
    case skip_ws(bin) do
      <<"]", rest::binary>> ->
        {:ok, {:array, Enum.reverse(acc)}, rest}

      rest ->
        case parse_value(rest) do
          {:ok, value, rest} -> parse_array(rest, [value | acc])
          :error -> :error
        end
    end
  end

  defp skip_ws(<<c, rest::binary>>) when c in @ws, do: skip_ws(rest)
  defp skip_ws(<<"%", rest::binary>>), do: rest |> skip_comment() |> skip_ws()
  defp skip_ws(bin), do: bin

  defp skip_comment(<<c, rest::binary>>) when c in [?\n, ?\r], do: rest
  defp skip_comment(<<_, rest::binary>>), do: skip_comment(rest)
  defp skip_comment(<<>>), do: <<>>

  defp take_regular(<<c, rest::binary>>, acc) when c not in @ws and c not in @delims,
    do: take_regular(rest, acc <> <<c>>)

  defp take_regular(rest, acc), do: {acc, rest}

  # A literal string with balanced parentheses and backslash escapes, kept raw.
  defp take_string(<<"(", rest::binary>>), do: take_string(rest, 1, "(")

  defp take_string(<<"\\", c, rest::binary>>, depth, acc),
    do: take_string(rest, depth, acc <> <<?\\, c>>)

  defp take_string(<<"(", rest::binary>>, depth, acc),
    do: take_string(rest, depth + 1, acc <> "(")

  defp take_string(<<")", rest::binary>>, 1, acc), do: {:ok, acc <> ")", rest}

  defp take_string(<<")", rest::binary>>, depth, acc),
    do: take_string(rest, depth - 1, acc <> ")")

  defp take_string(<<c, rest::binary>>, depth, acc), do: take_string(rest, depth, acc <> <<c>>)
  defp take_string(<<>>, _depth, _acc), do: :error

  defp take_hex(bin) do
    case :binary.match(bin, ">") do
      {pos, 1} ->
        {:ok, binary_part(bin, 0, pos + 1), binary_part(bin, pos + 1, byte_size(bin) - pos - 1)}

      :nomatch ->
        :error
    end
  end

  # -- writing ---------------------------------------------------------------------

  @doc "`value`'s PDF text."
  @spec write(value()) :: iodata()
  def write({:dict, kv}),
    do: ["<<", Enum.map(kv, fn {k, v} -> ["/", k, " ", write(v), "\n"] end), ">>"]

  def write({:array, items}), do: ["[", Enum.map_intersperse(items, " ", &write/1), "]"]
  def write({:ref, num, gen}), do: [Integer.to_string(num), " ", Integer.to_string(gen), " R"]
  def write({:name, name}), do: ["/", name]
  def write({:raw, raw}), do: raw

  @doc """
  The document with `objects` (`{{num, gen}, iodata}`) appended as one
  incremental update, and each object's offset in the result, by number. A
  rewritten object keeps the generation its references name. The new
  section's trailer keeps the old one's keys, with /Size `size` and /Prev the
  old startxref.
  """
  @spec append(doc(), [{id(), iodata()}], non_neg_integer()) ::
          {binary(), %{non_neg_integer() => non_neg_integer()}}
  def append(%{bin: bin, startxref: prev, trailer: trailer}, objects, size) do
    lead = if String.ends_with?(bin, ["\n", "\r"]), do: bin, else: bin <> "\n"

    {body, entries, _} =
      Enum.reduce(objects, {[], %{}, byte_size(lead)}, fn {{num, gen}, text},
                                                          {acc, entries, at} ->
        chunk = IO.iodata_to_binary(["#{num} #{gen} obj\n", text, "\nendobj\n"])
        {[acc, chunk], Map.put(entries, num, {at, gen}), at + byte_size(chunk)}
      end)

    offsets = Map.new(entries, fn {num, {at, _gen}} -> {num, at} end)

    body = IO.iodata_to_binary(body)
    xref_at = byte_size(lead) + byte_size(body)

    trailer =
      trailer
      |> delete("Prev")
      |> put("Size", {:raw, Integer.to_string(size)})
      |> put("Prev", {:raw, Integer.to_string(prev)})

    tail =
      IO.iodata_to_binary([
        xref(entries),
        "trailer\n",
        write({:dict, trailer}),
        "\nstartxref\n#{xref_at}\n%%EOF\n"
      ])

    {lead <> body <> tail, offsets}
  end

  # One subsection per run of consecutive object numbers; each entry 20 bytes.
  defp xref(entries) do
    runs =
      entries
      |> Enum.sort()
      |> Enum.chunk_while(
        [],
        fn {n, _} = e, acc ->
          case acc do
            [{m, _} | _] when n == m + 1 -> {:cont, [e | acc]}
            [] -> {:cont, [e]}
            _gap -> {:cont, Enum.reverse(acc), [e]}
          end
        end,
        fn acc -> {:cont, Enum.reverse(acc), []} end
      )

    [
      "xref\n",
      Enum.map(runs, fn [{first, _} | _] = run ->
        [
          "#{first} #{length(run)}\n",
          Enum.map(run, fn {_, {at, gen}} ->
            [
              String.pad_leading(Integer.to_string(at), 10, "0"),
              " ",
              String.pad_leading(Integer.to_string(gen), 5, "0"),
              " n\r\n"
            ]
          end)
        ]
      end)
    ]
  end
end
