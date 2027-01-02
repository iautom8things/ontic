defmodule Ontic.Tools.StatusToolsTest do
  # The status family reads the database alone: two calls over the same
  # state with the same now answer the same, and a call starts nothing and
  # writes no change.
  use Ontic.DataCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers

  alias Ontic.{Agents, Ledger, Ontology, Pending, Projects, Repo, Tools}
  alias Ontic.Ontology.Node
  alias Ontic.Tools.Context

  setup :clean_secrets

  setup do
    seeded = seed!()

    for _ <- 1..3, do: session!(seeded.pm)

    for ticket <- ["ont-1", "ont-2"],
        do:
          session!(seeded.worker, %{
            kind: :worker,
            ticket_ref: ticket,
            project_id: seeded.triage.id
          })

    {:ok, _} =
      Ledger.transact(:owner, "Five open items", fn _change ->
        {:ok,
         for n <- 1..5 do
           Pending.open!(:owner, %{
             kind: :report,
             summary: "Report #{n}",
             project_id: seeded.triage.id
           })
         end}
      end)

    seeded
  end

  @tag spec: "ontic.tools.waiting_counts_own_items"
  test "waiting reads a question from its hold with or without an open pending item", %{pm: pm} do
    session = session!(pm)
    row = %{agent_id: pm.id, session_id: session.id, project_id: session.project_id}
    text = "Which workspace should I use? " <> String.duplicate("á", 210)
    raw = String.replace(text, " ", "\u2028\u2029\u0085")
    suffix = " (and 1 more)"
    preview = String.slice(text, 0, 199 - String.length(suffix)) <> "…" <> suffix

    call = %{
      tool: "AskUserQuestion",
      questions: [%{"question" => raw}, %{"question" => "When?"}]
    }

    {:ok, hold} = Ontic.Holds.open_question(row, call, "request")
    item = Ontic.RuntimeCase.hold_item(hold)
    refute item.summary =~ raw
    refute hold.target =~ raw

    assert {:ok, waiting} = Tools.call(ctx(session), "status.waiting", %{})
    assert Ontic.Holds.display_target(hold) == raw <> suffix
    assert String.length(preview) == 200
    assert Enum.find(waiting.items, &(&1.id == item.id)).summary == preview
    refute Enum.any?(waiting.holds, &(&1.ref == hold.ref))

    {:ok, _} =
      Ledger.transact(:owner, "Dismiss the pending item", fn change ->
        {:ok, Pending.settle!(change, item, "Dismissed")}
      end)

    assert {:ok, standalone} = Tools.call(ctx(session), "status.waiting", %{})
    assert standalone.waiting == waiting.waiting
    assert Enum.find(standalone.holds, &(&1.ref == hold.ref)).target == preview
  end

  @tag spec: ["ontic.tools.waiting_counts_own_items", "ontic.domains.req.scoped_reads"]
  test "a work caller reads what waits without a project only when it is known to be of work",
       c do
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)
    personal = env_project!()
    operator = Agents.get("operator")
    work = %{project_id: nil, harness: :claude, profile: "work", domain: :work}
    home = %{work | profile: "home", domain: :personal}

    {:ok, own_thread} =
      Ontic.Threads.create_standalone(%{title: "Garden", harness: :claude, profile: "home"},
        by: :owner
      )

    {:ok, %{fact: secret}} =
      Ontology.assert(:owner, %{
        subject_id: personal.node_id,
        predicate: "note",
        value: "water the beans",
        project_id: personal.id
      })

    [work_agent, home_agent] =
      for profile <- ["work", "home"] do
        {:ok, %{agent: agent}} =
          Agents.create(:owner, %{
            slug: "gardener-#{profile}",
            name: "Gardener #{profile}",
            kind: :chat,
            harness: :claude,
            model: "opus",
            profile: profile,
            permission: :ask
          })

        agent
      end

    crossing = %{"sender_domain" => "work", "target_domain" => "personal"}

    shown = [
      waits!("work project", session!(c.pm), c.triage.id),
      waits!("operator at work", session!(operator, work), nil),
      waits!("chief at work", session!(c.chief, work), nil),
      waits!("agent at work", session!(work_agent, work), nil)
    ]

    hidden = [
      waits!("personal project", session!(c.pm, work), personal.id),
      waits!("operator at home", session!(operator, home), nil),
      waits!("agent at home", session!(home_agent, home), nil),
      waits!(
        "work login, personal project",
        session!(c.pm, %{work | project_id: personal.id}),
        nil
      ),
      waits!(
        "operator, personal thread",
        session!(operator, Map.put(work, :thread_id, own_thread.id)),
        nil
      ),
      waits!("personal fact", session!(operator, work), nil, cites: [secret.id]),
      waits!("crossing", session!(c.pm, work), nil, kind: :cross_domain, payload: crossing),
      waits!("operator crossing", session!(operator, work), nil, payload: crossing),
      waits!("from nobody", nil, nil)
    ]

    # Its agent is of a work project, so a link for work alone lists it, as Home does over it.
    at_home = [waits!("project agent at home", session!(c.pm, home), nil)]

    read = fn {:ok, answer} ->
      for(i <- answer.items, do: i.id) ++ for(h <- answer.holds, do: h.ref)
    end

    link = fn opts -> read.(Tools.Status.for_link(:waiting, %{}, DateTime.utc_now(), opts)) end

    for ids <- [
          read.(Tools.call(ctx(session!(c.pm)), "status.waiting", %{})),
          link.(work_only: true)
        ] do
      for {name, its} <- shown, id <- its, do: assert(id in ids, "#{name} is missing")
      for {name, its} <- hidden ++ at_home, id <- its, do: refute(id in ids, "#{name} leaks")
    end

    # A link for work alone leaves out Ontic's own agents, as Home does over it, unless this
    # machine serves work alone.
    [project, operators, chiefs, agents] = Enum.map(shown, &elem(&1, 1))

    for domains <- [[:work], [:work, :personal]],
        opts <- [[work_only: true, link: :work], [link: :work]] do
      Ontic.ToolsHelpers.put_env(Ontic.Instances.Config, domains: domains)
      ids = link.(opts)
      for id <- project ++ agents, do: assert(id in ids)
      for id <- operators ++ chiefs, do: assert(id in ids == (domains == [:work]))
      for {name, its} <- hidden, id <- its, do: refute(id in ids, "#{name} leaks")
    end

    # The owner and a personal caller read all of it.
    for ids <- [
          read.({:ok, Tools.Status.waiting(Tools.Status.owner(DateTime.utc_now()))}),
          link.([])
        ],
        {name, its} <- shown ++ hidden ++ at_home,
        id <- its,
        do: assert(id in ids, "#{name} is missing for the owner")
  end

  # A card, a hold of its own and a hold with its item, as `{name, [item id, hold ref, item id]}`.
  defp waits!(name, session, project_id, attrs \\ []) do
    agent_id = session && session.agent_id
    session_id = session && session.id
    row = %{agent_id: agent_id, project_id: project_id}

    hold = fn n ->
      struct!(
        Ontic.Holds.Hold,
        Map.merge(row, %{
          n: n,
          ref: Ontic.Holds.Hold.ref(n),
          kind: :ask,
          target: name,
          status: :pending,
          session_id: session_id
        })
      )
      |> struct!(attrs)
      |> Repo.insert!()
    end

    open = fn kind, refs ->
      Pending.open!(:owner, Map.merge(row, %{kind: kind, summary: name, refs: refs}))
    end

    {:ok, {_change, ids}} =
      Ledger.transact({:system, :test}, "What waits", fn _change ->
        n = System.unique_integer([:positive]) + 800_000
        alone = hold.(n)
        backed = hold.(n + 1_000_000)
        refs = %{"session_id" => session_id}
        # What only the hold knows, its item does not tell.
        card = if attrs == [], do: [open.(:report, refs).id], else: []
        {:ok, [alone.ref, open.(:hold, Map.put(refs, "hold_id", backed.id)).id | card]}
      end)

    {name, ids}
  end

  @tag spec: "ontic.tools.status_deterministic"
  test "every status tool is deterministic for a fixed now, respects now on workers, and writes no change",
       ctx do
    session = session!(ctx.pm)
    context = ctx(session, DateTime.add(DateTime.utc_now(), 1, :hour))
    changes = count("changes")
    sessions = count("sessions")

    for {name, args} <- [
          {"status.waiting", %{}},
          {"status.agents", %{}},
          {"status.workers", %{}},
          {"status.sessions", %{}},
          {"status.threads", %{}},
          {"status.threads", %{"q" => "Fix", "status" => "all"}},
          {"status.since", %{"since" => "2026-12-01T00:00:00Z"}},
          {"status.project", %{"project" => "triage"}}
        ] do
      assert {:ok, first} = Tools.call(context, name, args)
      assert {:ok, ^first} = Tools.call(context, name, args)
    end

    assert {:ok, %{waiting: 7, by_kind: %{"report" => 5, "handover_step" => 2}}} =
             Tools.call(context, "status.waiting", %{})

    an_hour_ago = DateTime.add(DateTime.utc_now(), -1, :hour)
    assert {:ok, %{workers: []}} = Tools.call(ctx(session, an_hour_ago), "status.workers", %{})
    assert {:ok, %{workers: [_, _]}} = Tools.call(context, "status.workers", %{})
    assert count("changes") == changes
    assert count("sessions") == sessions
  end

  @tag spec: "ontic.tools.status_sessions"
  test "status.sessions names each session's agent, project and title, and caps only the ended",
       ctx do
    {:ok, thread} = Ontic.Threads.create(ctx.triage, %{title: "Fix login"}, by: :owner)

    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker", fn _change ->
        {:ok,
         Repo.insert!(%Ontic.Workers.Worker{
           ticket_ref: "ont-1",
           title: "Fix the poller",
           project_id: ctx.triage.id,
           repo: "octocat/triage",
           harness: :claude,
           model: "opus",
           profile: "work",
           status: :started
         })}
      end)

    in_thread = session!(ctx.pm, %{thread_id: thread.id})
    side = session!(ctx.pm, %{kind: :side_chat})
    now = DateTime.utc_now()

    for n <- 1..3 do
      session!(ctx.pm, %{
        status: :ended,
        end_reason: :idle,
        ended_at: DateTime.add(now, -n, :minute)
      })
    end

    me = session!(ctx.pm)
    call = &Tools.call(ctx(me, DateTime.add(now, 1, :minute)), "status.sessions", &1)

    assert {:ok, %{live: live, ended: [newest, _], total_ended: 3, truncated: true} = all} =
             call.(%{"limit" => 2})

    assert all.total_live == length(live)
    assert DateTime.compare(newest.ended_at, DateTime.add(now, -1, :minute)) == :eq

    by_id = Map.new(live, &{&1.id, &1})

    assert %{agent: "Triage PM", agent_slug: "triage-pm", project: "triage", title: "Fix login"} =
             by_id[in_thread.id]

    assert by_id[in_thread.id].thread_id == thread.id
    refute Map.has_key?(by_id[side.id], :title)

    assert %{"ont-1" => %{title: "Fix the poller"}, "ont-2" => ont_2} =
             Map.new(Enum.filter(live, &(&1.kind == :worker)), &{&1.ticket, &1})

    refute Map.has_key?(ont_2, :title)

    assert {:ok, %{live: [%{id: id}], total_live: 1, ended: [], total_ended: 0}} =
             call.(%{"q" => "fix LOGIN", "status" => "live"})

    assert id == in_thread.id
    assert {:ok, %{live: [], total_live: 0, total_ended: 3}} = call.(%{"status" => "ended"})
    assert call.(%{"agent" => "nobody"}) == {:error, "Unknown agent nobody."}
  end

  @tag spec: "ontic.tools.reads_scoped"
  @tag spec: "ontic.domains.req.scoped_reads"
  test "a work session reaches Ontic's own definitions, and no personal agent with no project",
       ctx do
    [personal, work] =
      for profile <- ["personal", "work"] do
        slug = "loose-#{profile}-#{System.unique_integer([:positive])}"

        {:ok, %{agent: agent}} =
          Agents.create(:owner, %{
            slug: slug,
            name: slug,
            kind: :chat,
            harness: :claude,
            model: "opus",
            profile: profile,
            permission: :ask,
            tools: []
          })

        agent
      end

    pm = ctx(session!(ctx.pm))
    chief = ctx(session!(ctx.chief))
    assert Context.work?(pm)

    listed = fn caller ->
      {:ok, %{agents: agents}} = Tools.call(caller, "status.agents", %{})
      for agent <- agents, do: agent.slug
    end

    built_in = ~w(chief-of-staff operator plain worker helper project-manager)
    helper = Agents.get("helper")
    assert Agents.current_version(helper).profile == "personal"
    refute Agents.Seeds.built_in?(%{helper | kind: :chat})

    refute personal.slug in listed.(pm)
    assert [] == [work.slug, ctx.pm.slug | built_in] -- listed.(pm)
    assert [] == [work.slug, personal.slug] -- listed.(chief)

    for {tool, args} <- [
          {"agents.get", %{}},
          {"agents.update", %{"name" => "Taken"}},
          {"agents.restore_version", %{"version" => 1}}
        ] do
      assert Tools.Agents.call(tool, Map.put(args, "agent", personal.slug), pm) ==
               {:error, "Unknown agent #{personal.slug}."}
    end

    # A change gets past the agent here and stops at the next argument, so no seeded row is written.
    for slug <- [work.slug | built_in] do
      assert {:ok, _} = Tools.Agents.call("agents.get", %{"agent" => slug}, pm)

      assert Tools.Agents.call("agents.update", %{"agent" => slug, "project" => "nowhere"}, pm) ==
               {:error, "Unknown project nowhere."}

      assert Tools.Agents.call("agents.restore_version", %{"agent" => slug}, pm) ==
               {:error, "version is required."}
    end

    assert {:ok, _} = Tools.Agents.call("agents.get", %{"agent" => personal.slug}, chief)
  end

  @tag spec: "ontic.tools.reads_scoped"
  @tag spec: "ontic.domains.req.scoped_reads"
  @tag spec: "ontic.visibility.retired_values_hidden"
  test "status.project, status.since and status.waiting hide personal rows from work sessions and never quote corrected or retired values",
       ctx do
    pm = session!(ctx.pm)
    chief = session!(ctx.chief)
    {:ok, pm_before} = Tools.call(ctx(pm), "status.project", %{"project" => "triage"})
    {:ok, chief_before} = Tools.call(ctx(chief), "status.project", %{"project" => "triage"})

    env = Ontic.ToolsHelpers.env_project!()
    personal = Repo.get!(Node, env.node_id)

    {:ok, %{fact: link}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.triage.node_id,
        predicate: "relates_to",
        object_id: personal.id,
        project_id: ctx.triage.id
      })

    {:ok, dentist} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Dentist Friday",
        domain: :personal,
        project_id: ctx.triage.id
      })

    {:ok, %{fact: note}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.triage.node_id,
        predicate: "note",
        value: "poll every CANARY-CORRECTED minutes",
        project_id: ctx.triage.id
      })

    {:ok, _} =
      Ledger.transact(:owner, "Opened personal conflict", fn _ ->
        {:ok,
         [
           Pending.open!(:owner, %{
             kind: :conflict,
             summary: "Triage relates to Agent environment (#{link.ref})?",
             refs: %{"fact_a_id" => link.id},
             project_id: ctx.triage.id
           }),
           Pending.open!(:owner, %{
             kind: :conflict,
             summary: "Triage note: poll every CANARY-CORRECTED minutes, or 5?",
             refs: %{"fact_a_id" => note.id},
             project_id: ctx.triage.id
           })
         ]}
      end)

    {:ok, %{fact: corrected}} =
      Ontology.correct(:owner, note.id, %{value: "poll every 5 minutes"})

    {:ok, gone} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "CANARY-RETIRED Person",
        project_id: ctx.triage.id
      })

    {:ok, _} = Ontology.retire_node(:owner, gone.id)

    {:ok, pm_now} = Tools.call(ctx(pm), "status.project", %{"project" => "triage"})
    {:ok, chief_now} = Tools.call(ctx(chief), "status.project", %{"project" => "triage"})

    # Work sees the 1 corrected work note + its conflict item, never the personal link or retired node.
    assert {pm_now.standing_facts, pm_now.open_items} ==
             {pm_before.standing_facts + 1, pm_before.open_items + 1}

    assert {chief_now.standing_facts, chief_now.open_items} ==
             {chief_before.standing_facts + 2, chief_before.open_items + 2}

    pm_seen = read_status(ctx(pm))
    chief_seen = read_status(ctx(chief))

    for leak <- ["Agent environment", "Dentist Friday", link.ref, dentist.id, "CANARY"] do
      refute pm_seen =~ leak, "the PM read #{leak}"
    end

    assert pm_seen =~ corrected.ref
    assert pm_seen =~ "conflict on a fact Owner has since corrected."

    refute chief_seen =~ "CANARY"

    for seen <- ["Agent environment", "Dentist Friday", link.ref, dentist.id, corrected.ref] do
      assert chief_seen =~ seen
    end
  end

  defp read_status(context) do
    [
      Tools.call(context, "status.since", %{"since" => "2026-01-01T00:00:00Z"}),
      Tools.call(context, "status.waiting", %{})
    ]
    |> inspect(limit: :infinity, printable_limit: :infinity)
  end
end
