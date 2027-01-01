defmodule Ontic.Ontology.PutAwayTest do
  # Many collected facts leave what agents read in one change, and one Undo
  # brings them back.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, session!: 2]

  alias Ontic.{Ledger, Ontology}
  alias Ontic.Context.TruthSet
  alias Ontic.Ontology.{Fact, Ref}
  alias Ontic.Tools.ServedRef

  @kinds ~w(ticket pull_request artifact conversation agent meeting slack_channel slack_thread)
  @reader {:backfill, "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d"}

  setup :clean_secrets

  setup do
    s = seed!()
    u = System.unique_integer([:positive])

    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Away #{u}", slug: "away-#{u}", domain: :work})

    session = session!(s.pm, %{turn: 2})
    reader = session!(s.extractor, %{turn: 1, kind: :extractor})

    %{
      project: project,
      session: session,
      reader: reader,
      pm: {:agent, s.pm.id, session.id, 2},
      u: u
    }
  end

  defp node!(c, kind, name) do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: kind,
        name: "#{name} #{c.u}",
        project_id: c.project.id
      })

    node
  end

  defp fact!(c, node, value, opts \\ []) do
    {:ok, %{fact: fact}} =
      Ontology.assert(
        opts[:by] || @reader,
        %{
          subject_id: node.id,
          predicate: opts[:predicate] || "note",
          value: value,
          project_id: c.project.id,
          derived_from: opts[:derived_from] || []
        },
        as: :owner
      )

    fact
  end

  defp source(ts), do: %{kind: :slack_message, locator: %{channel: "C07AWAY", ts: ts}}

  defp serve!(session, fact) do
    session.id |> ServedRef.entries(1, [fact.ref], DateTime.utc_now()) |> ServedRef.insert!()
  end

  defp away!(c, kinds \\ @kinds) do
    {:ok, %{change_id: id} = done} =
      Ontology.put_away(:owner, c.project.slug, subjects: kinds, apply: true)

    assert is_binary(id)
    done
  end

  defp found(c, opts \\ []) do
    %{facts: facts} =
      Ontology.search("", [as: {:agent, :work}, project_id: c.project.id, limit: 100] ++ opts)

    facts |> Enum.map(& &1.id) |> Enum.sort()
  end

  @tag spec: "ontic.ontology.req.put_away"
  test "only collected facts nobody used go, and the count says why the others stay", c do
    ticket = node!(c, :ticket, "Poller stops")
    meeting = node!(c, :meeting, "Standup")

    gone = [fact!(c, ticket, "moved to done"), fact!(c, meeting, "ran long")]
    read_by_reader = fact!(c, ticket, "tests pass")
    serve!(c.reader, read_by_reader)

    by_agent = fact!(c, ticket, "restart loses the queue", by: c.pm)
    by_owner = fact!(c, ticket, "never on a Friday", by: :owner)
    looked_up = fact!(c, ticket, "blocks the release")
    serve!(c.session, looked_up)

    cited = fact!(c, ticket, "the vendor confirmed it")

    {:ok, _} =
      Ontology.assert(c.pm, %{
        subject_id: ticket.id,
        predicate: "note",
        value: "the vendor confirmed it",
        sources: [source("1.1")]
      })

    confirmed = fact!(c, ticket, "needs a new key")
    {:ok, _} = Ontology.confirm(:owner, confirmed.id)

    deep = fact!(c, ticket, "the key expired")
    middle = fact!(c, ticket, "the login failed", derived_from: [deep.ref])
    top = fact!(c, ticket, "the poller stopped", by: :owner, derived_from: [middle.ref])
    {:ok, _} = Ontology.confirm(:owner, top.id)

    status = fact!(c, ticket, "open", predicate: "status")
    other = fact!(c, ticket, "closed", predicate: "status")
    decision = fact!(c, node!(c, :decision, "Use one key"), "because it is simpler")
    person = fact!(c, node!(c, :person, "Zuri Yale"), "on call Tuesdays")

    before = Repo.aggregate(Ledger.Change, :count)

    assert {:ok, survey} = Ontology.put_away(:owner, c.project.id, subjects: @kinds)
    assert survey.change_id == nil
    assert survey.total == 3
    assert survey.by_kind == %{"ticket" => 2, "meeting" => 1}

    assert survey.stays == %{
             written_on_purpose: 3,
             looked_up: 1,
             reviewed: 2,
             a_confirmed_fact_rests_on_it: 2,
             waits_for_an_answer: 2
           }

    assert length(survey.examples) == 3
    assert Enum.any?(survey.examples, &(&1 =~ "Standup" and &1 =~ "ran long"))
    assert Repo.aggregate(Ledger.Change, :count) == before

    assert %{total: 3} = away!(c)

    for fact <- [read_by_reader | gone] do
      assert %Fact{end_reason: :put_away, retired_at: %DateTime{}} = Repo.reload!(fact)
    end

    for fact <-
          [by_agent, by_owner, looked_up, cited, confirmed, deep, middle, top] ++
            [status, other, decision, person],
        do: assert(%Fact{end_reason: nil, retired_at: nil} = Repo.reload!(fact))

    # Nothing is left to put away, so no empty change is written.
    assert {:ok, %{total: 0, change_id: nil}} =
             Ontology.put_away(:owner, c.project, subjects: @kinds, apply: true)
  end

  @tag spec: "ontic.ontology.req.put_away"
  test "it is the owner's, and the kinds that always stay are refused", c do
    assert {:error, :owner_only} =
             Ontology.put_away(c.pm, c.project.slug, subjects: ["ticket"], apply: true)

    assert {:error, {:kinds_stay, ["decision", "person"]}} =
             Ontology.put_away(:owner, c.project.slug, subjects: ~w(ticket decision person))

    assert {:error, {:unknown_kinds, ["tickets"]}} =
             Ontology.put_away(:owner, c.project.slug, subjects: ["tickets"])

    assert {:error, :no_subjects} = Ontology.put_away(:owner, c.project.slug, [])
    assert {:error, :unknown_project} = Ontology.put_away(:owner, "nowhere-#{c.u}", [])
  end

  @tag spec: "ontic.ontology.req.put_away"
  test "agents stop reading it without hearing that it was withdrawn", c do
    ticket = node!(c, :ticket, "Poller stops")
    fact = fact!(c, ticket, "moved to done")
    kept = fact!(c, ticket, "restart loses the queue", by: c.pm, derived_from: [fact.ref])

    session = %{project_id: c.project.id, harness: :claude, profile: "work"}
    prompt = %{text: "continue", context: nil}
    {first, delivery} = TruthSet.prompt(session, prompt, nil)
    assert first.context =~ fact.ref

    away!(c)

    assert found(c) == [kept.id]
    assert {:error, _} = Ontology.get(fact.ref, as: {:agent, :work})
    assert {:ok, %Fact{end_reason: :put_away}} = Ontology.get(fact.ref, as: :owner)

    {next, _} = TruthSet.prompt(session, prompt, delivery.snapshot)
    refute (next.context || "") =~ "Withdrawn"
    refute (next.context || "") =~ fact.ref

    # Its value was never found wrong, so what rests on it asks for no review.
    assert {:ok, %Fact{needs_review: false}} = Ontology.get(kept.ref, as: :owner)
    assert MapSet.size(Ontology.needs_review_for([kept.id])) == 0
  end

  @tag spec: "ontic.ontology.req.put_away_stays_away"
  test "Ontic does not collect it again, and a person or an agent may write it", c do
    ticket = node!(c, :ticket, "Poller stops")
    fact!(c, ticket, "open", predicate: "status")
    note = fact!(c, ticket, "moved to done")
    %{change_id: change_id} = away!(c)

    later = %{
      subject_id: ticket.id,
      predicate: "status",
      value: "done",
      project_id: c.project.id,
      sources: [Map.put(source("2.1"), :observed_at, DateTime.add(DateTime.utc_now(), 3600))]
    }

    assert {:error, :put_away} = Ontology.assert(@reader, later)
    assert {:error, :put_away} = Ontology.assert({:system, :sources}, later)
    assert {:error, :put_away} = Ontology.assert(c.pm, later, by_itself: true)
    assert found(c) == []

    assert {:ok, %{fact: status, outcome: :created}} = Ontology.assert(c.pm, later)

    assert {:error, :put_away} =
             Ontology.replace(@reader, status.id, %{value: "reopened"}, [source("3.1")])

    # The newer status keeps its place, and the rest comes back.
    assert {:ok, _} = Ontology.undo(:owner, change_id)
    assert found(c) == Enum.sort([status.id, note.id])
    assert {:error, :changed_since} = Ontology.undo(:owner, change_id)

    # After Undo the readers may collect about it again.
    assert {:ok, _} = Ontology.assert(@reader, %{later | predicate: "note", value: "reopened"})
  end

  @tag spec: "ontic.ontology.req.put_away"
  test "Undo leaves away what an agent wrote again, and brings back the other notes", c do
    ticket = node!(c, :ticket, "Poller stops")
    done = fact!(c, ticket, "moved to done")
    passes = fact!(c, ticket, "tests pass")
    %{change_id: change_id} = away!(c)

    again = fact!(c, ticket, "tests pass", by: c.pm)
    assert again.id != passes.id

    assert {:ok, _} = Ontology.undo(:owner, change_id)
    assert found(c) == Enum.sort([done.id, again.id])
  end

  @tag spec: "ontic.ontology.req.put_away"
  @tag timeout: 120_000
  test "ten thousand facts go in one change and one Undo brings back every row", c do
    ids = collect!(c, 10_000)

    rows = fn ->
      Repo.all(from f in Fact, where: f.id in ^ids, order_by: f.id) |> Enum.map(&row/1)
    end

    before = rows.()
    assert length(before) == 10_000

    done = away!(c)
    assert done.total == 10_000
    assert length(done.examples) == 20
    assert found(c) == []

    assert Repo.aggregate(
             from(r in "change_rows", where: r.change_id == type(^done.change_id, Ecto.UUID)),
             :count
           ) == 10_000

    assert {:ok, %Ledger.Change{}} = Ontology.undo(:owner, done.change_id)
    # The counter goes on, so that a linked machine takes the facts back too.
    assert rows.() == Enum.map(before, &%{&1 | life_rev: 3})

    # Undone facts can be put away again.
    assert %{total: 10_000} = away!(c)
  end

  defp numbered(subjects, refs) do
    places = for subject <- Enum.with_index(subjects), n <- 1..20, do: {subject, n}
    Enum.zip_with(places, refs, fn {subject, n}, ref -> {subject, n, ref} end)
  end

  defp row(fact), do: Map.take(fact, Fact.__schema__(:fields))

  # What a reader wrote, in few statements: twenty facts on each ticket.
  defp collect!(c, count) do
    now = DateTime.utc_now()

    subjects =
      for n <- 1..div(count, 20), do: node!(c, :ticket, "Ticket #{n}").id

    # Ten thousand random refs can hold a pair.
    refs = (&Ref.generate/0) |> Stream.repeatedly() |> Stream.uniq() |> Enum.take(count)

    entries =
      for {{subject, i}, n, ref} <- numbered(subjects, refs) do
        text = "synced #{i} #{n}"

        %{
          id: Ecto.UUID.generate(version: 7),
          ref: ref,
          subject_id: subject,
          predicate: "note",
          value: text,
          value_text: text,
          object_key: "value:#{i}-#{n}",
          project_id: c.project.id,
          valid_from: now,
          status: :current,
          review: :unreviewed,
          inserted_at: now,
          updated_at: now
        }
      end

    {:ok, _} =
      Ledger.transact(@reader, "Collected", fn _ ->
        for part <- Enum.chunk_every(entries, 1_000), do: Repo.insert_all(Fact, part)
        {:ok, :ok}
      end)

    Enum.map(entries, & &1.id)
  end
end
