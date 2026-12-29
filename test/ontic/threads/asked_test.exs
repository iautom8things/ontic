defmodule Ontic.Threads.AskedTest do
  # Takes the message of the ask window apart again. The messages come from the window's own
  # code, so a change of its text that breaks the reader fails here. Pure.
  use ExUnit.Case, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.web.shell.req.ask_about"

  alias Ontic.Threads.{Asked, Said}
  alias OnticWeb.AskSheet

  @pull %{
    "about" => "pull request acme/ledger #41",
    "title" => "Round the totals once",
    "link" => "https://github.com/acme/ledger/pull/41",
    "facts" => ["State: Checks failing"],
    "hint" => "What is holding this up?"
  }
  @page %{
    "about" => "the Schedules page",
    "facts" => ["What the page shows now, 1 row:", "Listed by Ontic."],
    "rows" => [%{"id" => "a", "text" => "Night plan; waits for your review"}]
  }

  test "a question about a row, with and without what the row shows" do
    for {parts, shows} <- [{"a1 Checks failing", :row}, {nil, nil}] do
      text = AskSheet.message("Why is it red?", @pull, parts)

      assert %Asked{question: "Why is it red?", shows: ^shows} = asked = Asked.split(text)
      assert asked.about == "About pull request acme/ledger #41"
      assert text == asked.question <> "\n\n" <> asked.rest
    end
  end

  test "a question about a page, whether or not a row has a name" do
    for parts <- ["a7 1", ""] do
      asked = "What waits for me?" |> AskSheet.message(@page, parts) |> Asked.split()
      assert {asked.about, asked.shows} == {"About the Schedules page", :page}
      assert asked.question == "What waits for me?"
      assert asked.rest =~ "Night plan"
    end
  end

  test "every kind of subject the window asks about" do
    for {about, fact} <- [
          {"worker acme-7", "State: Running"},
          {"artifact Week plan", "Kind: Page"},
          {"routine Night copy", "Runs: Every day"},
          {"ticket acme-7", "State: Open"}
        ] do
      text = AskSheet.message("Why?", %{"about" => about, "facts" => [fact]})
      assert Asked.words(text) == "Why?\n\nAbout " <> about
    end
  end

  test "an empty field sent the grey question, so that is what was asked" do
    assert "" |> AskSheet.message(@pull, "a1 Red") |> Asked.question() ==
             "What is holding this up?"
  end

  test "what a person wrote about something stays whole" do
    typed = "Two things.\n\nAbout worker 7, I am not sure.\n\nAnd the rest?"

    for text <- [
          typed,
          "Hi\n\nAbout the first page",
          "Hi\n\nAbout the bug:\nhttps://example.com/1",
          "About worker 7"
        ],
        do: assert({Asked.split(text), Asked.words(text)} == {nil, text})

    assert typed |> AskSheet.message(@pull, "a1 Red") |> Asked.question() == typed
  end

  @tag spec: "ontic.house.req.only_typed_words"
  test "the words of the person keep one line that says about what" do
    text = AskSheet.message("Why is it red?", @pull, "a1 Checks failing")
    assert Said.by(text) == {:person, "Why is it red?\n\nAbout pull request acme/ledger #41"}
  end
end
