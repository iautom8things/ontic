defmodule Ontic.Composer do
  @moduledoc """
  What a thread's composer holds besides the text in its field: the chips
  above it (`Ontic.Composer.Chip`), and
  the Markdown they put in front of the message on send
  (ontic.web.threads.req.composer_chips).
  """

  alias Ontic.Composer.Chip

  @doc "Adds a chip once, preserving the order of the draft."
  @spec add([Chip.t()], Chip.t()) :: [Chip.t()]
  def add(chips, %Chip{id: id} = chip) do
    if Enum.any?(chips, &(&1.id == id)), do: chips, else: chips ++ [chip]
  end

  @doc "Drops the chip with `id`."
  @spec remove([Chip.t()], String.t()) :: [Chip.t()]
  def remove(chips, id), do: Enum.reject(chips, &(&1.id == id))

  @doc """
  The Markdown the chips put before the owner's text: each quote as a
  blockquote, under a link to its reference when it carries one, each
  diff line chip as its place and a diff fence, a terminal's output as its
  title and a console fence, separated by blank lines
  and followed by one. A file chip adds nothing here: its
  path reaches the harness through `Ontic.Harness.Command.text/1`.
  """
  @spec prefix([Chip.t()]) :: String.t()
  def prefix(chips) do
    case Enum.flat_map(chips, &block/1) do
      [] -> ""
      blocks -> Enum.join(blocks, "\n\n") <> "\n\n"
    end
  end

  @doc "`text` with the chips' Markdown before it."
  @spec compose([Chip.t()], String.t()) :: String.t()
  def compose(chips, text) do
    case {prefix(chips), String.trim(text)} do
      {"", _text} -> text
      {prefix, ""} -> String.trim_trailing(prefix)
      {prefix, _text} -> prefix <> text
    end
  end

  # Live and replayed prompts both arrive as text. Match only whole blocks
  # at the start and keep the original bytes for the disclosure.
  @picture ~S"(?:; the picture is (?:a fresh render(?: of the full page)?|the full page))?"
  @page ~r/\AThe "[^\n]+" page at `\/[^\s`]*` in Ontic \(\d+×\d+, (?:light|dark)#{@picture}\)\.(?=\n\n|\z)/u
  @place ~S|at `/[^\s`]*` in Ontic \(the "[^\n]+" page|
  @widget ~S'in the "[^\n]+" widget \(p\-[0-9a-f]{16}, (?:phone|desktop) width'
  @box ~S|; \d+×\d+ at -?\d+,-?\d+ in \d+×\d+|
  @source ~S"(?:, drawn by `[\w./-]+\.(?:ex|heex):\d+`)?"
  @said ~S|(?:, text "[^\n]*")?|
  @comment ~S|(?<comment>(?:\n>(?: [^\n]*)?)*)|
  @html ~S|(?:\n(?<ticks>`{3,}+)html\n(?s:.*?)\n\k<ticks>)?|
  @element ~r/\AOn `[^\n]+` (?:#{@place}|#{@widget}), (?:light|dark)#{@box}#{@picture}\)#{@source}#{@said}:#{@comment}#{@html}(?=\n\n|\z)/u

  @doc "Whether the text starts with a complete screenshot annotation."
  def annotation?(text), do: context_block(text) != nil

  @doc "Only a prompt sent with an image can carry folded screenshot details."
  def split_context(text, attachments) do
    if Enum.any?(attachments, &Ontic.Attachments.image?/1),
      do: split_context(text),
      else: {nil, text}
  end

  @doc "Returns the sent annotation prefix and the owner's visible comments and prose."
  @spec split_context(String.t()) :: {String.t() | nil, String.t()}
  def split_context(text), do: split_context(text, [], [])

  defp split_context(text, blocks, comments) do
    case context_block(text) do
      nil when blocks == [] ->
        {nil, text}

      nil ->
        {join_blocks(blocks), join_blocks([text | comments]) || ""}

      {block, comment} ->
        rest = binary_part(text, byte_size(block), byte_size(text) - byte_size(block))
        comments = if comment == "", do: comments, else: [comment | comments]
        split_context(String.replace_prefix(rest, "\n\n", ""), [block | blocks], comments)
    end
  end

  defp join_blocks([]), do: nil
  defp join_blocks(["" | blocks]), do: join_blocks(blocks)
  defp join_blocks(blocks), do: blocks |> Enum.reverse() |> Enum.join("\n\n")

  defp context_block("The \"" <> _ = text) do
    case Regex.run(@page, text) do
      [block] -> {block, ""}
      nil -> nil
    end
  end

  defp context_block("On `" <> _ = text) do
    case Regex.run(@element, text) do
      [block, comment | _] -> {block, String.replace_prefix(comment, "\n", "")}
      nil -> nil
    end
  end

  defp context_block(_text), do: nil

  # A quote that carries its reference names where it came from first, as
  # a link the agent and the owner can both follow.
  defp block(%Chip{kind: :quote, body: body, meta: %{ref: ref}} = chip),
    do: ["[#{link_text(chip.label)}](#{ref})\n" <> quote_lines(body)]

  defp block(%Chip{kind: :quote, body: body}), do: [quote_lines(body)]

  defp block(%Chip{kind: :diff_line, body: body, meta: meta}) do
    sha = if is_binary(meta.sha) and meta.sha != "", do: " at #{String.slice(meta.sha, 0, 12)}"
    side = if meta.side == :old, do: " (before the change)"
    fence = String.duplicate("`", max(3, longest_run(body) + 1))

    ["`#{Chip.range(meta)}`#{sha}#{side}:\n#{fence}diff\n#{body}\n#{fence}"]
  end

  # An element picked on one of Ontic's own pages: where it is, what it
  # said, its box in the viewport they had, the component that drew it when
  # dev names it, and the start of its markup. Their comment is the message.
  defp block(%Chip{kind: :element, meta: %{path: path} = meta} = chip) do
    %{rect: r, viewport: v} = meta
    said = if meta.text != "", do: ~s(, text "#{meta.text}")
    drawn = if meta[:source], do: ", drawn by `#{meta.source}`"
    html = if meta.html != "", do: "\n" <> fence(meta.html, "html")
    comment = if chip.body not in [nil, ""], do: "\n" <> quote_lines(chip.body)

    # copy: agent
    [
      "On `#{meta.selector}` at `#{path}` in Ontic (the \"#{link_text(chip.label)}\" page, #{meta.theme}; " <>
        "#{r.w}×#{r.h} at #{r.x},#{r.y} in #{v.w}×#{v.h}#{picture(meta)})#{drawn}#{said}:#{comment}#{html}"
    ]
  end

  defp block(%Chip{kind: :output, body: body, meta: %{lines: lines}} = chip) do
    title = chip.label |> String.split() |> Enum.join(" ")
    # copy: agent
    [~s(Output of the terminal "#{title}", last #{lines} lines:\n) <> fence(body, "console")]
  end

  defp block(%Chip{kind: :page, meta: meta} = chip) do
    %{viewport: v} = meta

    # copy: agent
    [
      "The \"#{link_text(chip.label)}\" page at `#{meta.path}` in Ontic (#{v.w}×#{v.h}, #{meta.theme}#{picture(meta)})."
    ]
  end

  # An element picked in a widget: where it is, what it said, its box at
  # the width and theme it showed, their comment, and the start of its markup.
  defp block(%Chip{kind: :element, body: body, meta: meta} = chip) do
    %{rect: r, viewport: v} = meta
    said = if meta.text != "", do: ~s(, text "#{meta.text}")
    html = if meta.html != "", do: "\n" <> fence(meta.html, "html")
    comment = if body not in [nil, ""], do: "\n" <> quote_lines(body)

    # copy: agent
    [
      "On `#{meta.selector}` in the \"#{link_text(chip.label)}\" widget (#{meta.part}, #{meta.width} width, #{meta.theme}; " <>
        "#{r.w}×#{r.h} at #{r.x},#{r.y} in #{v.w}×#{v.h})#{said}:#{comment}#{html}"
    ]
  end

  defp block(%Chip{}), do: []

  # What the snapshot beside the chip holds.
  # copy: agent
  defp picture(%{fresh: true, full: true}), do: "; the picture is a fresh render of the full page"
  defp picture(%{fresh: true}), do: "; the picture is a fresh render"
  defp picture(%{full: true}), do: "; the picture is the full page"
  defp picture(_meta), do: ""

  defp fence(body, lang) do
    ticks = String.duplicate("`", max(3, longest_run(body) + 1))
    "#{ticks}#{lang}\n#{body}\n#{ticks}"
  end

  defp quote_lines(body) do
    body
    |> String.split(~r/\R/)
    |> Enum.map_join("\n", fn
      "" -> ">"
      line -> "> " <> line
    end)
  end

  defp link_text(label), do: String.replace(label, ~r/[\[\]]/, "")

  defp longest_run(body) do
    ~r/`+/
    |> Regex.scan(body)
    |> Enum.map(fn [run] -> byte_size(run) end)
    |> Enum.max(fn -> 0 end)
  end
end
