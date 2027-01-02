defmodule Ontic.Secrets.Builtin do
  @moduledoc """
  Offline pattern screening for starter installs. No entropy or validity checks.

  What stands on the same line after a word such as `token:` counts as a credential, but for the
  forms that hold none: `[redacted]`, a plain word after `token:` or `bearer`, and a reference to
  where the secret is. That is a variable, also with a default, a `$(command)`, a path in the
  home folder, or an address that starts with `op://` or `keychain:`. In doubt it is a credential.

  The password in a URL counts too, but for an example and a URL to a local host. Those two lists
  are the ones of the `secret-scan` CLI.
  """
  @behaviour Ontic.Secrets
  @patterns [
    {"private key",
     ~r/-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|\z)/su},
    {"provider token",
     ~r/(?:gh[pousr]_|github_pat_|sk-|xox[baprs]-|AKIA|ASIA)[a-zA-Z0-9_-]{16,}/u},
    {"web token", ~r/eyJ[a-zA-Z0-9_-]{8,}\.eyJ[a-zA-Z0-9_-]{8,}\.[a-zA-Z0-9_-]{16,}/}
  ]
  @credential ~r/(bearer\s+|(?:password|passwd|secret|token|api[_-]?key)["']?\h*[:=]\h*)("\$\([^)\n]*\)"|"(?:[^"\\]++|\\.)*+(?:"|\z)|'(?:[^'\\]++|\\.)*+(?:'|\z)|\$(?:\([^)\n]*\)|\{[^}\n]*\})[^\s"'<>,;]*|[^\s"'<>,;]{8,})/isu
  # The password in a URL, and the host it is for.
  @in_url ~r/(?<=:\/\/)[^\s\/:@?#"'<>,|]*:([^\s\/@?#"'<>,|]+)@(\[[^\]\s]*\]|[^\s\/:?#"'<>`);]*)/u
  @example ~r/dummy|example|placeholder|changeme|change_me|redacted|concealed|masked|filtered|sample|fake|your[_-]?|xxxx|\*\*\*|\.\.\.|\$\{|\$\(|^\$|%s|\{\{|^\{[^}]*\}$|test_?(?:token|key|secret|password)|^(?:password|passwd|secret|token|postgres|root|admin|guest|user|pass|none|null|true|false|string)$/i
  @local ~r/\A(?:127\.0\.0\.1|0\.0\.0\.0|\[::1\]|host\.docker\.internal|[a-z0-9_-]+)\z/i

  # Where a secret is, and not the secret. Each is the whole value.
  @op ~r/\Aop:\/\/(?:[\w .-]|\$\w+|\$\{\w+\})+(?:\/(?:[\w .-]|\$\w+|\$\{\w+\})+){1,3}(?:\?(?:attribute|attr|ssh-format)=[\w-]+)?\z/u
  @variable ~r/\A\$(?:[A-Za-z_][A-Za-z0-9_]*|\{[A-Za-z_][A-Za-z0-9_]*(?::?[-=?+][^}]*)?\})\z/
  @command ~r/\A\$\(.*\)\z/s
  @home ~r/\A(?:~|\$HOME|\$\{HOME\})\/[^\s=:]*\z/
  @keychain ~r/\Akeychain:[\w .@:\/-]+\z/u
  @references [@op, @variable, @home, @keychain]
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
    @credential
    |> Regex.scan(text, return: :index)
    |> Enum.flat_map(fn [{start, length}, label, value] ->
      cond do
        command?(part(text, value)) -> in_command(text, value)
        harmless?(text, label, value) -> []
        true -> [{start, start + length, "credential"}]
      end
    end)
  end

  defp command?(written),
    do: written |> String.trim("\"") |> String.replace(~r/[.!?`]+\z/, "") =~ @command

  # A command can be given a secret itself.
  defp in_command(text, {at, length}) do
    for {from, to, kind} <- credentials(binary_part(text, at + 1, length - 1)),
        do: {at + 1 + from, at + 1 + to, kind}
  end

  defp in_urls(text) do
    for [_url, {start, length} = value, host] <- Regex.scan(@in_url, text, return: :index),
        not (example?(part(text, value)) or local?(part(text, host))),
        do: {start, start + length, "credential"}
  end

  defp example?(given),
    do: given =~ @example or given |> String.graphemes() |> Enum.uniq() |> length() <= 3

  defp local?(host), do: String.replace(host, ~r/[.,]+\z/, "") =~ @local

  defp harmless?(text, {start, _} = label, {at, length} = value) do
    written = part(text, value)
    bare = bare(written)
    behind = near(text, at + length)

    # It can be the name of the next one itself.
    not (behind =~ @names_next or bare =~ @bearer) and
      (bare == "[redacted]" or Enum.any?(@references, &(bare =~ &1)) or
         (bare =~ @word and part(text, label) =~ @before_word and
            not String.starts_with?(written, ["\"", "'"]) and not inside_name?(text, start) and
            not (behind =~ @value_near)))
  end

  # `auth_token:` names a field, so what follows is its value.
  defp inside_name?(_text, 0), do: false
  defp inside_name?(text, start), do: binary_part(text, start - 1, 1) =~ ~r/[A-Za-z0-9_-]/

  defp bare(<<quote, _::binary>> = written) when quote in ~c("'),
    do: String.trim(written, <<quote>>)

  defp bare(written), do: String.replace(written, ~r/[.!?)`]+\z/, "")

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
