defmodule Ontic.Lint.StyleLessonsTest do
  # The style guide stays honest (ontic.look.req.style_guide): each Lessons
  # entry in docs/design/LESSONS.md carries its five parts, and every repo
  # path its Check line names exists, so a guard cannot be deleted while its
  # lesson stays. AGENTS.md sends every agent to the guide first.
  use ExUnit.Case, async: true

  @moduletag :lint

  @style "docs/design/STYLE.md"
  @lessons "docs/design/LESSONS.md"
  @parts ["What went wrong", "Rule", "Component", "Check"]
  @path ~r/\b(?:lib|test|scripts|assets|docs|priv|config)\/[\w.\/-]*\w\.\w+/

  # Each problem with the Lessons log in a style guide's text.
  defp problems(text) do
    case String.split(text, ~r/^## Lessons log$/m, parts: 2) do
      [_head, log] ->
        entries =
          log
          |> String.split(~r/^## /m, parts: 2)
          |> hd()
          |> String.split(~r/^### /m)
          |> tl()

        if entries == [],
          do: ["the Lessons log has no entry"],
          else: Enum.flat_map(entries, &entry/1)

      _ ->
        ["no Lessons log"]
    end
  end

  defp entry(text) do
    [title | _] = String.split(text, "\n", parts: 2)

    dated =
      if Regex.match?(~r/\A\d{4}-\d{2}-\d{2}\. \S/, title), do: [], else: ["#{title}: no date"]

    parts =
      for part <- @parts,
          not Regex.match?(~r/^- #{part}: \S/m, text),
          do: "#{title}: no #{part} line"

    check = Regex.run(~r/^- Check: (.*)$/m, text, capture: :all_but_first) || [""]
    paths = @path |> Regex.scan(hd(check)) |> List.flatten()

    files =
      if paths == [],
        do: ["#{title}: its Check names no file"],
        else: for(p <- paths, not File.exists?(p), do: "#{title}: #{p} does not exist")

    dated ++ parts ++ files
  end

  @tag spec: "ontic.look.req.style_guide"
  test "every Lessons entry has its date and parts, every Check file exists, and AGENTS.md links the guide" do
    text = File.read!(@lessons)

    assert problems(text) == []
    assert length(String.split(text, ~r/^### \d{4}-/m)) - 1 >= 4

    section = "AGENTS.md" |> File.read!() |> String.split(~r/^## /m) |> Enum.at(1)
    assert section =~ ~r/\AUI\b/
    assert section =~ @style
    refute File.exists?("CLAUDE.md")
  end

  @tag spec: "ontic.look.req.style_guide"
  test "an entry whose check file is gone, or that names none, is a problem" do
    log = """
    ## Lessons log

    ### 2026-12-06. A guard that was deleted
    - What went wrong: a thing.
    - Rule: a rule.
    - Component: a component.
    - Check: test/lint/gone_test.exs.

    ### An entry with no date
    - What went wrong: a thing.
    - Rule: a rule.
    - Check: a screenshot review.
    """

    assert problems(log) == [
             "2026-12-06. A guard that was deleted: test/lint/gone_test.exs does not exist",
             "An entry with no date: no date",
             "An entry with no date: no Component line",
             "An entry with no date: its Check names no file"
           ]
  end
end
