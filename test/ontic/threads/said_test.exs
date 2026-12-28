defmodule Ontic.Threads.SaidTest do
  # Whose words a prompt in a transcript holds, apart from what Ontic and the
  # harness put around them. Pure.
  use ExUnit.Case, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.house.req.prose"

  alias Ontic.Agents.HouseLines
  alias Ontic.Threads.Said

  @block Ontic.Context.wrap([["## Decisions, last 30 days", "- The vendor agreement is signed."]])

  test "a person's words stand alone, whatever sits before them" do
    grok = HouseLines.provenance(:home) <> "\n- Another line.\n\n"

    for before <- [
          "",
          @block <> "\n\n",
          @block <> "\n\n" <> @block <> "\n\n",
          grok <> @block <> "\n"
        ] do
      assert Said.by(before <> "Move the harbor lights") == {:person, "Move the harbor lights"}
    end
  end

  test "a person may write about the block" do
    for text <- [
          "Why does <ontic-context> show in the title?",
          "<ontic-context> shows in the title",
          "Fix this:\n<ontic-context>\n# harbor"
        ],
        do: assert(Said.by(text) == {:person, text})
  end

  test "what the harness wrote as the user is nobody's" do
    assert Said.by("<task-notification>\n<result>\nDone.\n</result>\n</task-notification>") == nil

    assert Said.by(
             "This session is being continued from a previous conversation that ran out of context."
           ) == nil
  end

  test "what nobody typed names who wrote it, and a brief for a worker is not Ontic's own" do
    assert Said.read("[Ontic: recovery]\n\nOntic restarted.") == {:system, "Ontic restarted."}
    assert Said.read("[Ontic: kickoff]\n\nBuild the pier.") == {:agent, "Build the pier."}
    assert Said.by("[Ontic: kickoff]\n\nBuild the pier.") == {:agent, "Build the pier."}
    assert Said.read("Move it") == {:person, "Move it"}
  end

  test "a prompt without a header is nobody's known words once others sent some without one" do
    command = "<command-message>review</command-message>\n<command-name>/review</command-name>"

    for text <- ["/review the pier", "$review", command] do
      assert {:person, ^text} = Said.read(text)
      assert {:unknown, ^text} = Said.read(text, :commands)
    end

    assert Said.read("Move it", :commands) == {:person, "Move it"}
    assert Said.read("Move it", :all) == {:unknown, "Move it"}
    assert {:system, _} = Said.read("[Ontic: recovery]\n\nOntic restarted.", :all)
  end
end
