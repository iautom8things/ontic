defmodule Ontic.Fleet.Copies.TeardownTest do
  # The whole verdict before a temporary machine ends, beside its files.
  # The fact sync has one process and one name, so no two of its files run at once.
  use Ontic.DataCase, async: true, group: :fact_sync

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_teardown"

  import Ecto.Query, only: [from: 2]
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{
    ExternalSessions,
    FleetStub,
    Instances,
    Ledger,
    Ontology,
    Paths,
    Pending,
    Repo,
    TestEnv
  }

  alias Ontic.Fleet.Copies.{Check, Kept, Own, Preparing, Receipts, Teardown}
  alias Ontic.Evals.{Experiment, Suite, Trial}
  alias Ontic.Events.{Source, Subscription, Wish}
  alias Ontic.Fleet.{FactSync, Outbox, Served, Store}
  alias Ontic.Harness.Antigravity
  alias Ontic.Repos.Catalog
  alias Ontic.Runtime.Inbox
  alias Ontic.Schedules.Schedule
  alias Ontic.Sessions.Turn
  alias Ontic.Usage.ForLink
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Worker
  alias OnticWeb.LinkedTeardown

  @both [:work, :personal]
  @check __MODULE__.Check

  setup do
    seeded = Ontic.ToolsHelpers.seed!()
    FleetStub.use_stub!()
    root = Ontic.TestTmp.dir!("teardown")
    TestEnv.put(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, Path.join(root, "state")))
    TestEnv.put(ExternalSessions, home: root)
    TestEnv.put(Antigravity, home: Path.join(root, ".gemini"))
    TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)
    TestEnv.put(Check, name: @check)
    FleetStub.peer!("annex", %{status: :online, allowed_domains: @both})
    Served.learn("annex", ["work,personal"])
    Served.learn_keeps("annex", ["yes"])
    link!()
    start_supervised!({Task.Supervisor, name: __MODULE__.Tasks})
    start_supervised!({Check, name: @check, callers: [self()], tasks: __MODULE__.Tasks})
    {:ok, s: seeded, root: root}
  end

  defp link! do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: @both}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp prepare! do
    :ok = Preparing.start()
    assert eventually(fn -> Check.status().commits != nil end)
  end

  # The other machine has read its copies and the use here.
  defp prepared! do
    prepare!()
    %{check: id} = Check.wanted("annex")
    :ok = Check.answer("annex", id, [], %{after: nil, done?: true})
    :ok = Check.used("annex", :skipped)
    :ok = Check.has("annex", Own.here(@both))
    records!()
  end

  # The other machine has every record there is now.
  defp records! do
    case Receipts.waiting("annex", @both, Map.keys(Receipts.kinds())) do
      [] ->
        :ok

      rows ->
        receipts = Enum.map(rows, &Map.take(&1, [:kind, :key, :version, :sha256]))
        assert Receipts.confirm("annex", @both, receipts) == length(rows)
        records!()
    end
  end

  defp kinds(groups), do: groups |> Enum.map(& &1.kind) |> Enum.sort()

  test "it is off until the machine is prepared, and safe when nothing would be lost" do
    assert %{state: :off, waits: [], lost: []} = Teardown.status()
    prepared!()

    assert %{state: :safe, to: ["annex"], waits: [], lost: [], since: %DateTime{}} =
             Teardown.status()

    Served.learn_keeps("annex", ["no"])
    assert %{state: :safe, to: []} = Teardown.status()
  end

  @tag spec: "ontic.platform.copy_live"
  test "timers, routines and subscriptions that still run would end, and finished ones do not count",
       %{s: s} do
    session = session!(s.pm, %{status: :idle, turn: 0})
    now = DateTime.utc_now()
    watch = %Watch{kind: :timer, target_type: :agent, target_id: s.pm.id, domain: :work}

    for {label, status} <- [{"Look at the crane", :active}, {"Old", :done}] do
      Repo.insert!(%{
        watch
        | label: label,
          status: status,
          next_run_at: now,
          created_by_session_id: session.id
      })
    end

    for {name, on?} <- [{"Morning round", true}, {"Paused round", false}] do
      Repo.insert!(%Schedule{
        name: name,
        prompt: "Look",
        agent_id: s.pm.id,
        domain: :work,
        cron: "0 9 * * *",
        enabled: on?,
        next_run_at: now
      })
    end

    source =
      Repo.insert!(%Source{provider: "slack", workspace: "northwind", login: "a", domain: :work})

    for status <- [:active, :ended] do
      Repo.insert!(%Subscription{
        source_id: source.id,
        target_type: :agent,
        target_id: s.pm.id,
        filter: %{},
        status: status
      })
    end

    Repo.insert!(%Wish{
      source_id: source.id,
      machine: "attic",
      wish: "w1",
      asked_at: now,
      filter: %{},
      status: :active
    })

    prepared!()
    assert %{state: :would_lose, lost: lost} = Teardown.status()

    assert Enum.map(lost, & &1.words) == [
             "1 timer or watch that still runs here: Look at the crane.",
             "1 routine that only this machine runs: Morning round.",
             "1 subscription to events that ends here: slack northwind.",
             "1 subscription of other machines that this one reads with its login: slack northwind for attic."
           ]

    # The owner agrees to each name.
    assert [%{"names" => ["Look at the crane"]} | _] = LinkedTeardown.answer()["lost"]
  end

  @tag spec: "ontic.platform.copy_live"
  test "a project, agent or eval suite that no other machine has would be lost", %{s: s} do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Birch", slug: "birch-#{u}", domain: :work})

    agent = fn name, project_id ->
      {:ok, _made} =
        Ontic.Agents.create(:owner, %{
          slug: "#{String.downcase(name)}-#{u}",
          name: name,
          kind: :chat,
          project_id: project_id,
          harness: :claude,
          model: "opus",
          profile: "work",
          permission: :ask
        })
    end

    agent.("Painter", nil)
    agent.("Helper", project.id)
    suite = Repo.insert!(%Suite{name: "crane", folder: "/srv/crane", digest: "d-#{u}"})

    task =
      Repo.insert!(%Ontic.Evals.Task{
        suite_id: suite.id,
        name: "lift",
        role: :known_same,
        path: "a",
        digest: "d"
      })

    experiment =
      Repo.insert!(%Experiment{
        task_id: task.id,
        main_check: "a",
        title: "Lift it",
        harness: :claude,
        model: "opus",
        profile: "work",
        agent_id: s.pm.id
      })

    side =
      Repo.insert!(%Ontic.Evals.Side{
        experiment_id: experiment.id,
        name: :today,
        text_path: "a",
        text_digest: "d",
        launch_digest: "d"
      })

    prepared!()
    none = %{"projects" => [], "agents" => [], "suites" => []}
    :ok = Check.has("annex", none)
    words = fn -> Enum.map(Teardown.status().lost, & &1.words) end

    assert words.() == [
             "1 project that only this machine has, with the agents and their instructions: Birch.",
             "1 agent that only this machine has, with the instructions: Painter."
           ]

    Repo.insert!(%Trial{
      pair: 1,
      experiment_id: experiment.id,
      task_id: task.id,
      side_id: side.id,
      status: :ended
    })

    assert List.last(words.()) =~ "1 eval suite with results that only this machine has: crane."

    :ok = Check.has("annex", Own.here(@both))
    assert %{state: :safe, lost: []} = Teardown.status()

    # Of one that Ontic set up or that leads a project, another text counts only when the owner
    # wrote it.
    lead = Ontic.Agents.get("helper-#{u}")
    {:ok, _led} = Ontic.Projects.update(:owner, project, %{lead_agent_id: lead.id})
    there = Own.here(@both)
    slugs = ["painter-#{u}", "worker", lead.slug]
    there = Enum.reduce(slugs, there, &put_in(&2, ["instructions", &1], "another"))
    :ok = Check.has("annex", there)
    assert words.() == ["1 agent whose instructions differ here: Painter."]
    {:ok, _edited} = Ontic.Agents.update(:owner, lead, %{instructions: "Keep it short."}, 1)
    assert [both] = words.()
    assert both =~ "2 agents whose instructions differ here"
    assert both =~ lead.name
  end

  @tag spec: "ontic.platform.copy_live"
  test "it waits for the other machine to say what it has" do
    prepare!()
    %{check: id} = Check.wanted("annex")
    :ok = Check.answer("annex", id, [], %{after: nil, done?: true})
    :ok = Check.used("annex", :skipped)
    records!()

    assert %{state: :copying, lost: [], waits: [%{kind: :untold, words: words}]} =
             Teardown.status()

    assert words == "annex has yet to say which projects and agents it has."
    :ok = Check.has("annex", Own.here(@both))
    assert %{state: :safe} = Teardown.status()
  end

  test "a thread whose record is not there yet keeps the machine at copying" do
    prepared!()
    assert %{state: :safe} = Teardown.status()

    {:ok, thread} =
      Ontic.Threads.create_standalone(%{title: "Order the paint", harness: "claude"}, by: :owner)

    assert %{state: :copying, left: %{records: 1}, lost: []} = Teardown.status()

    # An older Ontic asks for the kinds it knows, and never gets this one.
    :ok = Check.takes("annex", ["turn_use"])
    assert %{state: :copying, waits: [%{kind: :older, words: words}]} = Teardown.status()
    assert words =~ "Update annex first."

    :ok = Check.takes("annex", Map.keys(Receipts.kinds()))
    records!()
    assert %{state: :safe, waits: []} = Teardown.status()

    {:ok, _thread} = Ontic.Threads.update(thread, %{title: "Order more paint"})
    assert %{state: :copying} = Teardown.status()
  end

  test "a look at Git from before the question does not count", %{root: root} do
    prepared!()
    assert %{state: :safe} = Teardown.status()
    repo = Path.join(root, "birch")
    {_out, 0} = System.cmd("git", ["init", "-q", "-b", "main", repo])
    File.write!(Path.join(repo, "a.txt"), "not committed")
    Catalog.put_for_test(%{repo_key: "birch", display_name: "birch", domain: :work, path: repo})

    # The last look is not a minute old, so without the question it stands.
    assert %{state: :safe, looking: false} = Teardown.status()
    since = DateTime.utc_now()
    assert %{state: :copying, looking: true, waits: [%{words: words}]} = Teardown.status(since)
    assert words == "Ontic looks once more for commits and files that are only here."
    assert eventually(fn -> not Teardown.status(since).looking end)
    assert %{state: :would_lose, lost: [%{kind: :changes}]} = Teardown.status(since)
  end

  describe "the owner retires it" do
    setup %{root: root} do
      repo = Path.join(root, "birch")
      git!(root, ["init", "-q", "-b", "main", repo])
      git!(repo, ["commit", "-q", "--allow-empty", "-m", "Start"])

      trees =
        for name <- ~w(moon reef) do
          tree = Path.join(root, name)
          git!(repo, ["worktree", "add", "-q", "-b", name, tree])
          tree
        end

      {:ok, repo: repo, trees: trees}
    end

    defp git!(dir, args) do
      who = [
        "-c",
        "user.name=Jo",
        "-c",
        "user.email=jo@example.com",
        "-c",
        "commit.gpgsign=false"
      ]

      {_out, 0} = System.cmd("git", who ++ ["-C", dir | args], stderr_to_stdout: true)
    end

    # As the page does: it asks again with the time it got until the later look is done.
    defp retire(accept) do
      tap = %{"set" => "retire", "accept" => accept}
      assert {:ok, %{"since" => since}} = LinkedTeardown.run(tap, "annex")
      tap = Map.put(tap, "since", DateTime.to_iso8601(since))

      ask = fn -> tap |> LinkedTeardown.run("annex") |> elem(1) end
      assert eventually(fn -> ask.()["since"] == nil end)
      ask.()
    end

    test "only after a look that began later, and once", ctx do
      prepared!()
      assert %{"state" => :retired, "retired" => %{by: "annex", at: at}} = retire([])
      assert %{"state" => :retired, "retired" => %{at: ^at}} = LinkedTeardown.answer()
      again = %{"set" => "retire", "accept" => []}
      assert {:ok, %{"retired" => %{at: ^at}}} = LinkedTeardown.run(again, "annex")
      assert Ontic.Ops.Quiet.draining?()

      assert {:ok, %{"state" => :off, "retired" => nil}} = LinkedTeardown.run(%{"set" => "stop"})
      refute Ontic.Ops.Quiet.draining?()

      prepared!()
      Catalog.put_for_test(%{repo_key: "b", display_name: "b", domain: :work, path: ctx.repo})
      assert %{"state" => :would_lose, "retired" => nil} = retire([])
      # Its own page cannot, since it writes nothing where the copies are.
      assert {:error, _why} = LinkedTeardown.run(again)
    end

    test "a line is lost only as the owner saw it, by its names too", ctx do
      [moon, reef] = ctx.trees
      Catalog.put_for_test(%{repo_key: "b", display_name: "b", domain: :work, path: ctx.repo})
      File.write!(Path.join(moon, "a.txt"), "not committed")
      prepared!()
      assert %{"state" => :would_lose, "lost" => seen} = LinkedTeardown.answer()
      marks = Enum.map(seen, & &1["mark"])

      assert %{"state" => :would_lose} = retire(tl(marks))

      # One went and another came, so the count is the same.
      File.rm!(Path.join(moon, "a.txt"))
      File.write!(Path.join(reef, "a.txt"), "not committed")
      assert %{"state" => :would_lose, "lost" => lost} = retire(marks)
      assert length(lost) == length(seen)

      # The same branch with one more commit.
      git!(ctx.repo, ["commit", "-q", "--allow-empty", "-m", "More"])
      assert %{"state" => :would_lose, "lost" => lost} = retire(Enum.map(lost, & &1["mark"]))

      assert %{"state" => :retired} = retire(Enum.map(lost, & &1["mark"]))
    end
  end

  test "what waits for the owner or for work to start again would be lost", %{s: s} do
    session = session!(s.pm, %{status: :idle, turn: 0})
    prepared!()

    {:ok, _hold} =
      Ledger.transact({:system, :runtime}, "A hold and a worker", fn _change ->
        hold = %{kind: :hold, summary: "Delete the old bucket"}

        queued = %Worker{
          ticket_ref: "bw-9",
          repo: "/srv/birch",
          status: :queued,
          queued_at: DateTime.utc_now()
        }

        Repo.insert!(queued)
        {:ok, Pending.open!({:system, :runtime}, hold)}
      end)

    {:ok, _row} = Inbox.put(session.id, %{message_id: "late", by: :owner, text: "One more thing"})
    message!(session, nil)

    records!()
    assert %{state: :would_lose, waits: [], lost: lost} = Teardown.status()
    assert kinds(lost) == [:hold, :message, :outbox_parked, :worker]
    words = Enum.map_join(lost, "\n", & &1.words)
    assert words =~ "It waits for your answer: Delete the old bucket"
    assert words =~ "1 message to agents here"
    assert words =~ "1 message to annex, which you have yet to allow."
    assert words =~ "1 worker in the queue"

    message!(session, DateTime.utc_now())
    assert %{state: :copying, waits: [%{kind: :outbox, count: 1}]} = Teardown.status()
  end

  defp message!(session, next) do
    Repo.insert!(%Outbox{
      message_id: "msg-" <> Ecto.UUID.generate(version: 7),
      sender_session_id: session.id,
      sender_agent_id: session.agent_id,
      sender_name: "Triage PM",
      sender_domain: :work,
      target_instance: "annex",
      target_ref: "env-pm",
      via: "messages.send",
      body: "Hello",
      next_attempt_at: next,
      expires_at: DateTime.add(DateTime.utc_now(), 1, :hour)
    })
  end

  test "copies that this machine keeps for another one would go with it" do
    prepared!()

    Repo.insert!(%Kept{
      machine: "oldbox",
      kind: "transcript",
      key: "claude:1",
      domain: :work,
      version: "5000000",
      sha256: "x",
      body: "{}",
      at: DateTime.utc_now()
    })

    assert %{state: :would_lose, lost: [%{kind: :kept_here, words: words}]} = Teardown.status()
    assert words == "The copies of oldbox that this machine keeps, 5 MB."
  end

  test "a domain that no machine keeps is named with its sessions", %{s: s} do
    session!(s.pm, %{status: :idle, turn: 0, domain: :work})
    Served.learn_keeps("annex", ["no"])
    prepare!()
    assert %{state: :would_lose, lost: lost} = Teardown.status()
    assert %{about: :work, words: words} = Enum.find(lost, &(&1.kind == :uncovered_sessions))

    assert words =~ "1 Work session"
  end

  test "it waits until the other machine has the use of the last turn", %{s: s} do
    prepare!()
    %{check: id} = Check.wanted("annex")
    :ok = Check.answer("annex", id, [], %{after: nil, done?: true})
    :ok = Check.has("annex", Own.here(@both))
    assert %{state: :copying, waits: [%{kind: :usage, about: "annex"}]} = Teardown.status()
    Store.update("annex", &%{&1 | status: :offline, last_seen_at: DateTime.utc_now()})
    assert %{waits: [%{kind: :away, words: "annex is away. Last heard" <> _}]} = Teardown.status()
    :ok = Check.used("annex", %{at: nil, link: nil})
    # It has everything, so nothing waits for it.
    assert %{state: :safe} = Teardown.status()

    session = session!(s.pm, %{status: :idle, turn: 0})
    now = DateTime.utc_now()

    turn =
      Repo.insert!(%Turn{
        session_id: session.id,
        seq: 1,
        by: :owner,
        started_at: now,
        ended_at: now
      })

    refute ForLink.read?(%{at: nil, link: nil})
    :ok = Ontic.Usage.Entries.add!(session, %{"input" => 5, "model" => "m"}, now)
    Repo.update_all(from(t in Turn, where: t.id == ^turn.id), set: [usage_counted: "live"])
    refute ForLink.read?(%{at: nil, link: nil})
    refute ForLink.read?(%{at: DateTime.add(now, -1), link: nil})
    assert ForLink.read?(%{at: DateTime.add(DateTime.utc_now(), 1), link: nil})
  end

  describe "facts" do
    setup %{s: s, root: root} do
      {:ok, %{fact: _fact}} =
        Ontology.assert(:owner, %{
          subject_id: s.triage.node_id,
          project_id: s.triage.id,
          predicate: "note",
          value: "The tide table is right"
        })

      {:ok, standing: Path.join(root, "standing.json")}
    end

    defp stands!(ctx, row) do
      File.write!(
        ctx.standing,
        Jason.encode!([Map.merge(%{project: ctx.s.triage.id, machine: "annex"}, row)])
      )

      TestEnv.put(FactSync, on: true, file: ctx.standing)
      start_supervised!({FactSync, callers: [self()]})
      status = Teardown.status()
      stop_supervised!(FactSync)
      for one <- status.waits ++ status.lost, one.kind in [:facts, :facts_lost], do: one
    end

    test "count once the other machine has them all", ctx do
      prepared!()
      later = DateTime.add(DateTime.utc_now(), 60)
      before = DateTime.add(DateTime.utc_now(), -60)

      assert [%{kind: :facts_lost, words: words}] =
               for(one <- Teardown.status().lost, one.about == ctx.s.triage.slug, do: one)

      assert words =~ "Facts are not shared between machines here."

      assert [] = about(ctx, stands!(ctx, %{state: :same, held: %{}, at: later}))
      assert [%{kind: :facts}] = about(ctx, stands!(ctx, %{state: :same, held: %{}, at: before}))

      assert [%{kind: :facts_lost, count: 2}] =
               about(ctx, stands!(ctx, %{state: :held, held: %{"secret" => 2}, at: later}))

      assert [%{kind: :facts_lost, words: words}] =
               about(ctx, stands!(ctx, %{state: :apart, reason: :none, held: %{}, at: nil}))

      assert words =~ "annex does not have this project."
    end

    test "that belong to no project are named, without what Ontic wrote about an artifact" do
      prepare!()
      alone = fn -> Enum.filter(Teardown.status().lost, &(&1.kind == :facts_alone)) end
      assert alone.() == []
      {:ok, node} = Ontology.create_node(:owner, %{kind: :decision, name: "Fence", domain: :work})
      {:ok, page} = Ontology.create_node(:owner, %{kind: :artifact, name: "Plan", domain: :work})
      {:ok, agent} = Ontology.create_node(:owner, %{kind: :agent, name: "Painter", domain: :work})
      said = %{subject_id: node.id, predicate: "status", value: "green"}
      made = %{subject_id: page.id, predicate: "made_by", object_id: agent.id}
      {:ok, _} = Ontology.assert(:owner, made)
      assert alone.() == []
      {:ok, _} = Ontology.assert(:owner, said)
      assert [%{count: 1, words: words, items: [%{name: "Fence"}]}] = alone.()
      assert words =~ "1 fact that belongs to no project"
      assert words =~ "Fence."
      {:ok, _} = Ontology.assert(:owner, %{said | value: "blue"})
      assert [%{count: 2, items: [_fence], words: words}] = alone.()
      assert words =~ "2 facts that belong to no project"
    end

    defp about(ctx, groups), do: Enum.filter(groups, &(&1.about == ctx.s.triage.slug))
  end
end
