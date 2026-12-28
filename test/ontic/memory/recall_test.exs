defmodule Ontic.Memory.RecallTest do
  # What recall finds for a question, and when it says that nothing fits.
  use OnticWeb.ConnCase, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.ontology.req.recall"

  import Ontic.ToolsHelpers

  alias Ontic.{Memory, Ontology}

  setup do
    s = seed!()

    keep = fn type, text ->
      {:ok, kept} = Memory.remember(:owner, %{text: text, type: type, project: s.triage})
      kept.fact.ref
    end

    # A project about one product, whose name is in most of its sentences.
    for n <- 1..40, do: keep.("note", "Step #{n} of the Lantern flow writes report #{n}.")
    for n <- 1..12, do: keep.("rule", "Approve batch #{n} before you hold the line.")
    for n <- 1..12, do: keep.("rule", "Model #{n} prints to scale.")

    {:ok, _} =
      Ontology.capture_agreement(:owner, s.triage, "Spec flow", "Keep it", %{
        "question" => "Retire the Lantern spec flow?",
        "hold_ref" => "h-1"
      })

    {:ok, keep: keep, project: s.triage}
  end

  defp recall(ctx, question, opts \\ []) do
    {fit, lines} =
      Memory.recall(
        question,
        Keyword.merge([as: {:agent, ctx.project.domain}, project: ctx.project], opts)
      )

    {fit, Enum.map(lines, & &1.sentence)}
  end

  test "a name counts more than an ordinary word that fewer facts hold", ctx do
    ctx.keep.("rule", "The /quick-start command is retired.")

    for question <- ["Why did we retire lantern?", "Why did we retire Lantern?"] do
      assert {:fits, [first | rest]} = recall(ctx, question)
      assert first == "Retire the Lantern spec flow? Keep it"
      assert length(rest) == 7
      assert Enum.all?(rest, &(&1 =~ "Lantern"))
    end
  end

  test "a capital letter at the start of a sentence or a title makes no name", ctx do
    {:ok, _} =
      Ontology.capture_agreement(:owner, ctx.project, "Mooring", "Keep it", %{
        "question" => "Mooring lines on every berth?",
        "hold_ref" => "h-2"
      })

    for n <- 1..20, do: ctx.keep.("note", "Mooring #{n} is checked. Mooring lines wear.")
    ctx.keep.("rule", "Spare fenders hang in the shed.")

    assert {:fits, lines} = recall(ctx, "Which mooring has spare fenders?")
    assert hd(lines) == "Spare fenders hang in the shed."
  end

  test "the project's own name decides nothing, the other word does", ctx do
    fenders = "Spare fenders hang in the shed."
    ctx.keep.("rule", fenders)

    for question <- [
          "Where does triage put fenders?",
          "Where does Support triage put fenders?"
        ] do
      assert {:fits, [^fenders]} = recall(ctx, question)
      assert {:fits, [^fenders | _]} = recall(ctx, question, project: nil)
    end
  end

  test "a fact with the one word that matters is not lost behind a name", ctx do
    ctx.keep.("note", "Tarballs go to the north bucket.")

    assert {:fits, lines} = recall(ctx, "Where does Lantern put the tarballs?")
    assert length(lines) == 8
    assert Enum.any?(lines, &(&1 =~ "north bucket"))
  end

  test "another project's name, and a person's other name, still find their facts", ctx do
    {:ok, _} = Ontic.Projects.create(:owner, %{name: "Beacon", domain: ctx.project.domain})
    beacon = "The Beacon tool prints our labels."
    ctx.keep.("rule", beacon)
    for n <- 1..20, do: ctx.keep.("rule", "Label #{n} is printed twice.")

    for question <- ["Why did we drop beacon?", "Is beacon still a thing?"] do
      assert {:fits, [^beacon | _]} = recall(ctx, question)
    end
  end

  test "it says so when nothing fits, and shows two at most", ctx do
    for question <- [
          "What do you mean approve hold h-71?",
          "Which models does Triage use for designing?"
        ] do
      assert {:near, lines} = answer = recall(ctx, question)
      assert length(lines) <= 2

      {:near, full} =
        Memory.recall(question, as: {:agent, ctx.project.domain}, project: ctx.project)

      said = Enum.join([Memory.note(answer) | Enum.map(full, &Memory.text/1)], "\n")
      assert Ontic.Context.tokens(said) < 120
      assert Memory.note(answer) =~ "Nothing that is remembered fits"
    end

    assert {:near, []} = answer = recall(ctx, "Who feeds the zebra?")
    assert Memory.note(answer) =~ "Nothing is remembered about that"
  end

  test "one common word is no fit for a short question whose other word nothing holds", ctx do
    for n <- 1..2, do: ctx.keep.("rule", "Berth #{n} opens after the release.")

    assert {:near, lines} = answer = recall(ctx, "What is the deadline of the release?")
    assert length(lines) == 2
    assert Memory.note(answer) =~ "Nothing that is remembered fits"

    assert {:fits, _} = recall(ctx, "What opens after the release?")
  end

  test "a question that finds its fact by few of its words still gets it", ctx do
    backup = "The backup runs each night into the north bucket."
    ctx.keep.("rule", backup)
    ctx.keep.("rule", "Release h-71 waits for the audit.")

    for {fit, question} <- [
          {:fits, "Where are backups?"},
          {:fits, "When does the backup run?"},
          {:fits, "Which bucket holds our nightly backups?"},
          {:fits, "Can you please tell me again what we actually said about the backup thing?"},
          {:fits, "What do you mean, I don't really know how the backup goes?"},
          {:near, "What should somebody expect whenever backup tapes arrive late?"}
        ] do
      assert {^fit, lines} = recall(ctx, question)
      assert backup in lines
      assert {^fit, [^backup]} = recall(ctx, question, limit: 1)
    end

    assert {:fits, ["Release h-71 waits for the audit." | _]} =
             recall(ctx, "What do you mean approve hold h-71?")
  end
end
