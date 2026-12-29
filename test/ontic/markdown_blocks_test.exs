defmodule Ontic.MarkdownBlocksTest do
  # The release-point scanner, with the cases t3code's
  # assistantStreaming.test.ts holds for its splitter.
  use ExUnit.Case, async: true

  @moduletag :web_threads

  alias Ontic.{MarkdownBlocks, PacedReply}

  # Ready and rest, found once over the whole text and again byte by byte,
  # which must agree.
  defp split(text) do
    whole = MarkdownBlocks.split(text)

    scan =
      text
      |> :binary.bin_to_list()
      |> Enum.reduce({MarkdownBlocks.new(), ""}, fn byte, {scan, seen} ->
        seen = seen <> <<byte>>
        {MarkdownBlocks.advance(scan, seen), seen}
      end)
      |> elem(0)

    at = MarkdownBlocks.ready(scan, text) || 0
    assert {binary_part(text, 0, at), binary_part(text, at, byte_size(text) - at)} == whole
    whole
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.release_points"
  test "a fence is never cut open, a list fence ends with its item, and an inline run is code" do
    assert split("Intro\n\n```ts\nx()\n\n") == {"Intro\n\n", "```ts\nx()\n\n"}
    assert split("```ts\nx()\n```\nrest") == {"```ts\nx()\n```\n", "rest"}

    assert split("```a``` is inline.\n\n```\ncode\n\nmore\n") ==
             {"```a``` is inline.\n\n", "```\ncode\n\nmore\n"}

    assert split("Intro\n\n- ```ts\n  x()\n\n  y()") == {"Intro\n\n", "- ```ts\n  x()\n\n  y()"}

    assert split("Intro\n\n- ```ts\n  x()\n\n  ```\nrest") ==
             {"Intro\n\n- ```ts\n  x()\n\n  ```\n", "rest"}

    assert split("Intro\n\n1. ~~~ts\n   x()\n\n   y()") ==
             {"Intro\n\n", "1. ~~~ts\n   x()\n\n   y()"}

    assert split("Intro\n\n-\t```ts\n    x()\n\n\t```\nrest") ==
             {"Intro\n\n-\t```ts\n    x()\n\n\t```\n", "rest"}

    assert split("- ```\n  x\n```\n\nbody\n```\nafter") ==
             {"- ```\n  x\n```\n\nbody\n```\n", "after"}

    assert split("Intro\n\n    - ```\n    output\n\nAfter\n\n") ==
             {"Intro\n\n    - ```\n    output\n\nAfter\n\n", ""}
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.paced_hold_ceiling"
  test "long held text is cut at its last line, or its last space outside a fence, never off a title" do
    cut = fn text, from ->
      MarkdownBlocks.new() |> MarkdownBlocks.advance(text) |> MarkdownBlocks.line_cut(text, from)
    end

    assert cut.("The poller is up\nand the backlog", 0) == byte_size("The poller is up\n")
    assert cut.("The poller is up and the backlog", 0) == byte_size("The poller is up and the ")
    assert cut.("The poller", 4) == nil

    code = "```elixir\ndef poll do\n  backoff(attempt"
    assert cut.(code, 0) == byte_size("```elixir\ndef poll do\n")
    assert cut.(code, byte_size("```elixir\ndef poll do\n")) == nil

    assert cut.("## Results\nThe poller is up", 0) == nil

    assert cut.("## Results\nThe poller is up.\nThe backlog", 0) ==
             byte_size("## Results\nThe poller is up.\n")

    text = "Intro\n\n````markdown\n# access.spec.md\n"

    assert text
           |> then(&MarkdownBlocks.advance(MarkdownBlocks.new(), &1))
           |> MarkdownBlocks.fence_start() == 7
  end

  # The text up to its last whole sentence, the same read whole and byte by byte.
  defp sentence(text) do
    cut = fn scan -> MarkdownBlocks.sentence(scan) || 0 end
    whole = MarkdownBlocks.new() |> MarkdownBlocks.advance(text) |> cut.()

    bytes =
      Enum.reduce(1..byte_size(text), MarkdownBlocks.new(), fn n, scan ->
        MarkdownBlocks.advance(scan, binary_part(text, 0, n))
      end)

    assert cut.(bytes) == whole, "read byte by byte it ends elsewhere: #{inspect(text)}"
    binary_part(text, 0, whole)
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.sentence_ends"
  test "a sentence ends at its mark once the next word begins, and nowhere else" do
    assert sentence("It ran late. Nothing was lost") == "It ran late. "
    assert sentence("Did it? Yes! It took 3.5 min") == "Did it? Yes! "
    assert sentence("The bank said \"no.\" Then it closed") == "The bank said \"no.\" "
    assert sentence("**It failed.** We go on") == "**It failed.** "

    assert sentence("Read [the plan](https://a.example/b.c?d=1). Then go") ==
             "Read [the plan](https://a.example/b.c?d=1). "

    assert sentence("行は入りました。明日は") == "行は入りました。"

    for open <- [
          "It ran late.",
          "It ran late. ",
          "It took 3.5 minutes and",
          "Three things, e.g. the lock",
          "Dr. Berg wrote",
          "Am 3. Mai kam",
          "z. B. Zucker",
          "Look at lib/a.ex for",
          "See `a. B` and",
          "See `a. B",
          "**Not yet. It goes on",
          "Read [the plan. It",
          "It ended. mix test runs",
          "- An item. It goes on",
          "| a. B | c. D",
          "# A title. Its end"
        ],
        do: assert(sentence(open) == "", open)

    # A code block or a table ends the text before it.
    assert sentence("The rule\n```ex\na. B\n") == "The rule\n"
    assert sentence("The days:\n| a | b |\n") == "The days:\n"
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.paced_hold_ceiling"
  test "long held prose is cut at a sentence of its item, then a clause, then a word" do
    late = &(MarkdownBlocks.new() |> MarkdownBlocks.advance(&1) |> MarkdownBlocks.late(0))
    assert late.("- An item. It goes on, and on") == byte_size("- An item. ")
    assert late.("It goes on, and on and") == byte_size("It goes on, ")
    assert late.("It goes on and on") == byte_size("It goes on and ")
    assert late.("See `mix test --only this") == byte_size("See ")
    assert late.("## Results") == nil
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.release_points"
  test "the scan reads each byte once: 100k characters cost under 20 times 10k" do
    reply = PacedReply.text()
    small = reply |> String.duplicate(2) |> binary_part(0, 10_000)
    large = reply |> String.duplicate(10) |> binary_part(0, 100_000)

    assert work(large) < 20 * work(small)

    # A long fence still open is read line by line, never from its start.
    fence = "Intro\n\n```ts\n" <> String.duplicate("const value = 1;\n", 6_000)
    assert work(fence) < 20 * work(binary_part(fence, 0, div(byte_size(fence), 10)))
  end

  # The reductions the scan spends over `text` in 24-byte deltas, asking
  # for the release point after each.
  defp work(text) do
    {:reductions, before} = Process.info(self(), :reductions)

    Enum.reduce(PacedReply.deltas(text), {MarkdownBlocks.new(), ""}, fn delta, {scan, seen} ->
      seen = seen <> delta
      scan = MarkdownBlocks.advance(scan, seen)
      _ = MarkdownBlocks.ready(scan, seen)
      _ = MarkdownBlocks.sentence(scan)
      {scan, seen}
    end)

    {:reductions, now} = Process.info(self(), :reductions)
    now - before
  end
end
