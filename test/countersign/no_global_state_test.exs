defmodule Countersign.NoGlobalStateTest do
  @moduledoc """
  The package takes everything through `Countersign.Config`: nothing under
  `lib/` may read or write application env, OS env or `:persistent_term`.
  """

  use ExUnit.Case, async: true

  @forbidden [
    ~r/\bApplication\.(get_env|fetch_env!?|put_env|get_all_env|compile_env!?)\b/,
    ~r/\bSystem\.(get_env|fetch_env!?|put_env|delete_env)\b/,
    ~r/:persistent_term\b/
  ]

  test "lib/ reads no application env, OS env or :persistent_term" do
    files = Path.wildcard(Path.expand("../../lib/**/*.{ex,exs}", __DIR__))
    assert files != []

    hits =
      for file <- files,
          {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          Enum.any?(@forbidden, &Regex.match?(&1, line)),
          do: "#{Path.relative_to_cwd(file)}:#{number}: #{String.trim(line)}"

    assert hits == [], "global state read in lib/:\n" <> Enum.join(hits, "\n")
  end
end
