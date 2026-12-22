defmodule Ontic.Secrets.Builtin do
  @moduledoc "Offline pattern screening for starter installs. No entropy or validity checks."
  @behaviour Ontic.Secrets
  @patterns [
    {"private key",
     ~r/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)/su},
    {"provider token",
     ~r/(?:gh[pousr]_|github_pat_|sk-|xox[baprs]-|AKIA|ASIA)[a-zA-Z0-9_-]{16,}/u},
    {"credential",
     ~r/(?:bearer\s+|(?:password|passwd|secret|token|api[_-]?key)["']?\s*[:=]\s*)(?:"(?:[^"\\]++|\\.)*+(?:"|\z)|'(?:[^'\\]++|\\.)*+(?:'|\z)|[^\s"'<>,;]{8,})/isu}
  ]

  @impl Ontic.Secrets
  def screen(text, _) do
    if String.valid?(text) do
      spans =
        for {kind, pattern} <- @patterns,
            [{start, length}] <- Regex.scan(pattern, text, return: :index),
            do: {start, start + length, kind}

      offsets = spans |> Enum.flat_map(fn {a, b, _} -> [a, b] end) |> Enum.uniq() |> Enum.sort()

      {positions, _} =
        Enum.map_reduce(offsets, {0, 0}, fn at, {last, n} ->
          count = n + length(String.to_charlist(binary_part(text, last, at - last)))
          {{at, count}, {at, count}}
        end)

      index = Map.new(positions)

      case Enum.sort(spans) do
        [] ->
          :clean

        hits ->
          {:found,
           Enum.map(hits, fn {a, b, k} ->
             %{kind: k, start: index[a], length: index[b] - index[a]}
           end)}
      end
    else
      {:error, "Invalid UTF-8"}
    end
  rescue
    _ -> {:error, "Built-in screening failed"}
  end

  @fixtures [
    {"🔐 password='two words'", "🔐 [redacted]"},
    {"ghp_" <> String.duplicate("x", 20), "[redacted]"},
    {"-----BEGIN PRIVATE KEY-----\nexample\n-----END PRIVATE KEY-----", "[redacted]"}
  ]
  def self_test do
    if screen("plain text", []) == :clean and
         Enum.all?(@fixtures, fn {sample, expected} ->
           case screen(sample, []) do
             {:found, spans} -> Ontic.Secrets.redact(sample, spans) == expected
             _ -> false
           end
         end), do: :ok, else: :error
  end
end
