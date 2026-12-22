defmodule Mix.Tasks.Ontic.Lint.Copy do
  @shortdoc "Refuses copy that explains how Ontic is built"
  @moduledoc """
  The copy lint of docs/design/STYLE.md (Copy): text a person reads says
  what they can do or what happened, never how Ontic is built. Each rule
  names a pattern, the files allowed to hold it and what to write instead.
  A finding fails the run, naming the file, the line and the rule.

  It reads what renders: in lib/ontic_web, the strings and, inside ~H, the
  text between tags and the values of aria-label, title, placeholder, alt,
  label and prompt; and the strings of the lib/ontic modules whose words
  reach a screen. Docs, comments, HEEx comments, scripts and class names are
  not copy.

      mix ontic.lint.copy [--root DIR] [--only RULE]...

  --only runs the named rules. DIR must exist.

  A string with no space is a key or a name, not a sentence, so the
  internal_names rule passes it. Log lines, raises and attr docs are not
  copy, and neither is text written for an agent: a `# copy: agent` comment
  on the line above (or on its own line) says so.

  test/lint/copy_lint_test.exs runs this task over the repo, so CI runs it.
  """
  use Mix.Task

  @globs ["lib/ontic_web/**/*.ex", "lib/ontic_web/**/*.heex"]

  # The lib/ontic modules whose strings render on a screen.
  @modules ~w(
    lib/ontic/activity.ex lib/ontic/agents.ex lib/ontic/archive.ex lib/ontic/attention.ex
    lib/ontic/backfill.ex lib/ontic/backfill/digest.ex lib/ontic/backfill/work.ex lib/ontic/bw.ex
    lib/ontic/domains.ex lib/ontic/evals.ex lib/ontic/harness/acp/canary.ex lib/ontic/holds.ex
    lib/ontic/holds/draft.ex lib/ontic/holds/sender.ex
    lib/ontic/jobs/protocol_canary.ex lib/ontic/look.ex lib/ontic/mcpd/poller.ex
    lib/ontic/ontology.ex lib/ontic/pending.ex lib/ontic/projects.ex lib/ontic/repos.ex
    lib/ontic/runtime.ex
    lib/ontic/runtime/session.ex lib/ontic/runtime/session/core.ex lib/ontic/workers.ex
    lib/ontic/workers/tickets.ex
  )

  # The tool namespaces an agent calls, as in look.set_tokens.
  @tools ~w(agents archive bw conversations helpers logs look ontic ontology outbox projects sources status watches workers)

  # Each rule: an id, a pattern over the text a person reads (or :description
  # for the page head's slot), the files allowed to hold it, what to write
  # instead, and a bad and a good example the lint test runs.
  @rules [
    %{
      id: :static_description,
      pattern: :description,
      allowed: [],
      fix:
        "a page title stands alone: delete the description, or keep only live facts about what is on screen",
      bad:
        ~s|<.page_head><:description>A small record of every session.</:description></.page_head>|,
      good:
        ~s|<.page_head><:description>Imported {day(@at)}. Read only.</:description></.page_head>|
    },
    %{
      id: :em_dash,
      pattern: ~r/\x{2014}| -- /u,
      allowed: [],
      fix: "use a period or a comma",
      bad: ~s|put_flash(socket, :info, "Saved — undo it from History.")|,
      good: ~s|put_flash(socket, :info, "Saved. Undo it from History.")|
    },
    %{
      id: :ai_vocabulary,
      pattern:
        ~r/\b(?:additionally|crucial(?:ly)?|delv(?:e|es|ing)|enhanc\w*|foster(?:s|ing)?|leverag\w*|pivotal|showcas\w*|underscor(?:e|es|ed|ing)|utili[sz]\w*|facilitat\w*|serves as|boasts?|substrates?|primitives?|vectors?|(?:this|that) surface)\b/i,
      allowed: [],
      fix: "use the plain word",
      bad: ~s|assign(socket, note: "Agents leverage the look to enhance every page.")|,
      good: ~s|assign(socket, note: "Agents change the look, and every open page follows.")|
    },
    %{
      id: :internal_names,
      pattern:
        Regex.compile!(
          "\\btokens\\.json\\b|\\b(?:#{Enum.join(@tools, "|")})\\.[a-z][a-z_]*\\b|POST /|" <>
            "\\b[\\w-]+\\.(?:exs|ex|json)\\b|\\bOntic(?:Web)?\\.[A-Z]"
        ),
      allowed: [],
      fix: "say what they can do or what happened, not a file, tool, route or module name",
      bad:
        ~s|put_flash(socket, :info, "From POST /ops/look, read by look.set_tokens from tokens.json.")|,
      good: ~s|put_flash(socket, :info, "Ops changed the look.")|
    },
    %{
      id: :colon_reveal,
      pattern: ~r/\b(?:is data|is an? [a-z]+):/i,
      allowed: [],
      fix: "say what it is for in a plain sentence, with no reveal after a colon",
      bad: ~s|put_flash(socket, :info, "Each agent is a definition: instructions and tools.")|,
      good: ~s|put_flash(socket, :info, "Instructions and tools for each agent.")|
    },
    # Only Stamp formats a 12-hour time (STYLE.md, Copy).
    %{
      id: :am_pm,
      pattern: ~r/\b\d{1,2}:\d{2}\s?(?:[AaPp]\.?[Mm]\.?)(?![\w.])/,
      allowed: [],
      fix: "format the time with Ontic.Stamp so it follows the device clock",
      bad: ~s|put_flash(socket, :info, "No alerts from 10:00 PM to 7:00 AM.")|,
      good: ~s|put_flash(socket, :info, "No alerts from 22:00 to 07:00.")|
    },
    # A label says the word, not the abbreviation (STYLE.md, Copy). A
    # window's short name alone, as on a gauge or a segment, is no sentence.
    %{
      id: :jargon,
      pattern: ~r/\bX-?High\b|\b\d+d (?=[a-z])/,
      allowed: [],
      fix: "write the word: Extra high, not XHigh; 30 days, not 30d",
      bad: ~s|assign(socket, line: "Runs at XHigh, with 30d left.")|,
      good: ~s|assign(socket, line: "Runs at Extra high, with 30 days left.")|
    },
    # A quota reads as a gauge, never a sentence (STYLE.md, Copy).
    %{
      id: :quota_prose,
      pattern: ~r/\bof its (?:weekly|5[ -]hour|daily) limit\b|\bResets on /i,
      allowed: [],
      fix:
        "show the window as <.quota_meter>: the share used, the window and the reset stamp, not a sentence",
      bad:
        ~s|assign(socket, line: "work is at 81% of its weekly limit. Resets on Tue at 21:00.")|,
      good: ~s|assign(socket, line: "81% 7d")|
    }
  ]

  @text_attrs ~w(aria-label title placeholder alt label prompt)

  # A log line, a raise or an attr doc, and one that runs on to the next line.
  @not_copy ~r/\bLogger\.|\braise\b|CompileError|\bdoc:\s*"/
  @runs_on ~r/(?:(?:\bLogger\.|\braise\b|CompileError).*(?:\(|,|<>)|\bdoc:)\s*$/

  # A line whose statement runs on to the next one.
  @opens ~r/(?:=|\(|,|<>|\[|\{)\s*$/

  @doc "Every rule, in the order the lint runs them."
  def rules, do: @rules

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: [root: :string, only: :keep])

    rest == [] ||
      Mix.raise("ontic.lint.copy takes no paths, got: #{Enum.join(rest, " ")}; use --root DIR")

    root = Keyword.get(opts, :root, File.cwd!())
    File.dir?(root) || Mix.raise("ontic.lint.copy: no such directory: #{root}")
    rules = selected(opts)

    files =
      @globs
      |> Enum.flat_map(&Path.wildcard(Path.join(root, &1)))
      |> Enum.concat(for m <- @modules, File.regular?(Path.join(root, m)), do: Path.join(root, m))
      |> Enum.map(&Path.relative_to(&1, root))
      |> Enum.uniq()
      |> Enum.sort()

    case for(file <- files, finding <- findings(root, file, rules), do: finding) do
      [] ->
        Mix.shell().info(
          "ontic.lint.copy: #{length(files)} files checked by " <>
            "#{Enum.map_join(rules, ", ", & &1.id)}: the copy is plain"
        )

      found ->
        Mix.raise("""
        ontic.lint.copy found #{length(found)} line(s) of copy to rewrite:
        #{Enum.map_join(found, "\n", &("  " <> &1))}

        docs/design/STYLE.md (Copy) says what to write instead.
        """)
    end
  end

  defp selected(opts) do
    case Keyword.get_values(opts, :only) do
      [] -> @rules
      names -> Enum.map(names, &rule!/1)
    end
  end

  defp rule!(name) do
    Enum.find(@rules, &(Atom.to_string(&1.id) == name)) ||
      Mix.raise(
        "ontic.lint.copy: no rule named #{name}; the rules are " <>
          Enum.map_join(@rules, ", ", & &1.id)
      )
  end

  defp findings(root, file, rules) do
    source = root |> Path.join(file) |> File.read!() |> blank_docs()
    index = line_index(source)
    texts = if Path.extname(file) == ".heex", do: heex_texts(source), else: texts(source)

    for rule <- rules,
        file not in rule.allowed,
        line <- hits(rule, source, texts, index),
        uniq: true do
      "#{file}:#{line}: #{rule.id}: #{rule.fix}"
    end
  end

  defp hits(%{pattern: :description}, source, _texts, index) do
    for [{start, _}, {body_at, body_length}] <-
          Regex.scan(~r/<:description\b[^>]*>(.*?)<\/:description>/s, source, return: :index),
        body = binary_part(source, body_at, body_length),
        not String.contains?(body, ["{", "<%"]),
        do: line_at(index, start)
  end

  defp hits(%{id: id, pattern: pattern}, _source, texts, index) do
    for {opened, offset, text} <- texts,
        id != :internal_names or String.contains?(text, " "),
        copy?(index, line_at(index, opened)),
        [{at, _length} | _] <- Regex.scan(pattern, text, return: :index),
        do: line_at(index, offset + at)
  end

  # What is not copy: a string with no space is a key, a ref or a module
  # name, not a sentence; a string on a log line, a raise or an attr doc, or
  # on the line after one that the call runs on from (an open paren, a
  # trailing comma or <>, or doc:); and a string written for an agent,
  # marked "copy: agent" on its line or above the statement it opens in (the
  # line above, or the one above that when the line above runs on, as in
  # "text =" over a long string). A log line that closes never exempts the
  # line under it, and line 1 has no line above.
  defp copy?(%{lines: lines}, n) do
    here = elem(lines, n - 1)
    above = line_above(lines, n)
    statement = if Regex.match?(@opens, above), do: line_above(lines, n - 1), else: ""

    not (String.contains?(Enum.join([here, above, statement], "\n"), "copy: agent") or
           Regex.match?(@not_copy, here) or
           Regex.match?(@runs_on, above))
  end

  defp line_above(_lines, n) when n <= 1, do: ""
  defp line_above(lines, n), do: elem(lines, n - 2)

  defp line_index(source) do
    lines = String.split(source, "\n")

    {ends, _} =
      Enum.map_reduce(lines, 0, fn line, start ->
        last = start + byte_size(line)
        {last, last + 1}
      end)

    %{lines: List.to_tuple(lines), ends: List.to_tuple(ends)}
  end

  # A newline belongs to the line it ends. Find the first end at or after the byte offset.
  defp line_at(%{ends: ends}, offset), do: line_at(ends, offset, 0, tuple_size(ends) - 1)

  defp line_at(_ends, _offset, low, low), do: low + 1

  defp line_at(ends, offset, low, high) do
    mid = div(low + high, 2)

    if elem(ends, mid) < offset,
      do: line_at(ends, offset, mid + 1, high),
      else: line_at(ends, offset, low, mid)
  end

  # Docs are for whoever reads the code, so they never count as copy. Each
  # byte turns into a space, so every offset and line stays where it was.
  defp blank_docs(source) do
    Regex.replace(
      ~r/@(?:moduledoc|doc|shortdoc|typedoc)\s+(?:~[sS])?(?:"""[\s\S]*?"""|"(?:[^"\\]|\\.)*"|\([^)]*\))/,
      source,
      fn doc -> Regex.replace(~r/[^\n]/u, doc, &String.duplicate(" ", byte_size(&1))) end
    )
  end

  @doc """
  The text a person reads in `source`, as `{opened, offset, text}` spans,
  where opened is the offset its string opened at: Elixir
  strings outside comments (an interpolation is code, not text), and inside
  ~H the text between tags, the strings in its expressions and the values
  of #{Enum.join(@text_attrs, ", ")}. Comments, HEEx comments, EEx tags,
  scripts and styles are skipped.
  """
  def texts(source) do
    {acc, _rest, _pos} = code(source, 0, nil, [])

    for {from, to, opened} <- Enum.reverse(acc),
        to > from,
        do: {opened, from, binary_part(source, from, to - from)}
  end

  defp heex_texts(source) do
    {acc, _rest, _pos} = heex(source, 0, [])

    for {from, to, opened} <- Enum.reverse(acc),
        to > from,
        do: {opened, from, binary_part(source, from, to - from)}
  end

  @closers %{?( => ?), ?[ => ?], ?{ => ?}, ?< => ?>, ?/ => ?/, ?| => ?|, ?" => ?", ?' => ?'}

  # Elixir code until the end or, with a depth, the } that closes it.
  defp code(<<>>, pos, _depth, acc), do: {acc, <<>>, pos}

  defp code(<<?}, rest::binary>>, pos, 0, acc), do: {acc, rest, pos + 1}

  defp code(<<?}, rest::binary>>, pos, d, acc) when is_integer(d),
    do: code(rest, pos + 1, d - 1, acc)

  defp code(<<?{, rest::binary>>, pos, d, acc) when is_integer(d),
    do: code(rest, pos + 1, d + 1, acc)

  defp code(<<?#, _::binary>> = all, pos, d, acc) do
    skip = line_length(all)
    code(binary_part(all, skip, byte_size(all) - skip), pos + skip, d, acc)
  end

  defp code(<<"~H\"\"\"", rest::binary>>, pos, d, acc) do
    {acc, rest, pos} = heex(rest, pos + 5, acc)
    code(rest, pos, d, acc)
  end

  defp code(<<?~, s, open, rest::binary>>, pos, d, acc)
       when s in [?s, ?S] and is_map_key(@closers, open) do
    {acc, rest, pos} = string(rest, pos + 3, <<Map.fetch!(@closers, open)>>, acc)
    code(rest, pos, d, acc)
  end

  defp code(<<?~, s, rest::binary>> = all, pos, d, acc) when s in ?a..?z or s in ?A..?Z do
    case skip_sigil(rest) do
      {:ok, length} ->
        code(binary_part(all, length + 2, byte_size(all) - length - 2), pos + length + 2, d, acc)

      :error ->
        code(rest, pos + 2, d, acc)
    end
  end

  defp code(<<"\"\"\"", rest::binary>>, pos, d, acc) do
    {acc, rest, pos} = string(rest, pos + 3, "\"\"\"", acc)
    code(rest, pos, d, acc)
  end

  defp code(<<?", rest::binary>>, pos, d, acc) do
    {acc, rest, pos} = string(rest, pos + 1, "\"", acc)
    code(rest, pos, d, acc)
  end

  # A name, with its trailing ? or !, so valid?} never reads as a char.
  defp code(<<c, _::binary>> = all, pos, d, acc)
       when c in ?a..?z or c in ?A..?Z or c == ?_ or c == ?@ do
    length = name_length(all, 0)
    code(binary_part(all, length, byte_size(all) - length), pos + length, d, acc)
  end

  defp code(<<??, c::utf8, rest::binary>>, pos, d, acc),
    do: code(rest, pos + 1 + byte_size(<<c::utf8>>), d, acc)

  defp code(<<_c, rest::binary>>, pos, d, acc), do: code(rest, pos + 1, d, acc)

  defp name_length(<<c, rest::binary>>, n)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_ or (c == ?@ and n == 0),
       do: name_length(rest, n + 1)

  defp name_length(<<c, _::binary>>, n) when c in [??, ?!], do: n + 1
  defp name_length(_rest, n), do: n

  defp line_length(text) do
    case :binary.match(text, "\n") do
      {at, _} -> at
      :nomatch -> byte_size(text)
    end
  end

  # A string's text up to its closer, split around each interpolation. Each
  # span keeps where its string opened, so a mark above the string covers
  # every span of it.
  defp string(source, pos, closer, acc), do: string(source, pos, closer, {pos, pos}, acc)

  defp string(<<>>, pos, _closer, {opened, from}, acc),
    do: {[{from, pos, opened} | acc], <<>>, pos}

  defp string(<<?\\, c::utf8, rest::binary>>, pos, closer, at, acc),
    do: string(rest, pos + 1 + byte_size(<<c::utf8>>), closer, at, acc)

  defp string(<<"\#{", rest::binary>>, pos, closer, {opened, from}, acc) do
    {acc, rest, after_expr} = code(rest, pos + 2, 0, [{from, pos, opened} | acc])
    string(rest, after_expr, closer, {opened, after_expr}, acc)
  end

  defp string(source, pos, closer, {opened, from} = at, acc) do
    if String.starts_with?(source, closer) do
      size = byte_size(closer)
      rest = binary_part(source, size, byte_size(source) - size)
      {[{from, pos, opened} | acc], rest, pos + size}
    else
      <<_c, rest::binary>> = source
      string(rest, pos + 1, closer, at, acc)
    end
  end

  # HEEx up to its closing """.
  defp heex(<<>>, pos, acc), do: {acc, <<>>, pos}
  defp heex(<<"\"\"\"", rest::binary>>, pos, acc), do: {acc, rest, pos + 3}

  defp heex(<<"<%!--", _::binary>> = all, pos, acc), do: skip_to(all, pos, "--%>", acc)
  defp heex(<<"<%", _::binary>> = all, pos, acc), do: skip_to(all, pos, "%>", acc)
  defp heex(<<"<script", _::binary>> = all, pos, acc), do: skip_to(all, pos, "</script>", acc)
  defp heex(<<"<style", _::binary>> = all, pos, acc), do: skip_to(all, pos, "</style>", acc)

  defp heex(<<?{, rest::binary>>, pos, acc) do
    {acc, rest, pos} = code(rest, pos + 1, 0, acc)
    heex(rest, pos, acc)
  end

  defp heex(<<?<, c, _::binary>> = all, pos, acc)
       when c in ?a..?z or c in ?A..?Z or c in [?., ?:, ?/] do
    <<_lt, rest::binary>> = all
    {acc, rest, pos} = tag(rest, pos + 1, "", acc)
    heex(rest, pos, acc)
  end

  defp heex(source, pos, acc) do
    length = text_run(source, 0)

    if length == 0 do
      <<_c, rest::binary>> = source
      heex(rest, pos + 1, acc)
    else
      acc = [{pos, pos + length, pos} | acc]
      heex(binary_part(source, length, byte_size(source) - length), pos + length, acc)
    end
  end

  # The length of a text node: up to the next tag, expression or closer.
  defp text_run(<<>>, n), do: n
  defp text_run(<<?<, _::binary>>, n), do: n
  defp text_run(<<?{, _::binary>>, n), do: n
  defp text_run(<<"\"\"\"", _::binary>>, n), do: n
  defp text_run(<<_c, rest::binary>>, n), do: text_run(rest, n + 1)

  defp skip_to(source, pos, closer, acc) do
    case :binary.match(source, closer) do
      {at, size} ->
        skip = at + size
        heex(binary_part(source, skip, byte_size(source) - skip), pos + skip, acc)

      :nomatch ->
        {acc, <<>>, pos + byte_size(source)}
    end
  end

  # Inside a tag: an expression is code, a text attribute's value is text,
  # and every other value is skipped.
  defp tag(<<>>, pos, _name, acc), do: {acc, <<>>, pos}
  defp tag(<<?>, rest::binary>>, pos, _name, acc), do: {acc, rest, pos + 1}

  defp tag(<<?{, rest::binary>>, pos, _name, acc) do
    {acc, rest, pos} = code(rest, pos + 1, 0, acc)
    tag(rest, pos, "", acc)
  end

  defp tag(<<?=, ?", rest::binary>>, pos, name, acc) do
    {at, _} = :binary.match(rest, "\"")
    acc = if name in @text_attrs, do: [{pos + 2, pos + 2 + at, pos} | acc], else: acc
    tag(binary_part(rest, at + 1, byte_size(rest) - at - 1), pos + 2 + at + 1, "", acc)
  end

  defp tag(<<c, rest::binary>>, pos, name, acc)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?-, ?_, ?:, ?.],
       do: tag(rest, pos + 1, name <> <<c>>, acc)

  defp tag(<<_c, rest::binary>>, pos, _name, acc), do: tag(rest, pos + 1, "", acc)

  # The length of a sigil's name, body and modifiers after its ~ and first
  # letter, or :error when no delimiter follows.
  defp skip_sigil(rest) do
    name = prefix_length(rest, ?A, ?Z, 0)
    body = binary_part(rest, name, byte_size(rest) - name)

    with <<open, _::binary>> <- body,
         {:ok, close} <- Map.fetch(@closers, open),
         {:ok, length} <- sigil_body(body, open, close) do
      mods = binary_part(body, length, byte_size(body) - length)
      {:ok, name + length + prefix_length(mods, ?a, ?z, 0)}
    else
      _ -> :error
    end
  end

  defp prefix_length(<<c, rest::binary>>, first, last, n)
       when c >= first and c <= last,
       do: prefix_length(rest, first, last, n + 1)

  defp prefix_length(_rest, _first, _last, n), do: n

  defp sigil_body(<<?", ?", ?", rest::binary>>, ?", ?") do
    case :binary.match(rest, ~S(""")) do
      {at, _} -> {:ok, at + 6}
      :nomatch -> :error
    end
  end

  defp sigil_body(<<_open, rest::binary>>, _open_char, close), do: closing(rest, close, 1)

  defp closing(<<?\\, _, rest::binary>>, close, n), do: closing(rest, close, n + 2)
  defp closing(<<c, _::binary>>, close, n) when c == close, do: {:ok, n + 1}
  defp closing(<<_, rest::binary>>, close, n), do: closing(rest, close, n + 1)
  defp closing(<<>>, _close, _n), do: :error
end
