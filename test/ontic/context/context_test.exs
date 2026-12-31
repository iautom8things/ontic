defmodule Ontic.ContextTest do
  # The context block, the since list and the handoff, built from records
  # and the time given.
  use Ontic.DataCase, async: true

  @moduletag :context

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, count: 1, put_env: 2]

  alias Ontic.{Context, Harness, Ledger, Ontology, Pending}
  alias Ontic.Context.Since
  alias Ontic.Ontology.{Conflict, Fact, Ref}
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.{McpToken, Session, Turn}

  setup :clean_secrets

  setup do
    seeded = seed!()
    %{seeded: seeded, now: DateTime.utc_now()}
  end

  defp ago(now, hours), do: DateTime.add(now, -round(hours * 3600), :second)

  defp node!(project, kind, name) do
    {:ok, node} = Ontology.create_node(:owner, %{kind: kind, name: name, project_id: project.id})
    node
  end

  defp fact!(attrs) do
    {:ok, %{fact: fact}} = Ontology.assert(:owner, attrs)
    fact
  end

  # A decision fact recorded now. `at` is its world time (default now);
  # `observed` instead gives it no world time of its own and one Slack
  # source observed then, as a backfilled fact can have.
  defp decision!(project, name, at \\ nil, observed \\ nil) do
    node = node!(project, :decision, name)

    sources =
      if observed,
        do: [
          %{
            kind: :slack_message,
            locator: %{"channel" => "C07TRIAGE", "ts" => name},
            observed_at: observed
          }
        ],
        else: []

    fact =
      fact!(%{
        subject_id: node.id,
        predicate: "status",
        value: "decided #{name}",
        project_id: project.id,
        valid_from: at,
        sources: sources
      })

    if observed do
      {:ok, _} =
        Ledger.transact({:system, :test}, "No world time", fn _ ->
          {:ok, Repo.update_all(from(f in Fact, where: f.id == ^fact.id), set: [valid_from: nil])}
        end)
    end

    fact
  end

  defp stakeholder!(project, name) do
    node = node!(project, :person, name)
    fact!(%{subject_id: node.id, predicate: "stakeholder_of", object_id: project.node_id})
  end

  # Moves facts' recorded times back, as one ledger change.
  defp backdate!(facts, at) do
    ids = Enum.map(List.wrap(facts), & &1.id)

    {:ok, _} =
      Ledger.transact({:system, :test}, "Backdated", fn _ ->
        {:ok,
         Repo.update_all(from(f in Fact, where: f.id in ^ids),
           set: [inserted_at: at, updated_at: at]
         )}
      end)

    :ok
  end

  defp session!(agent, attrs) do
    version = Ontic.Agents.current_version(agent)

    Records.create!(
      Map.merge(
        %{
          agent_id: agent.id,
          agent_version_id: version.id,
          kind: :chat,
          harness: :claude,
          model: version.model,
          profile: version.profile,
          domain: :work,
          project_id: agent.project_id
        },
        attrs
      )
    )
  end

  @tag spec: "ontic.runtime.session.req.context_block"
  @tag spec: "ontic.runtime.session.scenario.block_deterministic_and_first_prompt_only"
  test "the block is byte-identical for equal records and time, and holds 30 days of decisions",
       %{seeded: s, now: now} do
    recent =
      for {name, days} <- [{"Poller interval", 1}, {"Paging owner", 10}, {"Queue split", 20}] do
        fact = decision!(s.triage, name)
        backdate!(fact, ago(now, days * 24))
        fact
      end

    old = decision!(s.triage, "Old intake form")
    backdate!(old, ago(now, 45 * 24))

    {:ok, _} =
      Ledger.transact({:system, :test}, "World times", fn _ ->
        for fact <- [old | recent] do
          at = Repo.get!(Fact, fact.id).inserted_at
          Repo.update_all(from(f in Fact, where: f.id == ^fact.id), set: [valid_from: at])
        end

        {:ok, :dated}
      end)

    block = Context.block(s.pm, s.triage, now)
    assert block == Context.block(s.pm, s.triage, now)
    assert block =~ ~r/\A<ontic-context>/
    assert String.ends_with?(block, "</ontic-context>")

    assert block =~
             "PM: Triage PM.\nShared folder: #{Ontic.Paths.shared_dir(s.triage.slug)}. Documents for this project's other agents go there."

    refute Context.block(s.chief, nil, now) =~ "Shared folder:"

    for fact <- recent do
      assert [line] = block |> String.split("\n") |> Enum.filter(&(&1 =~ fact.ref))
      assert line =~ "[[#{fact.ref}]]"
    end

    refute block =~ old.ref
    refute block =~ "Old intake form"
  end

  @tag spec: "ontic.runtime.session.req.context_block"
  @tag spec: "ontic.runtime.session.scenario.decisions_by_world_time"
  test "decisions a backfill recorded today count by when they were decided, newest first",
       %{seeded: s, now: now} do
    month_ago = decision!(s.triage, "Old intake form", ago(now, 60 * 24))
    week_ago = decision!(s.triage, "Paging owner", ago(now, 7 * 24))
    yesterday = decision!(s.triage, "Poller interval", ago(now, 24))
    observed = decision!(s.triage, "Queue split", nil, ago(now, 12 * 24))
    observed_old = decision!(s.triage, "Intake rota", nil, ago(now, 40 * 24))

    # Built a minute on, so the block reads the facts just recorded.
    block = Context.block(s.pm, s.triage, DateTime.add(now, 60))
    refute block =~ month_ago.ref
    refute block =~ observed_old.ref

    at = fn fact ->
      assert {at, _} = :binary.match(block, fact.ref)
      at
    end

    assert Enum.sort_by([observed, week_ago, yesterday], at) == [yesterday, week_ago, observed]
  end

  @tag spec: "ontic.runtime.session.req.context_block"
  @tag spec: "ontic.runtime.session.scenario.work_brief_ignores_personal_sources"
  test "a work brief dates an undated decision by the sources a work session reads",
       %{seeded: s, now: now} do
    {:ok, home} = Ontic.Projects.create(:owner, %{name: "Home", domain: :personal})
    node = node!(s.triage, :decision, "Queue split")

    fact =
      fact!(%{
        subject_id: node.id,
        predicate: "status",
        value: "decided Queue split",
        project_id: s.triage.id,
        sources: [
          %{
            kind: :slack_message,
            locator: %{"channel" => "C07TRIAGE", "ts" => "1"},
            observed_at: ago(now, 5 * 24)
          },
          %{
            kind: :slack_message,
            locator: %{"channel" => "D0HOME", "ts" => "1"},
            observed_at: ago(now, 60 * 24),
            project_id: home.id
          }
        ]
      })

    {:ok, _} =
      Ledger.transact({:system, :test}, "No world time", fn _ ->
        {:ok, Repo.update_all(from(f in Fact, where: f.id == ^fact.id), set: [valid_from: nil])}
      end)

    assert Context.block(s.pm, s.triage, DateTime.add(now, 60)) =~ fact.ref
  end

  @tag spec: "ontic.runtime.session.req.context_block"
  @tag spec: "ontic.runtime.session.scenario.brief_cap"
  test "the brief keeps its newest lines within 6,000 tokens", %{seeded: s, now: now} do
    zuri = node!(s.triage, :person, "Zuri Yale")

    refs = Stream.repeatedly(&Ref.generate/0) |> Stream.uniq() |> Enum.take(5_000)

    rows =
      for {ref, i} <- Enum.with_index(refs, 1) do
        text = "note #{i}: triage owns the intake rota for queue #{i}"

        %{
          id: Ecto.UUID.generate(version: 7),
          ref: ref,
          subject_id: zuri.id,
          predicate: "note",
          value: text,
          value_text: text,
          object_key: "value:#{i}",
          project_id: s.triage.id,
          status: :current,
          review: :unreviewed,
          inserted_at: ago(now, 1 + i / 60),
          updated_at: ago(now, 1 + i / 60)
        }
      end

    {:ok, _} =
      Ledger.transact({:system, :test}, "Bulk facts", fn _ ->
        # SQLite takes 32,766 values in one statement.
        {:ok, rows |> Enum.chunk_every(1_000) |> Enum.each(&Repo.insert_all(Fact, &1))}
      end)

    lines =
      Context.block(s.pm, s.triage, now)
      |> String.split("\n")
      |> Enum.filter(&(String.starts_with?(&1, "- ") and &1 =~ "[[f-"))

    assert lines |> Enum.map(&Context.tokens/1) |> Enum.sum() <= 6_000
    assert length(lines) > 100
    newest = hd(rows)
    oldest = List.last(rows)
    assert Enum.any?(lines, &(&1 =~ newest.ref))
    refute Enum.any?(lines, &(&1 =~ oldest.ref))
  end

  @tag spec: "ontic.runtime.session.req.since_list"
  @tag spec: "ontic.web.threads.req.linked_since"
  test "the since list for a link holds nothing of the domain it does not serve", %{seeded: s} do
    home = Ontic.ToolsHelpers.env_project!()
    now = DateTime.utc_now()
    visit = ago(now, 60)
    session!(s.chief, %{status: :ended, last_visit_at: visit})
    session!(s.pm, %{status: :ended, last_visit_at: visit})
    ended = %{kind: :worker, status: :ended, end_reason: :finished, ended_at: ago(now, 5)}

    for {project, ref} <- [{s.triage, "TRI-51"}, {home, "HOME-51"}],
        do: session!(s.worker, Map.merge(ended, %{project_id: project.id, ticket_ref: ref}))

    refs = fn agent, opts ->
      Enum.sort(Enum.map(Since.build(agent, now, :personal, nil, opts).workers, & &1.ticket_ref))
    end

    assert refs.(s.chief, []) == ["HOME-51", "TRI-51"]
    assert refs.(s.chief, only: :work) == ["TRI-51"]
    # Without a project of its own nothing says which are personal.
    assert refs.(s.chief, only: :personal) == []
    assert refs.(s.pm, only: :personal) == []
    assert refs.(%{s.pm | project_id: home.id}, only: :personal) == ["HOME-51"]
  end

  @tag spec: "ontic.runtime.session.scenario.since_contents"
  test "the since list holds what happened after the last visit, and builds nothing", %{
    seeded: s,
    now: now
  } do
    visit = ago(now, 15)
    session!(s.pm, %{status: :ended, end_reason: :idle, last_visit_at: visit})

    people = for i <- 1..7, do: stakeholder!(s.triage, "Person #{i}")
    Enum.with_index(people, fn fact, i -> backdate!(fact, ago(now, 10 - i)) end)
    older = for i <- 1..4, do: stakeholder!(s.triage, "Earlier #{i}")
    backdate!(older, ago(now, 20))

    decisions = for name <- ["Poller interval", "Paging owner"], do: decision!(s.triage, name)
    backdate!(decisions, ago(now, 2))

    # A stakeholder fact replaced since the visit.
    lead = stakeholder!(s.triage, "Old lead")
    backdate!(lead, ago(now, 30))
    {:ok, cedar} = Ontic.Projects.create(:owner, %{name: "Cedar", domain: :work})
    {:ok, _} = Ontology.assert(:owner, %{replaces: lead.id, object_id: cedar.node_id})

    [a, b] = decisions

    {:ok, _} =
      Ledger.transact({:system, :test}, "Conflict", fn _ ->
        {:ok,
         Repo.insert!(%Conflict{
           fact_a_id: a.id,
           fact_b_id: b.id,
           project_id: s.triage.id,
           status: :open
         })}
      end)

    {:ok, _} =
      Ledger.transact({:system, :test}, "Items", fn _ ->
        {:ok,
         for(
           i <- 1..3,
           do:
             Pending.open!({:system, :test}, %{
               kind: :report,
               summary: "item #{i}",
               project_id: s.triage.id
             })
         )}
      end)

    worker = %{kind: :worker, status: :ended, project_id: s.triage.id}

    session!(
      s.worker,
      Map.merge(worker, %{ticket_ref: "TRI-42", end_reason: :finished, ended_at: ago(now, 3)})
    )

    session!(
      s.worker,
      Map.merge(worker, %{ticket_ref: "TRI-43", end_reason: :hung, ended_at: ago(now, 2)})
    )

    quota = session!(s.pm, %{status: :ended, end_reason: :quota})

    Repo.insert!(%Turn{
      session_id: quota.id,
      project_id: s.triage.id,
      seq: 1,
      by: :owner,
      started_at: ago(now, 5),
      ended_at: ago(now, 4),
      stop_reason: "quota"
    })

    counts = {count(Session), count(McpToken)}
    now = DateTime.utc_now()
    since = Since.build(s.pm, now, :work)
    assert Context.since(s.pm, now, :work) == since

    assert since.from == visit
    person = Enum.find(since.kinds, &(&1.kind == "person"))
    assert person.count == 7

    assert Enum.map(person.newest, & &1.ref) ==
             people |> Enum.reverse() |> Enum.take(5) |> Enum.map(& &1.ref)

    assert %{count: 2} = Enum.find(since.kinds, &(&1.kind == "decision"))

    refute Enum.any?(since.kinds, fn k ->
             Enum.any?(k.newest, &(&1.ref in Enum.map(older, fn f -> f.ref end)))
           end)

    assert [%{ref: ref}] = since.changed
    assert ref == lead.ref
    assert [%{a: a_ref, b: b_ref}] = since.conflicts
    assert {a_ref, b_ref} == {a.ref, b.ref}

    assert [%{ticket_ref: "TRI-42", state: "finished"}, %{ticket_ref: "TRI-43", state: "stuck"}] =
             since.workers

    # The seed also opens triage's handover steps, which are pending too.
    assert Enum.count(since.pending, &(&1.kind == :report)) == 3
    assert [%{seq: 1}] = since.quota_turns
    assert {count(Session), count(McpToken)} == counts

    block = Context.block(s.pm, s.triage, now)
    assert block =~ "## Since you were here"
    assert block =~ "- person: 7 new"
    assert block =~ "Worker TRI-43 stuck (hung)"
  end

  @tag spec: "ontic.runtime.session.req.handoff"
  @tag spec: "ontic.runtime.session.scenario.handoff_after_hang"
  @tag spec: "ontic.runtime.session.scenario.no_handoff_after_idle"
  test "after a hang the block hands off the interrupted turn, and after an idle end omits handoff",
       %{seeded: s, now: now} do
    previous =
      session!(s.pm, %{
        status: :ended,
        end_reason: :hung,
        started_at: ~U[2026-12-04 06:41:00.000000Z],
        ended_at: ~U[2026-12-04 09:40:00.000000Z]
      })

    for seq <- 1..4 do
      started =
        if seq == 4, do: ~U[2026-12-04 09:10:00.000000Z], else: ~U[2026-12-04 07:00:00.000000Z]

      Repo.insert!(%Turn{session_id: previous.id, seq: seq, by: :owner, started_at: started})
    end

    Records.apply!(previous, {:tools, %{turn_seq: 4, tools: ["Bash"]}})

    block = Context.block(s.pm, s.triage, now, previous: previous)
    assert block =~ "## Handoff"
    assert block =~ "ended as hung in turn 4, which started at 09:10, with Bash in flight."

    assert block =~
             "Your previous session is the #{Harness.label(:claude)} session started 06:41; read it with conversations_read if you need it."

    idle =
      session!(s.pm, %{
        status: :ended,
        end_reason: :idle,
        started_at: ~U[2026-12-04 06:41:00.000000Z]
      })

    assert Context.handoff(idle) == nil
    idle_block = Context.block(s.pm, s.triage, now, previous: idle)
    refute idle_block =~ "## Handoff"
    assert idle_block =~ "Your previous session is the Claude session started 06:41"
  end

  @tag spec: "ontic.runtime.session.req.context_block"
  test "a repo project's brief names its checkout read only and its board, from records alone",
       %{seeded: s, now: now} do
    # Neither folder exists: the lines come from the project and board records.
    u = System.unique_integer([:positive])
    work_repo = "/nowhere/ctx-#{u}/cedar"
    personal_root = "/nowhere/ctx-#{u}/home"
    under_personal = Path.join(personal_root, "notes")

    put_env(Ontic.Bw, boards: [{work_repo, :work}, {personal_root, :personal}])

    {:ok, work} =
      Ontic.Projects.create(:owner, %{
        name: "Cedar #{u}",
        domain: :work,
        workdir: work_repo,
        repo_key: "northwind/cedar-#{u}"
      })

    {:ok, tucked} =
      Ontic.Projects.create(:owner, %{
        name: "Tucked #{u}",
        domain: :work,
        workdir: under_personal,
        repo_key: "octocat/notes-#{u}"
      })

    block = Context.block(s.pm, work, now)
    assert block == Context.block(s.pm, work, now)

    assert block =~
             "go there.\nRepo: #{work_repo}. Read files and run quick read-only checks directly.\n" <>
               "Beadwork board: #{work_repo} (read tickets with bw_list and bw_show)."

    # A work session never sees a folder under a personal board; a personal
    # one sees the checkout, and no board line where no board is listed.
    refute Context.block(s.pm, tucked, now) =~ personal_root
    personal = Context.block(s.chief, tucked, now, domain: :personal)
    assert personal =~ "Repo: #{under_personal}. Read files"
    refute personal =~ "Beadwork board:"

    refute Context.block(s.pm, s.triage, now) =~ "Repo: "
  end
end
