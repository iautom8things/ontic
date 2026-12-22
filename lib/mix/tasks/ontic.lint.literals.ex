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

    case Enum.flat_map(files, &(findings(root, &1) ++ gap_findings(&1, read(root, &1)))) do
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
    text = Regex.replace(~r{/\*.*?\*/}s, text, fn c -> String.replace(c, ~r/[^\n]/, " ") end)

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
end
