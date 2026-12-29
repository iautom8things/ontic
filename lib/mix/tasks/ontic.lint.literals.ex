defmodule Mix.Tasks.Ontic.Lint.Literals do
  @shortdoc "Refuses literal colors and Tailwind bracket values"
  @moduledoc """
  Every color and size on a page reads a look token (ontic.look), so a look
  change needs no deploy. This task refuses, naming the file and line:

    * a hex color
    * a CSS color function: rgb, rgba, hsl, hsla, hwb, lab, lch, oklab, oklch
    * a Tailwind bracket value, either a utility whose value sits in square
      brackets or an arbitrary property written whole in square brackets,
      except the lengths j-ontic keeps: 1px hairlines and the 1.5px, 2px and
      3px ring widths and optical gaps

  A bracket that names a variant, such as `data-[state=open]:`,
  `aria-[current=page]:` or the named group `group-data-[active]/item:`,
  holds no value and passes.

  It also refuses a literal gap in a thread (prose_literal_gap,
  docs/design/STYLE.md, Threads and prose), so the rhythm stays in the
  gap-* look tokens: in CSS, a margin (margin, margin-top, margin-bottom
  or margin-block), gap or row-gap in a rule whose selector names
  `.md-prose` or `#entries`, unless each of its values is 0, auto or
  reads a `--o-gap-` token; in markup, a vertical margin utility (m-,
  mt-, mb-, my- or space-y-, with any variant) on a tag that carries
  `data-entry`, unless it reads a `--o-gap-` token. Sideways margins and
  the gaps inside a row are the row's own and pass.

  It also refuses a CSS rule with `:has()` that any element could match
  (has_any_element), in a nested rule and a `@custom-variant` too. One such
  rule makes Chromium restyle a large part of the page whenever an element
  comes or goes. Two parts of the rule name a class, an id, an attribute or a
  tag, and not inside `:is()` or `:where()`: the one that carries `:has()`,
  which is not `html`, `body` or a bare `:root` either, and the last one.
  `mix ontic.lint.controls` refuses Tailwind's `group-has-*`, which has the
  same fault. A `:has(~ ...)` is refused too (has_later_siblings): WebKit then
  looks along all later siblings each time one of them comes or goes.

  It also counts the Postgres-only SQL each lib file holds against
  test/lint/postgres_sql.txt, one "COUNT PATH" a line. More than the listed
  count is refused, and so is less until the line says so, which keeps the
  counts falling. It counts raw `query` calls on a repo, `Ecto.UUID` dumps and
  loads, `Postgrex.Error`, `like`, `ilike`, a `distinct` that names fields, and
  each `fragment` whose text only Postgres reads as meant. `Ontic.Repo.Dialect`
  is where such SQL belongs, so it is not counted.

  It reads lib/**/*.ex, lib/**/*.heex and assets/css/**/*.css. priv/look/ holds
  the token seed and is never read, and the safe-scope file,
  assets/css/safe.css, is skipped.

      mix ontic.lint.literals [--root DIR]

  DIR must exist, and the task takes no other argument.

  `mix precommit` runs this task.
  """
  use Mix.Task

  @globs ["lib/**/*.ex", "lib/**/*.heex", "assets/css/**/*.css"]
  @safe_scope "assets/css/safe.css"
  @allowed_lengths ~w(1px 1.5px 2px 3px)

  @hex ~r/(?<![&\w#])#(?:[0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{3,4})(?![\w-])/
  @color_function ~r/\b(?:rgba?|hsla?|hwb|lab|lch|oklab|oklch)\(/i
  # A bracket followed by ":", or by a group or peer name and ":", is a
  # variant, not a value.
  @bracket ~r/(?<![\w-])(?:[\w-]+:)*-?[a-z][\w-]*-\[([^\]\s]+)\](?!:|\/[\w-]+:)/
  @arbitrary_property ~r/(?<![\w-])\[[a-z0-9-]+:([^\]\s]+)\](?!:)/

  @impl Mix.Task
  def run(args) do
    root =
      case OptionParser.parse!(args, strict: [root: :string]) do
        {opts, []} ->
          Keyword.get(opts, :root, File.cwd!())

        {_opts, rest} ->
          Mix.raise(
            "ontic.lint.literals takes no paths, got: #{Enum.join(rest, " ")}; use --root DIR"
          )
      end

    File.dir?(root) || Mix.raise("ontic.lint.literals: no such directory: #{root}")

    files =
      @globs
      |> Enum.flat_map(&Path.wildcard(Path.join(root, &1)))
      |> Enum.map(&Path.relative_to(&1, root))
      |> Enum.reject(&(&1 == @safe_scope))
      |> Enum.sort()

    check_postgres_sql!(root, files)

    case Enum.flat_map(files, &file_findings(&1, root)) do
      [] ->
        Mix.shell().info(
          "ontic.lint.literals: #{length(files)} files, no literal colors or bracket values, and every thread gap reads a gap token"
        )

      found ->
        Mix.raise("""
        ontic.lint.literals found #{length(found)} literal(s) outside the look tokens:
        #{Enum.map_join(found, "\n", &("  " <> &1))}

        Use a --o- token class instead.
        """)
    end
  end

  defp read(root, file), do: root |> Path.join(file) |> File.read!()

  defp file_findings(file, root) do
    text = read(root, file)
    findings(root, file) ++ gap_findings(file, text) ++ has_findings(file, text)
  end

  defp findings(root, file) do
    root
    |> read(file)
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {text, line} ->
      Enum.map(line_findings(text), &"#{file}:#{line}: #{&1}")
    end)
  end

  defp line_findings(text) do
    brackets =
      for pattern <- [@bracket, @arbitrary_property],
          [match, value] <- Regex.scan(pattern, text),
          value not in @allowed_lengths,
          do: "bracket value #{match}"

    hexes = for [match] <- Regex.scan(@hex, text), do: "hex color #{match}"
    functions = for [match] <- Regex.scan(@color_function, text), do: "color function #{match}"

    brackets ++ hexes ++ functions
  end

  ## prose_literal_gap

  @vertical ~w(margin margin-top margin-bottom margin-block margin-block-start margin-block-end gap row-gap)
  @entry_margin ~r/(?<![\w-])(-?(?:m[tby]?|space-y)-(?!\(--o-gap-)[^\s"'\]\}]+)/

  defp gap_findings(file, text) do
    lines =
      if String.ends_with?(file, ".css"),
        do: css_gaps(text),
        else: entry_gaps(text)

    for {line, what} <- lines, do: "#{file}:#{line}: prose_literal_gap #{what}"
  end

  # Each innermost rule block, comments blanked so offsets keep their lines.
  defp css_gaps(text) do
    text = blank_comments(text)

    for [_, {s_start, s_len}, {b_start, b_len}] <-
          Regex.scan(~r/([^{}]+)\{([^{}]*)\}/, text, return: :index),
        selector = text |> binary_part(s_start, s_len) |> String.trim(),
        String.contains?(selector, [".md-prose", "#entries"]),
        [{d_start, _}, {p_start, p_len}, {v_start, v_len}] <-
          Regex.scan(~r/([a-z-]+)\s*:\s*([^;]+)/, binary_part(text, b_start, b_len),
            return: :index
          ),
        prop = binary_part(text, b_start + p_start, p_len),
        prop in @vertical,
        value = text |> binary_part(b_start + v_start, v_len) |> String.trim(),
        not gap_value?(value) do
      {line_at(text, b_start + d_start), "#{prop}: #{value} in #{selector}"}
    end
  end

  defp blank_comments(text),
    do: Regex.replace(~r{/\*.*?\*/}s, text, fn c -> String.replace(c, ~r/[^\n]/, " ") end)

  defp gap_value?(value) do
    value
    |> String.split(~r/\s+(?![^(]*\))/, trim: true)
    |> Enum.all?(&(&1 in ["0", "auto"] or String.contains?(&1, "--o-gap-")))
  end

  # The tags that carry data-entry, each from its < to the > that closes
  # it outside a HEEx expression.
  defp entry_gaps(text) do
    for {at, _} <- Regex.scan(~r/data-entry=/, text, return: :index) |> Enum.map(&hd/1),
        tag = entry_tag(text, at),
        [utility] <- Regex.scan(@entry_margin, tag, capture: :all_but_first) do
      {line_at(text, at), "#{utility} on a thread entry"}
    end
  end

  defp entry_tag(text, at) do
    open = text |> binary_part(0, at) |> :binary.matches("<") |> List.last() |> elem(0)
    rest = binary_part(text, open, byte_size(text) - open)
    binary_part(rest, 0, tag_end(rest, 0, 0))
  end

  defp tag_end(<<">", _::binary>>, i, 0), do: i + 1
  defp tag_end(<<"{", rest::binary>>, i, depth), do: tag_end(rest, i + 1, depth + 1)
  defp tag_end(<<"}", rest::binary>>, i, depth), do: tag_end(rest, i + 1, max(depth - 1, 0))
  defp tag_end(<<_, rest::binary>>, i, depth), do: tag_end(rest, i + 1, depth)
  defp tag_end(<<>>, i, _depth), do: i

  defp line_at(text, offset),
    do: text |> binary_part(0, offset) |> :binary.matches("\n") |> length() |> Kernel.+(1)

  ## has_any_element

  defp has_findings(file, text) do
    if String.ends_with?(file, ".css") do
      for {line, selector} <- selectors(blank_comments(text)),
          String.contains?(selector, ":has("),
          fault = has_fault(selector),
          do: "#{file}:#{line}: #{fault}"
    else
      []
    end
  end

  defp has_fault(selector) do
    cond do
      any_element?(selector) ->
        "has_any_element #{selector} (name both ends, as .card:has(:checked) .card-mark does)"

      selector =~ ~r/:has\((?:[^{}]*,)?\s*[~]/ ->
        "has_later_siblings #{selector} (let the element say it, as .card[data-open] does)"

      true ->
        nil
    end
  end

  # Each selector with its line, a nested one with the rules around it in place of &.
  defp selectors(css) do
    {found, _open} =
      ~r/([^{};]*)([{};])/
      |> Regex.scan(css, return: :index)
      |> Enum.flat_map_reduce([[""]], fn [_, {at, size}, {stop, 1}], [around | outer] = open ->
        head = binary_part(css, at, size)
        line = line_at(css, at + size - byte_size(String.trim_leading(head)))
        head = String.trim(head)
        own = rule(head, around)

        case binary_part(css, stop, 1) do
          "{" -> {Enum.map(own, &{line, &1}), [own | open]}
          "}" -> {[], outer}
          ";" -> {if(variant?(head), do: Enum.map(own, &{line, &1}), else: []), open}
        end
      end)

    found
  end

  defp variant?(head), do: String.starts_with?(head, "@custom-variant")

  # A utility and a variant stand for the class they make.
  defp rule("@utility " <> name, _around), do: ["." <> name]

  defp rule("@custom-variant " <> variant, _around) do
    case Regex.run(~r/^\S+\s*\((.*)\)$/s, variant) do
      [_, selectors] -> rule(selectors, [".variant"])
      nil -> [".variant"]
    end
  end

  defp rule("@" <> _at_rule, around), do: around

  defp rule(head, around) do
    for parent <- around, selector <- split(head, [","]) do
      cond do
        String.contains?(selector, "&") -> String.replace(selector, "&", parent)
        parent == "" -> selector
        true -> parent <> " " <> selector
      end
    end
  end

  defp any_element?(selector) do
    parts = split(selector, [" ", "\n", ">", "+", "~"])
    carriers = Enum.filter(parts, &String.contains?(&1, ":has("))

    Enum.any?([List.last(parts) | carriers], &(bare(&1) =~ ~r/^(?:html|body|\*)?$/))
  end

  # What is left without :has(), :is(), :not() and every other pseudo-class.
  defp bare(compound) do
    case Regex.replace(~r/::?[\w-]+(?:\([^()]*\))?/, compound, "") do
      ^compound -> compound
      shorter -> bare(shorter)
    end
  end

  # Splits at each of `at` that stands in no bracket.
  defp split(text, at) do
    {parts, last, _depth} =
      text
      |> String.graphemes()
      |> Enum.reduce({[], "", 0}, fn char, {parts, part, depth} ->
        cond do
          depth == 0 and char in at -> {[part | parts], "", 0}
          char in ["(", "["] -> {parts, part <> char, depth + 1}
          char in [")", "]"] -> {parts, part <> char, depth - 1}
          true -> {parts, part <> char, depth}
        end
      end)

    [last | parts] |> Enum.reverse() |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  ## Postgres-only SQL

  @sql_counts "test/lint/postgres_sql.txt"
  # MergeRejection dumps two ids only to compare them in memory.
  @uncounted ~w(lib/ontic/repo/dialect.ex lib/mix/tasks/ontic.lint.literals.ex
                lib/ontic/ontology/merge_rejection.ex)
  # Casts, arrays, jsonb functions and operators, aggregates, regex, search, date
  # and clock functions, and LIKE, whose letter case and escapes differ.
  @postgres_sql ~r/::|\b(?:ANY|ALL|ARRAY|UNNEST|LEFT|GREATEST|LEAST|BOOL_AND|BOOL_OR|STRING_AGG|ARRAY_AGG|TIMEZONE|CLOCK_TIMESTAMP|CURRENT_SETTING|WORD_SIMILARITY|SIMILARITY|TO_TSVECTOR|DATE_TRUNC|TO_CHAR|REGEXP_\w+|NOW)\s*[(\[]|\bINTERVAL\b|\bjsonb_|\]\)?\s*->|\)\[\d|&&|@>|<%|\? % \?|~\*|~\s*['?$]|\) - '|\? - '|\bI?LIKE\b|\bLATERAL\b|\bDISTINCT ON\b/i

  defp check_postgres_sql!(root, files) do
    allowed = sql_counts(Path.join(root, @sql_counts))

    found =
      for file <- files,
          Path.extname(file) == ".ex",
          file not in @uncounted,
          count = root |> read(file) |> postgres_sql(),
          count > 0,
          into: %{},
          do: {file, count}

    wrong =
      for file <- Enum.uniq(Map.keys(allowed) ++ Map.keys(found)) |> Enum.sort(),
          {has, may} = {Map.get(found, file, 0), Map.get(allowed, file, 0)},
          has != may do
        if has > may,
          do: "#{file} holds #{has} Postgres-only SQL sites, #{may} allowed",
          else: "#{file} is down to #{has} Postgres-only SQL sites, so lower its #{may}"
      end

    if wrong != [] do
      Mix.raise("""
      ontic.lint.literals: the counts in #{@sql_counts} may only fall:
      #{Enum.map_join(wrong, "\n", &("  " <> &1))}

      Use plain Ecto, or Ontic.Repo.Dialect where no shared SQL exists.
      """)
    end
  end

  defp sql_counts(path) do
    if File.exists?(path) do
      for line <- path |> File.read!() |> String.split("\n", trim: true), into: %{} do
        [count, file] = String.split(line)
        {file, String.to_integer(count)}
      end
    else
      %{}
    end
  end

  defp postgres_sql(text) do
    if text =~ ~r/fragment|query|UUID\.(?:dump|load)|Postgrex|like|distinct/ do
      case Code.string_to_quoted(text) do
        {:ok, ast} -> count_sites(ast)
        {:error, _reason} -> 0
      end
    else
      0
    end
  end

  defp count_sites(ast) do
    attributes =
      for {:@, _, [{name, _, [sql]}]} when is_binary(sql) <- Macro.prewalker(ast),
          into: %{},
          do: {name, sql}

    Enum.count(Macro.prewalker(ast), &postgres_site?(&1, attributes))
  end

  defp postgres_site?({:fragment, _, [{:@, _, [{name, _, _}]} | _]}, attributes),
    do: Map.get(attributes, name, "::") =~ @postgres_sql

  defp postgres_site?({:fragment, _, [sql | _]}, _), do: is_binary(sql) and sql =~ @postgres_sql

  defp postgres_site?({{:., _, [{:__aliases__, _, names}, call]}, _, _}, _),
    do:
      (call in [:query, :query!] and List.last(names) in [:Repo, :SQL]) or
        (call in [:dump, :dump!, :load, :load!] and List.last(names) == :UUID)

  # A repo passed as an argument, as Ecto.Migrator.with_repo/2 does.
  defp postgres_site?({{:., _, [{:repo, _, context}, call]}, _, _}, _) when is_atom(context),
    do: call in [:query, :query!]

  defp postgres_site?({call, _, [{:<<>>, _, _} | _]}, _) when call in [:query, :query!], do: true
  defp postgres_site?({call, _, [sql | _]}, _) when call in [:query, :query!], do: is_binary(sql)
  defp postgres_site?({call, _, [_, _]}, _) when call in [:like, :ilike], do: true
  defp postgres_site?({:__aliases__, _, [:Postgrex, :Error]}, _), do: true
  defp postgres_site?({:distinct, value}, _), do: not is_boolean(value)

  defp postgres_site?({:distinct, _, [_ | _] = args}, _),
    do: not is_boolean(List.last(args))

  defp postgres_site?(_node, _), do: false
end
