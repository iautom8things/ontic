defmodule Ontic.Search.WordsTest do
  # Which text holds what a search looks for (ontic.ontology.req.search_whole_words).
  use ExUnit.Case, async: true

  @moduletag :ontology

  alias Ontic.Search
  alias Ontic.Search.Words

  @tag spec: "ontic.ontology.req.search_whole_words"
  test "a query's words are words of the text or the start of one" do
    for {query, text, how} <- [
          {"stalled", "The import stalled at noon", :whole},
          {"stalled", "Card reader installed", nil},
          {"stalled", "Stale prices", nil},
          {"backstop", "Back up the shelf", nil},
          {"backstop", "Backstops of the wall", :start},
          {"zzqxv nothing", "nothing is paid twice", nil},
          # In any order, and each of them.
          {"noon import", "The import stalled at noon", :whole},
          {"noon imp", "The import stalled at noon", :start},
          # The parts of an id, a branch and a path.
          {"3f2a", "adhoc-deploy-3f2a", :whole},
          {"search order", "fix/search-order", :whole},
          {"search-ord", "fix/search_order", :start},
          {"search.ex", "lib/ontic/search.ex", :whole},
          {"ontic/search", "lib/ontic/search.ex", :whole},
          {"order-search", "fix/search-order", nil},
          # Letter case does not count and accents do.
          {"ÉCOLE", "l'école", :whole},
          {"ecole", "l'école", nil},
          {"हिन्दी", "Teach हिन्दी at noon", :whole},
          # Marks around a word are not looked for, and marks alone are.
          {~s("import,"), "The import stalled", :whole},
          {"%", "Half is 50% done", :whole},
          {"%", "Half", nil},
          {" ", "Half", nil}
        ] do
      assert {query, text, Words.match(text, query)} == {query, text, how}
    end
  end

  @tag spec: "ontic.web.shell.req.palette_ranking"
  test "a name ranks by the name itself, whole words, then the start of one" do
    names = ["On the deploy key", "Redeploy", "Deploys", "The deployer", "Deploy key", "Deploy"]

    assert Enum.sort_by(names, &Search.rank(&1, "deploy")) ==
             ["Deploy", "Deploy key", "On the deploy key", "Deploys", "The deployer", "Redeploy"]
  end

  @tag spec: "ontic.web.shell.req.palette_streaming"
  test "a snippet marks what matched, and nothing inside a word" do
    assert Words.snippet("Support triage · Wombat Keeper", "wombat keep") == [
             {"Support triage · ", false},
             {"Wombat", true},
             {" ", false},
             {"Keep", true},
             {"er", false}
           ]

    assert Words.snippet("Installed, then stalled", "stalled") ==
             [{"Installed, then ", false}, {"stalled", true}]

    assert Words.snippet("<b>x</b>", "b") == [{"<b>x</b>", false}]
  end
end
