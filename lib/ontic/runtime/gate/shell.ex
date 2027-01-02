defmodule Ontic.Runtime.Gate.Shell do
  @moduledoc """
  Reads a shell command the way the gate needs it, and never runs it.

  `parse/2` splits the text into simple commands at pipes, `&&`, `||`,
  `;`, `&`, newlines and parentheses, and each command into words. Quotes
  and backslash escapes are removed, `$VAR` and `${VAR}` expand from the
  env given, and `$(...)` and backtick substitutions are kept as text for the
  caller to read as commands of their own. A word is static only when
  each unquoted character in it is one the shell leaves alone. Any other makes
  it dynamic: its value is unknown until the shell runs. So are a substitution,
  a variable the env lacks and a form that nobody thought of.

  Some forms are common and read exactly:

    * ~ alone or before a slash stands for the home, and inside a word it is
      itself (HEAD~2).
    * ^ and # inside a word are themselves (HEAD^, #12).
    * a/{b,c}.ex is two words when only letters, digits, and . _ - / stand between
      the commas. @{u} and v1^{commit} are themselves.
    * *, ? and [ stay in the text, and `glob?` says so. What they find is not known.

  A heredoc's body, or a here-string, becomes its command's stdin text.

  The answer is `{:ok, [command]}` in the order the commands appear, or
  `:error` for text a shell would not run as given: an unclosed quote,
  substitution or heredoc. Two parentheses that open a command are an error too. A shell
  works out what they hold as arithmetic, and that can run a command.
  """

  @type word :: %{
          text: String.t(),
          dynamic?: boolean(),
          glob?: boolean(),
          subs: [String.t()]
        }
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

  # One word becomes at most this many by its braces.
  @most_words 64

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
  defp lex(<<"\\">>, st), do: lex(<<>>, dynamic(st, "\\"))

  defp lex(<<"\n", rest::binary>>, st) do
    st = st |> end_word() |> push({:op, :newline})

    case read_bodies(rest, Enum.reverse(st.pending), st.bodies) do
      {:ok, rest, bodies} -> lex(rest, %{st | pending: [], bodies: bodies})
      :error -> :error
    end
  end

  defp lex(<<c, rest::binary>>, st) when c in [?\s, ?\t], do: lex(rest, end_word(st))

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

  defp lex(<<"{", rest::binary>> = text, st) do
    cond do
      st.word == nil and alone?(rest) ->
        lex(rest, add(st, "{"))

      match = Regex.run(~r/\A\{([\w.\/-]*(?:,[\w.\/-]*)+)\}/, text) ->
        [whole, inner] = match
        lex(String.replace_prefix(text, whole, ""), branch(st, String.split(inner, ",")))

      true ->
        lex(rest, dynamic(st, "{"))
    end
  end

  # Names of git: @{u}, main@{1} and v1^{commit}.
  defp lex(<<c, "{", _::binary>> = text, st) when c == ?@ or (c == ?^ and st.word != nil) do
    case Regex.run(~r/\A.\{[\w:\/-]*\}/, text) do
      [whole] -> lex(String.replace_prefix(text, whole, ""), add(st, whole))
      nil -> lex(binary_part(text, 1, byte_size(text) - 1), add(st, <<c>>))
    end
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
    {rest, st} = var(text, st, false)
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

  # A parenthesis in a word, or after one, is a pattern of zsh, and that can run a command.
  # Two that open a command are arithmetic, also with the line going on between them.
  defp lex(<<"(", rest::binary>>, st) do
    cond do
      st.word != nil or in_command?(st.tokens) ->
        lex(rest, st |> dynamic("") |> end_word() |> push({:op, :group}))

      rest =~ ~r/\A(?:\\\n)*\(/ ->
        :error

      true ->
        lex(rest, push(st, {:op, :group}))
    end
  end

  defp lex(text, st) do
    case Enum.find(@ops, fn {op, _} -> String.starts_with?(text, op) end) do
      {op, kind} ->
        rest = binary_part(text, byte_size(op), byte_size(text) - byte_size(op))
        lex(rest, st |> end_word() |> push({:op, kind}))

      nil ->
        unquoted(text, st)
    end
  end

  defp unquoted(<<c::utf8, rest::binary>>, st) do
    char = <<c::utf8>>

    cond do
      char =~ ~r/\A[\p{L}\p{M}\p{N}_\-.\/,:@%+!\]]\z/u -> lex(rest, add(st, char))
      c in ~c"*?[" -> lex(rest, glob(st, char))
      c == ?~ and st.word == nil and left_alone?(c, rest, nil) -> lex(rest, home(st))
      left_alone?(c, rest, st.word) -> lex(rest, add(st, char))
      true -> lex(rest, dynamic(st, char))
    end
  end

  defp unquoted(_no_text, _st), do: :error

  # = alone is for a test. At the start of a word, zsh puts a program's path in its place.
  defp left_alone?(?=, rest, nil), do: alone?(rest) or rest =~ ~r/\A=(?:\s|\z)/
  defp left_alone?(?=, _rest, _word), do: true
  defp left_alone?(?}, rest, nil), do: alone?(rest)
  defp left_alone?(c, _rest, word) when c in ~c"^#", do: word != nil

  # ~name, ~+ and ~- are folders. So is a ~ after = or : in some words.
  defp left_alone?(?~, rest, nil), do: alone?(rest) or String.starts_with?(rest, "/")
  defp left_alone?(?~, _rest, word), do: IO.iodata_to_binary(word.text) =~ ~r/[^=:]\z/s

  defp left_alone?(_c, _rest, _word), do: false

  defp alone?(rest), do: rest =~ ~r/\A(?:[\s;&|)]|\z)/

  # Whether a word of the command that is being read stands before.
  defp in_command?([{:word, %{text: text, dynamic?: false}} | before]) when text in @keywords,
    do: in_command?(before)

  defp in_command?([{:word, _word} | _before]), do: true
  defp in_command?(_before), do: false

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
    {rest, st} = var(text, st, true)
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

  defp var(<<"${", rest::binary>>, st, quoted?) do
    case :binary.split(rest, "}") do
      [name, rest] -> {rest, expand(st, name, "${" <> name <> "}", quoted?)}
      [_unclosed] -> {rest, dynamic(st, "${")}
    end
  end

  # zsh reads more behind a name: $HOME:h is the folder above, $HOME[1] a letter, and any letter
  # goes on with the name. A shell drops a backslash and a line break first, so what stands behind
  # them goes on too.
  defp var(<<"$", rest::binary>>, st, quoted?) do
    case Regex.run(~r/^([A-Za-z_][A-Za-z0-9_]*)([:\[\x80-\xff]|\\\n|)/, rest) do
      [name, name, ""] ->
        {String.replace_prefix(rest, name, ""), expand(st, name, "$" <> name, quoted?)}

      [_more, name, _sign] ->
        {String.replace_prefix(rest, name, ""), dynamic(st, "$" <> name)}

      nil ->
        if rest =~ ~r/\A(?:[\s|)"'\/.,;]|\\(?!\n)|\z)/,
          do: {rest, add(st, "$")},
          else: {rest, dynamic(st, "$")}
    end
  end

  # Outside quotes a value is split into words, and its patterns count.
  defp expand(st, name, raw, quoted?) do
    case Map.fetch(st.env, name) do
      {:ok, value} ->
        if quoted? or value =~ ~r/\A[\w.\/@%+:,-]*\z/, do: add(st, value), else: dynamic(st, raw)

      :error ->
        dynamic(st, raw)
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

  # `before` holds what stands before `text` in each word that the braces so far make.
  defp add(%{word: nil} = st, text) do
    %{
      st
      | word: %{before: [""], text: [text], dynamic?: false, glob?: false, home?: false, subs: []}
    }
  end

  defp add(%{word: w} = st, text), do: %{st | word: %{w | text: [w.text | text]}}

  defp dynamic(st, raw \\ "$") do
    st = add(st, raw)
    %{st | word: %{st.word | dynamic?: true}}
  end

  defp glob(st, raw) do
    st = add(st, raw)
    %{st | word: %{st.word | glob?: true}}
  end

  defp home(st) do
    st = add(st, "~")
    %{st | word: %{st.word | home?: true}}
  end

  defp branch(st, choices) do
    st = add(st, "")
    text = IO.iodata_to_binary(st.word.text)
    before = for start <- st.word.before, choice <- choices, do: start <> text <> choice

    if length(before) <= @most_words,
      do: %{st | word: %{st.word | before: before, text: [""]}},
      else: dynamic(st, "{")
  end

  defp sub(st, inner) do
    st = dynamic(st, "$(" <> inner <> ")")
    %{st | word: %{st.word | subs: st.word.subs ++ [inner]}}
  end

  # The 2 of "2>" names a file descriptor, not a word.
  defp drop_fd(%{word: %{before: [""], text: text, dynamic?: false, subs: []}} = st) do
    if IO.iodata_to_binary(text) =~ ~r/^\d+$/, do: %{st | word: nil}, else: end_word(st)
  end

  defp drop_fd(st), do: end_word(st)

  defp end_word(%{word: nil} = st), do: st

  # A shell drops an empty word that braces make, and then the words are others than here.
  defp end_word(%{word: w} = st) do
    text = IO.iodata_to_binary(w.text)
    texts = Enum.map(w.before, &named(&1 <> text, w.home?))
    dynamic? = w.dynamic? or (w.before != [""] and "" in texts)
    word = %{dynamic?: dynamic?, glob?: w.glob?, subs: w.subs}

    Enum.reduce(texts, %{st | word: nil}, &push(&2, {:word, Map.put(word, :text, &1)}))
  end

  # A quoted ~ is a folder of that name and not the home.
  defp named("~", false), do: "./~"
  defp named(<<"~", ?/, _::binary>> = text, false), do: "./" <> text
  defp named(text, _home?), do: text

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
