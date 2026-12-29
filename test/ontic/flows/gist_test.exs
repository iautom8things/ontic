defmodule Ontic.Flows.GistTest do
  use ExUnit.Case, async: true

  @moduletag :workers

  alias Ontic.Flows.Gist

  @tag spec: "ontic.workers.req.flow_lines"
  test "takeaway/1 reads the first sentences that say something, without the markdown" do
    for {text, line} <- [
          {"Two login tests never run.", "Two login tests never run."},
          {"## Verdict\n\n**Summary:** Two of 14 tests never run. Both are in `session_test.exs`. A third.",
           "Two of 14 tests never run."},
          {"Here is my review:\n\n- The *token* check in [auth](https://a.test/x) is skipped.",
           "The token check in auth is skipped."},
          {"```json\n{\"a\": 1}\n```\nDone. All 12 checks pass.", "All 12 checks pass."},
          {"| a | b |\n|---|---|\n\nThe table is empty.", "The table is empty."},
          {"Look at snake_case_name, 2 * 3 * 4.", "Look at snake_case_name, 2 * 3 * 4."},
          {"Done.", "Done."},
          {"# Only a heading", "Only a heading"},
          {"```\nonly code\n```", nil},
          {"  \n", nil},
          {nil, nil}
        ] do
      assert Gist.takeaway(text) == line
    end
  end

  @tag spec: "ontic.workers.req.flow_lines"
  test "a character whose bytes hold a line break byte stays whole" do
    for text <- ["✅ All checks passed.", "Ångström is the unit.", "Å\u0085é is odd."] do
      assert String.valid?(Gist.takeaway(text))
      assert String.valid?(Gist.ask(text))
    end

    assert Gist.takeaway("✅ All checks passed.\nÅ next.") == "✅ All checks passed."
    assert Gist.ask("Ångström\r\n\r\nNext.") == "Ångström"
  end

  @tag spec: "ontic.workers.req.flow_lines"
  test "a second sentence never shows, whatever it starts with" do
    for rest <- [
          "CANARY next.",
          "canary next.",
          "\"CANARY\" next.",
          "✅ CANARY.",
          "\nCANARY.",
          "\n\nCANARY."
        ] do
      assert Gist.takeaway("The audit passed. " <> rest) == "The audit passed."
      assert Gist.takeaway("(The audit passed.) " <> rest) == "(The audit passed.)"
      assert Gist.ask("Audit it. " <> rest) == "Audit it."
    end

    assert Gist.takeaway("Skip some, e.g. the slow ones, in v1.2. Next.") ==
             "Skip some, e.g. the slow ones, in v1.2."
  end

  @tag spec: "ontic.workers.req.flow_lines"
  test "a long sentence is cut at a word, never mid-word" do
    line = Gist.takeaway(String.duplicate("harbor ", 200))
    assert String.length(line) <= 180
    assert line =~ ~r/harbor…$/
  end

  @tag spec: "ontic.workers.req.flow_lines"
  test "ask/1 reads what a prompt wants, past who the agent is told to be" do
    for {prompt, line} <- [
          {"You are a skeptic. Check the login release for missing tests. Then more.",
           "Check the login release for missing tests."},
          {"Role: writer\n\nDraft from {{steps.gather.output}}",
           "Draft from the earlier results"},
          {"Check these files:\n- a.ex\n- b.ex", "Check these files"},
          {"# Task\nCombine all of it", "Combine all of it"},
          {"You are a judge.", "You are a judge."},
          {nil, nil}
        ] do
      assert Gist.ask(prompt) == line
    end
  end
end
