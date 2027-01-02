defmodule Ontic.Runtime.Gate.Shell do
  @moduledoc """
  Reads a shell command the way the gate needs it, and never runs it.

  `parse/2` splits the text into simple commands at pipes, `&&`, `||`,
  `;`, `&`, newlines and parentheses, and each command into words. Quotes
  and backslash escapes are removed, `$VAR` and `${VAR}` expand from the
  env given, and `$(...)` and backtick substitutions are kept as text for the
  caller to read as commands of their own. A word that holds a substitution
  or a variable the env lacks is dynamic: its value is unknown until the
  shell runs. So is one with an unquoted brace, which can become several words,
  and one with a $'...' or $"..." quote. A heredoc's body, or a here-string, becomes its command's
  stdin text.

  The answer is `{:ok, [command]}` in the order the commands appear, or
  `:error` for text a shell would not run as given: an unclosed quote,
  substitution or heredoc.
  """

  @type word :: %{text: String.t(), dynamic?: boolean(), subs: [String.t()]}
  @type command :: %{words: [word()], piped?: boolean(), stdin: String.t() | nil}

  @ops [
    {"&&", :and},
    {"||", :or},
    {"|&", :pipe},
    {";;", :semi},
    {"|", :pipe},
    {";", :semi},
    {"&", :amp},
    {"(", :group},
    {")", :group}
  ]

  @keywords ~w(if then else elif fi do done while until ! { } time)

  @doc "Parses `text` with `env` for variable expansion."
  @spec parse(String.t(), %{String.t() => String.t()}) :: {:ok, [command()]} | :error
  def parse(text, env \\ %{}) when is_binary(text) do
    case lex(text, %{env: env, tokens: [], word: nil, pending: [], bodies: %{}, n: 0}) do
      {:ok, st} -> {:ok, commands(Enum.reverse(st.tokens), st.bodies)}
      :error -> :error
    end
  end

  ## Lexing

  defp lex(<<>>, st) do
    st = end_word(st)

    case st.pending do
      [] -> {:ok, st}
      _unread_heredoc -> :error
    end
  end

  defp lex(<<"\\\n", rest::binary>>, st), do: lex(rest, st)
  defp lex(<<"\\", c::utf8, rest::binary>>, st), do: lex(rest, add(st, <<c::utf8>>))
  defp lex(<<"\\">>, st), do: lex(<<>>, st)

  defp lex(<<"\n", rest::binary>>, st) do
    st = st |> end_word() |> push({:op, :newline})

    case read_bodies(rest, Enum.reverse(st.pending), st.bodies) do
      {:ok, rest, bodies} -> lex(rest, %{st | pending: [], bodies: bodies})
      :error -> :error
    end
  end

  defp lex(<<c, rest::binary>>, st) when c in [?\s, ?\t, ?\r], do: lex(rest, end_word(st))

  defp lex(<<"#", rest::binary>>, %{word: nil} = st) do
    case :binary.split(rest, "\n") do
      [_comment, after_line] -> lex("\n" <> after_line, st)
      [_comment] -> lex(<<>>, st)
    end
  end

  defp lex(<<"'", rest::binary>>, st) do
    case :binary.split(rest, "'") do
      [quoted, rest] -> lex(rest, st |> add("") |> add(quoted))
      [_unclosed] -> :error
    end
  end

  defp lex(<<"\"", rest::binary>>, st) do
    case double(rest, add(st, "")) do
      {:ok, rest, st} -> lex(rest, st)
      :error -> :error
    end
  end

  # A shell leaves {} alone, and a { on its own opens a group.
  defp lex(<<"{}", rest::binary>>, st), do: lex(rest, add(st, "{}"))

  defp lex(<<"{", rest::binary>>, st) do
    if st.word == nil and rest =~ ~r/\A(?:\s|\z)/,
      do: lex(rest, add(st, "{")),
      else: lex(rest, dynamic(st, "{"))
  end

  # Escapes in $'...' can spell any character, and \' does not end it.
  defp lex(<<"$'", rest::binary>>, st) do
    case Regex.run(~r/\A((?:[^'\\]++|\\.)*+)'/s, rest) do
      [whole, quoted] -> lex(String.replace_prefix(rest, whole, ""), dynamic(st, quoted))
      nil -> :error
    end
  end

  defp lex(<<"$\"", rest::binary>>, st) do
    case double(rest, dynamic(st, "")) do
      {:ok, rest, st} -> lex(rest, st)
      :error -> :error
    end
  end

  defp lex(<<"$((", _::binary>> = text, st) do
    case balanced(binary_part(text, 1, byte_size(text) - 1)) do
      {:ok, _inner, rest} -> lex(rest, dynamic(st))
      :error -> :error
    end
  end

  defp lex(<<"$(", rest::binary>>, st) do
    case balanced("(" <> rest) do
      {:ok, inner, rest} -> lex(rest, sub(st, inner))
      :error -> :error
    end
  end

  defp lex(<<"`", rest::binary>>, st) do
    case backtick(rest, []) do
      {:ok, inner, rest} -> lex(rest, sub(st, inner))
      :error -> :error
    end
  end

  defp lex(<<"$", _::binary>> = text, st) do
    {rest, st} = var(text, st)
    lex(rest, st)
  end

  defp lex(<<"<<<", rest::binary>>, st), do: lex(rest, st |> end_word() |> push({:redir, :here}))

  defp lex(<<"<<", rest::binary>>, st) do
    {strip?, rest} =
      case rest do
        <<"-", rest::binary>> -> {true, rest}
        rest -> {false, rest}
      end

    case delimiter(String.trim_leading(rest, " ")) do
      {:ok, delim, rest} ->
        st = end_word(st)
        n = st.n + 1
        st = %{st | n: n, pending: [{n, delim, strip?} | st.pending]}
        lex(rest, push(st, {:heredoc, n}))

      :error ->
        :error
    end
  end

  defp lex(<<"&>", rest::binary>>, st),
    do: lex(String.replace_prefix(rest, ">", ""), st |> end_word() |> push({:redir, :file}))

  defp lex(<<c, rest::binary>>, st) when c in [?>, ?<] do
    rest = rest |> String.replace_prefix(">", "") |> String.replace_prefix("&", "")
    lex(rest, st |> drop_fd() |> push({:redir, :file}))
  end

  defp lex(text, st) do
    case Enum.find(@ops, fn {op, _} -> String.starts_with?(text, op) end) do
      {op, kind} ->
        rest = binary_part(text, byte_size(op), byte_size(text) - byte_size(op))
        lex(rest, st |> end_word() |> push({:op, kind}))

      nil ->
        <<c::utf8, rest::binary>> = text
        lex(rest, add(st, <<c::utf8>>))
    end
  end

  # Inside double quotes a backslash escapes only $, a backtick, ", \ and a
  # newline; substitutions and variables still expand.
  defp double(<<"\"", rest::binary>>, st), do: {:ok, rest, st}

  defp double(<<"\\", c, rest::binary>>, st) when c in [?$, ?`, ?", ?\\],
    do: double(rest, add(st, <<c>>))

  defp double(<<"\\\n", rest::binary>>, st), do: double(rest, st)

  defp double(<<"$((", _::binary>> = text, st) do
    case balanced(binary_part(text, 1, byte_size(text) - 1)) do
      {:ok, _inner, rest} -> double(rest, dynamic(st))
      :error -> :error
    end
  end

  defp double(<<"$(", rest::binary>>, st) do
    case balanced("(" <> rest) do
      {:ok, inner, rest} -> double(rest, sub(st, inner))
      :error -> :error
    end
  end

  defp double(<<"`", rest::binary>>, st) do
    case backtick(rest, []) do
      {:ok, inner, rest} -> double(rest, sub(st, inner))
      :error -> :error
    end
  end

  defp double(<<"$", _::binary>> = text, st) do
    {rest, st} = var(text, st)
    double(rest, st)
  end

  defp double(<<c::utf8, rest::binary>>, st), do: double(rest, add(st, <<c::utf8>>))
  defp double(_text, _st), do: :error

  # The text inside balanced parentheses, quotes respected: "(a (b) 'c)')x"
  # gives "a (b) 'c)'" and "x".
  defp balanced("(" <> rest), do: balanced(rest, 1, [])

  defp balanced(<<")", rest::binary>>, 1, acc),
    do: {:ok, IO.iodata_to_binary(Enum.reverse(acc)), rest}

  defp balanced(<<")", rest::binary>>, depth, acc), do: balanced(rest, depth - 1, [")" | acc])
  defp balanced(<<"(", rest::binary>>, depth, acc), do: balanced(rest, depth + 1, ["(" | acc])

  defp balanced(<<q, rest::binary>>, depth, acc) when q in [?', ?"] do
    case :binary.split(rest, <<q>>) do
      [quoted, rest] -> balanced(rest, depth, [<<q>> <> quoted <> <<q>> | acc])
      [_unclosed] -> :error
    end
  end

  defp balanced(<<"\\", c::utf8, rest::binary>>, depth, acc),
    do: balanced(rest, depth, [<<"\\", c::utf8>> | acc])

  defp balanced(<<c::utf8, rest::binary>>, depth, acc),
    do: balanced(rest, depth, [<<c::utf8>> | acc])

  defp balanced(_text, _depth, _acc), do: :error

  defp backtick(<<"`", rest::binary>>, acc),
    do: {:ok, IO.iodata_to_binary(Enum.reverse(acc)), rest}

  defp backtick(<<"\\`", rest::binary>>, acc), do: backtick(rest, ["`" | acc])
  defp backtick(<<c::utf8, rest::binary>>, acc), do: backtick(rest, [<<c::utf8>> | acc])
  defp backtick(_text, _acc), do: :error

  defp var(<<"${", rest::binary>>, st) do
    case :binary.split(rest, "}") do
      [name, rest] -> {rest, expand(st, name, "${" <> name <> "}")}
      [_unclosed] -> {rest, dynamic(st, "${")}
    end
  end

  defp var(<<"$", rest::binary>>, st) do
    case Regex.run(~r/^[A-Za-z_][A-Za-z0-9_]*/, rest) do
      [name] -> {String.replace_prefix(rest, name, ""), expand(st, name, "$" <> name)}
      nil -> special(rest, st)
    end
  end

  defp special(<<c, rest::binary>>, st) when c in ~c"?@*#$!-0123456789",
    do: {rest, dynamic(st, "$" <> <<c>>)}

  defp special(rest, st), do: {rest, add(st, "$")}

  defp expand(st, name, raw) do
    case Map.fetch(st.env, name) do
      {:ok, value} -> add(st, value)
      :error -> dynamic(st, raw)
    end
  end

  # A heredoc delimiter: a word, quoted or not.
  defp delimiter(<<q, rest::binary>>) when q in [?', ?"] do
    case :binary.split(rest, <<q>>) do
      [delim, rest] -> {:ok, delim, rest}
      [_unclosed] -> :error
    end
  end

  defp delimiter(text) do
    case Regex.run(~r/^[^\s;&|<>()]+/, text) do
      [delim] -> {:ok, String.trim(delim, "\\"), String.replace_prefix(text, delim, "")}
      nil -> :error
    end
  end

  defp read_bodies(rest, [], bodies), do: {:ok, rest, bodies}

  defp read_bodies(rest, [{n, delim, strip?} | more], bodies) do
    case body(rest, delim, strip?, []) do
      {:ok, text, rest} -> read_bodies(rest, more, Map.put(bodies, n, text))
      :error -> :error
    end
  end

  defp body(<<>>, _delim, _strip?, _acc), do: :error

  defp body(text, delim, strip?, acc) do
    {line, rest} =
      case :binary.split(text, "\n") do
        [line, rest] -> {line, rest}
        [line] -> {line, <<>>}
      end

    line = if strip?, do: String.trim_leading(line, "\t"), else: line

    if String.trim_trailing(line, "\r") == delim,
      do: {:ok, Enum.join(Enum.reverse(acc), "\n"), rest},
      else: body(rest, delim, strip?, [line | acc])
  end

  ## The token list

  defp add(%{word: nil} = st, text), do: %{st | word: %{text: [text], dynamic?: false, subs: []}}
  defp add(%{word: w} = st, text), do: %{st | word: %{w | text: [w.text | text]}}

  defp dynamic(st, raw \\ "$") do
    st = add(st, raw)
    %{st | word: %{st.word | dynamic?: true}}
  end

  defp sub(st, inner) do
    st = dynamic(st, "$(" <> inner <> ")")
    %{st | word: %{st.word | subs: st.word.subs ++ [inner]}}
  end

  # The 2 of "2>" names a file descriptor, not a word.
  defp drop_fd(%{word: %{text: text, dynamic?: false, subs: []}} = st) do
    if IO.iodata_to_binary(text) =~ ~r/^\d+$/, do: %{st | word: nil}, else: end_word(st)
  end

  defp drop_fd(st), do: end_word(st)

  defp end_word(%{word: nil} = st), do: st

  defp end_word(%{word: w} = st),
    do: push(%{st | word: nil}, {:word, %{w | text: IO.iodata_to_binary(w.text)}})

  defp push(st, token), do: %{st | tokens: [token | st.tokens]}

  ## Commands

  defp commands(tokens, bodies) do
    {done, current, _redir} =
      Enum.reduce(tokens, {[], new(false), nil}, fn
        {:word, word}, {done, cmd, :file} -> {done, target(cmd, word), nil}
        {:word, word}, {done, cmd, :here} -> {done, %{cmd | stdin: word.text}, nil}
        {:word, word}, {done, cmd, nil} -> {done, word(cmd, word), nil}
        {:redir, kind}, {done, cmd, _} -> {done, cmd, kind}
        {:heredoc, n}, {done, cmd, redir} -> {done, %{cmd | stdin: Map.get(bodies, n)}, redir}
        {:op, :pipe}, {done, cmd, _} -> {close(done, cmd), new(true), nil}
        {:op, _}, {done, cmd, _} -> {close(done, cmd), new(false), nil}
      end)

    done |> close(current) |> Enum.reverse()
  end

  defp new(piped?), do: %{words: [], piped?: piped?, stdin: nil}

  # A keyword at a command's start (if, then, do, !) only opens what follows.
  defp word(%{words: []} = cmd, %{text: text, dynamic?: false}) when text in @keywords, do: cmd
  defp word(cmd, word), do: %{cmd | words: cmd.words ++ [word]}

  # A redirect's target is a file the command writes or reads, not an
  # argument, but the substitutions in it still run.
  defp target(cmd, %{subs: []}), do: cmd
  defp target(cmd, word), do: %{cmd | words: cmd.words ++ [%{word | text: ""}]}

  defp close(done, %{words: [], stdin: nil}), do: done
  defp close(done, cmd), do: [cmd | done]
end
