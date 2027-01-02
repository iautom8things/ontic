defmodule Ontic.Secrets.Builtin do
  @moduledoc """
  Offline pattern screening for starter installs. No entropy or validity checks.

  What stands after a word such as `token:` counts as a credential, but for four forms that
  hold none: `[redacted]`, a 1Password reference (`op://`), a `${NAME}` placeholder, and a
  plain word after `token:` or `bearer`. In doubt it is a credential.

  The password in a URL counts too, but for an example such as `user:password@`, a placeholder
  and a URL to this machine.
  """
  @behaviour Ontic.Secrets
  @patterns [
    {"private key",
     ~r/-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|\z)/su},
    {"provider token",
     ~r/(?:gh[pousr]_|github_pat_|sk-|xox[baprs]-|AKIA|ASIA)[a-zA-Z0-9_-]{16,}/u},
    {"web token", ~r/eyJ[a-zA-Z0-9_-]{8,}\.eyJ[a-zA-Z0-9_-]{8,}\.[a-zA-Z0-9_-]{16,}/}
  ]
  @credential ~r/(bearer\s+|(?:password|passwd|secret|token|api[_-]?key)["']?\s*[:=]\s*)("(?:[^"\\]++|\\.)*+(?:"|\z)|'(?:[^'\\]++|\\.)*+(?:'|\z)|[^\s"'<>,;]{8,})/isu
  # The password in a URL, and the host it is for.
  @in_url ~r/(?<=:\/\/)[^\s\/:@?#"'<>]*:([^\s\/@?#"'<>]+)@([^\s\/:?#"'<>]*)/u
  @example ~r/\A(?:pass(?:word)?|secret|x+|\*+|\.+|\[redacted\]|\$[A-Za-z_][A-Za-z0-9_]*)\z/i
  @loopback ~w(localhost 127.0.0.1)
  @reference ~r/\Aop:\/\/[\w .-]+(?:\/[\w .-]+){1,3}\z/u
  @placeholder ~r/\A\$\{[A-Za-z_][A-Za-z0-9_]*\}\z/
  # Longer than any of these is a key more often than a word.
  @word ~r/\A[A-Za-z][a-z]{7,13}\z/
  @before_word ~r/\A(?:bearer\s+|token:\s*)\z/i
  # A piece with letters and digits, on the same line or the next one.
  @value_near ~r/\A[^\n]*?(?:\n[^\n]*?)?(?=[^\s"'<>,;]{8})(?=[^\s"'<>,;]*[0-9])(?=[^\s"'<>,;]*[A-Za-z])/
  @names_next ~r/\A["']?\s*[:=]/
  @bearer ~r/bearer\z/i
  @near 400

  @impl Ontic.Secrets
  def screen(text, _) do
    if String.valid?(text) do
      spans =
        for {kind, pattern} <- @patterns,
            [{start, length}] <- Regex.scan(pattern, text, return: :index),
            do: {start, start + length, kind}

      spans = spans ++ credentials(text) ++ in_urls(text)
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

  defp credentials(text) do
    for [{start, length}, label, value] <- Regex.scan(@credential, text, return: :index),
        not harmless?(text, label, value),
        do: {start, start + length, "credential"}
  end

  defp in_urls(text) do
    for [_url, {start, length} = value, host] <- Regex.scan(@in_url, text, return: :index),
        given = part(text, value),
        not (given =~ @example or given =~ @placeholder or part(text, host) in @loopback),
        do: {start, start + length, "credential"}
  end

  defp harmless?(text, {start, _} = label, {at, length} = value) do
    written = part(text, value)
    bare = bare(written)
    behind = near(text, at + length)

    # It can be the name of the next one itself.
    not (behind =~ @names_next or bare =~ @bearer) and
      (bare == "[redacted]" or bare =~ @reference or bare =~ @placeholder or
         (bare =~ @word and part(text, label) =~ @before_word and
            not String.starts_with?(written, ["\"", "'"]) and not inside_name?(text, start) and
            not (behind =~ @value_near)))
  end

  # `auth_token:` names a field, so what follows is its value.
  defp inside_name?(_text, 0), do: false
  defp inside_name?(text, start), do: binary_part(text, start - 1, 1) =~ ~r/[A-Za-z0-9_-]/

  defp bare(<<quote, _::binary>> = written) when quote in ~c("'),
    do: String.trim(written, <<quote>>)

  defp bare(written), do: String.replace(written, ~r/[.!?)]+\z/, "")

  defp part(text, {start, length}), do: binary_part(text, start, length)
  defp near(text, at), do: binary_part(text, at, min(@near, byte_size(text) - at))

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
