defmodule Ontic.MemoryTest do
  # remember and recall: one sentence in, plain sentences out, and the owner's
  # words out of an agent's reach.
  use OnticWeb.ConnCase, async: true

  @moduletag :ontology

  import Ontic.ToolsHelpers

  alias Ontic.{Agents, Memory, Ontology, Repo, Tools}
  alias Ontic.Ontology.{DecisionAsk, Fact}

  setup :clean_secrets

  setup do
    seeded = seed!()
    Map.put(seeded, :ctx, seeded.pm |> session!() |> ctx())
  end

  defp owner!(ctx, type, text) do
    {:ok, kept} = Memory.remember(:owner, %{text: text, type: type, project: ctx.triage})
    kept
  end

  defp remember(ctx, args),
    do:
      Tools.call(ctx, "remember", Map.merge(%{"kind" => "rule", "why" => "It broke once"}, args))

  defp recall(ctx, question, args \\ %{}) do
    {:ok, %{sentences: sentences}} =
      Tools.call(ctx, "recall", Map.put(args, "question", question))

    sentences
  end

  @tag spec: ["ontic.tools.memory", "ontic.ontology.req.remember"]
  test "an agent's sentence comes back with its kind, reason, author, day and ref", s do
    for {kind, text} <- [
          {"decision", "The importer keeps its queue in Redis."},
          {"rule", "Release notes are written before the tag."},
          {"trap", "The staging mailbox is emptied every Monday."}
        ] do
      assert {:ok, %{ref: ref, outcome: "saved"}} =
               remember(s.ctx, %{"sentence" => text, "kind" => kind})

      today = Date.utc_today()
      word = text |> String.split() |> Enum.at(2)

      assert [line | _] = recall(s.ctx, "What about the #{word}?")
      assert line =~ text
      assert line =~ "Why: It broke once."
      assert line =~ "(#{kind}, #{s.pm.name}, #{today}"
      assert line =~ "[[#{ref}]]"
    end
  end

  @tag spec: "ontic.tools.memory"
  test "every agent has both tools, and a session that may write nothing has no remember", s do
    plain = Agents.get("plain")

    for agent <- [plain, s.chief, s.worker, s.pm] do
      names = agent |> session!() |> bearer!() |> tool_names()
      assert "remember" in names and "recall" in names
    end

    for kind <- [:side_chat, :eval] do
      names = s.pm |> session!(%{kind: kind}) |> bearer!() |> tool_names()
      refute "remember" in names
      assert "recall" in names
    end

    names = s.extractor |> session!(%{kind: :extractor}) |> bearer!() |> tool_names()
    refute "remember" in names or "recall" in names
  end

  @tag spec: "ontic.tools.memory"
  test "a chat without a project keeps what every project recalls", s do
    chat = Agents.get("plain") |> session!() |> ctx()
    text = "Invoices are numbered per calendar year."
    domain = elem(chat.scope, 1)

    assert {:ok, %{ref: ref}} = remember(chat, %{"sentence" => text})
    assert %Fact{project_id: nil} = Repo.get_by!(Fact, ref: ref)
    assert [line] = recall(chat, "How are invoices numbered?")
    assert line =~ text

    if domain == elem(s.ctx.scope, 1) or elem(s.ctx.scope, 1) == :personal,
      do: assert([^line] = recall(s.ctx, "How are invoices numbered?")),
      else: assert([] = recall(s.ctx, "How are invoices numbered?"))
  end

  for {first, second} <- [work: :personal, personal: :work] do
    @tag spec: [
           "ontic.ontology.req.remember",
           "ontic.ontology.req.work_sessions_never_read_personal"
         ]
    test "without a project a sentence stays in its domain, #{first} first" do
      for type <- ~w(rule trap note decision), domain <- [unquote(first), unquote(second)] do
        {:ok, %{fact: fact}} =
          Memory.remember(:owner, %{
            text: "The #{type} is a #{domain} zebra.",
            type: type,
            domain: domain
          })

        assert Repo.get!(Ontic.Ontology.Node, fact.subject_id).domain == domain
      end

      {_fit, lines} = Memory.recall("zebra", as: {:agent, :work})
      assert length(lines) == 4
      assert Enum.all?(lines, &(&1.sentence =~ "work zebra"))
    end
  end

  @tag spec: "ontic.ontology.req.work_sessions_never_read_personal"
  test "two sentences without a project, kept at once, each stay in their domain" do
    kept =
      [:work, :personal, :work, :personal]
      |> Enum.with_index()
      |> Task.async_stream(fn {domain, n} ->
        {:ok, %{fact: fact}} =
          Memory.remember(:owner, %{text: "Lamp #{n} is #{domain}.", type: "rule", domain: domain})

        {domain, Repo.get!(Ontic.Ontology.Node, fact.subject_id).domain}
      end)

    for {:ok, {domain, stored}} <- kept, do: assert(stored == domain)
  end

  @tag spec: "ontic.ontology.req.remember"
  test "a new sentence replaces an agent's old one, of any kind, and Undo brings it back", s do
    {:ok, %{ref: old}} =
      remember(s.ctx, %{"sentence" => "Tarballs go to the north bucket.", "kind" => "decision"})

    {:ok, %{ref: new, replaced: [^old]}} =
      remember(s.ctx, %{"sentence" => "Tarballs go to the south bucket.", "replaces" => old})

    assert [line] = recall(s.ctx, "Where do tarballs go?")
    assert line =~ new

    change =
      Ontic.Repo.get_by!(Ontic.Ledger.Change,
        reason: "Remembered: Tarballs go to the south bucket."
      )

    old = Repo.get_by!(Fact, ref: old)
    assert old.status == :replaced
    assert old.replaced_by_id == Repo.get_by!(Fact, ref: new).id

    assert {:error, text} =
             remember(s.ctx, %{"sentence" => "Tarballs go nowhere.", "replaces" => old.ref})

    assert text =~ "no longer stands"

    {:ok, _} = Ontology.undo(:owner, change.id)
    assert Repo.reload!(old).status == :current
    assert [line] = recall(s.ctx, "Where do tarballs go?")
    assert line =~ old.ref
  end

  @tag spec: ["ontic.ontology.req.remember", "ontic.tools.memory"]
  test "an agent cannot replace what the owner wrote or confirmed, and is told to say so", s do
    %{fact: rule} = owner!(s, "rule", "Deploys wait for the night window.")
    before = count("changes")

    assert {:error, text} =
             remember(s.ctx, %{"sentence" => "Deploys go out at once.", "replaces" => rule.ref})

    assert text =~ "Deploys wait for the night window."
    assert text =~ "Say in the chat"

    {:ok, %{ref: ref}} = remember(s.ctx, %{"sentence" => "Logs rotate at noon."})
    {:ok, _} = Ontology.confirm(:owner, Repo.get_by!(Fact, ref: ref).id)

    assert {:error, _} =
             remember(s.ctx, %{"sentence" => "Logs rotate at midnight.", "replaces" => ref})

    assert Repo.reload!(rule).status == :current
    # The rule's own sentence and its confirmation.
    assert count("changes") == before + 2
  end

  @tag spec: "ontic.ontology.req.remember"
  test "the owner's sentence is confirmed in one change that Undo takes back", s do
    for type <- Memory.types() do
      text = "Pagers go to the #{type} channel."
      %{fact: fact, change_id: change} = owner!(s, type, text)
      assert fact.review == :confirmed
      assert Memory.type(fact) == type
      assert [line] = recall(s.ctx, "Which channel gets #{type} pagers?", %{"limit" => 1})
      assert line =~ text
      assert line =~ Ontic.Identity.display_name()

      assert {:ok, _} = Ontology.undo(:owner, change)
      refute Enum.any?(recall(s.ctx, "Which channel gets #{type} pagers?"), &(&1 =~ text))
      # Taking it back does not bar the owner from saying it again.
      assert %{outcome: :created} = owner!(s, type, text)
    end
  end

  @tag spec: "ontic.ontology.req.remember"
  test "the same sentence twice is one entry, and the owner's word confirms it", s do
    text = "Backups are read back once a week."
    {:ok, %{ref: ref}} = remember(s.ctx, %{"sentence" => text})
    assert {:ok, %{ref: ^ref, outcome: "already known"}} = remember(s.ctx, %{"sentence" => text})

    assert %{outcome: :merged, fact: %{ref: ^ref, review: :confirmed}} = owner!(s, "rule", text)
    assert %{outcome: :merged, change_id: nil} = owner!(s, "rule", text)
  end

  @tag spec: "ontic.ontology.req.remember"
  test "decisions that start alike stay apart", s do
    start = String.duplicate("The nightly export for the finance team is written as ", 2)
    assert %{fact: a} = owner!(s, "decision", start <> "one file per day.")
    assert %{fact: b} = owner!(s, "decision", start <> "one file per customer.")
    assert Repo.reload!(a).status == :current
    assert a.subject_id != b.subject_id
  end

  @tag spec: "ontic.ontology.req.remember"
  test "a secret or an empty sentence is refused and nothing is written", s do
    before = count("facts")
    assert {:error, _} = remember(s.ctx, %{"sentence" => "  "})
    assert {:error, _} = remember(s.ctx, %{"sentence" => "Fine.", "kind" => "ticket"})
    assert {:error, _} = remember(s.ctx, %{"sentence" => "Fine.", "why" => ""})
    use_secrets(impl: Ontic.UnfinishedSecrets)
    assert {:error, _} = remember(s.ctx, %{"sentence" => "Anything."})
    assert count("facts") == before
  end

  @tag spec: "ontic.ontology.req.recall"
  test "recall leaves out what was put away, retracted or is another project's", s do
    {:ok, other} =
      Ontic.Projects.create(:owner, %{name: "Lighthouse", slug: "lighthouse", domain: :work})

    {:ok, _} =
      Memory.remember(:owner, %{text: "Turbines spin left.", type: "rule", project: other})

    %{fact: gone} = owner!(s, "rule", "Turbines spin backwards.")
    {:ok, _} = Ontology.retract(:owner, gone.id)
    %{fact: here} = owner!(s, "trap", "Turbines spin down before a restart.")

    assert [line] = recall(s.ctx, "How do turbines spin?")
    assert line =~ here.ref
    assert [line] = recall(s.ctx, "How do turbines spin?", %{"project" => "lighthouse"})
    assert line =~ "spin left"
    assert length(recall(s.ctx, "How do turbines spin?", %{"project" => "all"})) == 2
    assert recall(s.ctx, "Who feeds the zebra?") == []
  end

  @tag spec: "ontic.ontology.req.remember"
  test "a card's answer is kept with its question, and an old one gets it when it is read", s do
    hold = %Ontic.Holds.Hold{
      id: Ecto.UUID.generate(),
      ref: "h-1",
      kind: :decision_ask,
      project_id: s.triage.id,
      payload: %{"topic" => "Installer", "question" => "Do we ship our own installer?"}
    }

    {:ok, {_, %{fact: fact}}} =
      Ontic.Ledger.transact(:owner, "Answered", fn change ->
        DecisionAsk.record_in_tx!(change, :owner, hold, "Build it", nil)
      end)

    assert fact.value == "Do we ship our own installer? Build it"

    {:ok, _} =
      Ontology.capture_agreement(:owner, s.triage, "Signing", "Yes, both", %{
        "question" => "Do we sign the packages?",
        "hold_ref" => "h-2"
      })

    assert [line | _] = recall(s.ctx, "Is signing both?")
    assert line =~ "Do we sign the packages? Yes, both."
    assert line =~ "on a decision card"
  end

  test "a typed line names its type or is a rule" do
    assert Memory.parse("trap: The disk fills up") == {"trap", "The disk fills up"}
    assert Memory.parse(" Decision:  Ship it") == {"decision", "Ship it"}
    assert Memory.parse("Use tabs: never spaces") == {"rule", "Use tabs: never spaces"}
  end
end
