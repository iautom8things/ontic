defmodule OnticWeb.HomeOpsAndTriageTest do
  # Command-Center Home: Live Operations Strip above #home-lead, 4-machine
  # fleet health pills, live PubSub counter updates, By action | By project
  # grouping toggle, safe 1-click batch triage with Undo, and ObjectComponents
  # attribution and action-row budget.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.{
    Agents,
    FakeHarness,
    Holds,
    Ledger,
    Ontology,
    Pending,
    Projects,
    PrWatcher,
    Repo,
    Watches
  }

  alias Ontic.Attention.Row
  alias Ontic.Fleet.Store, as: FleetStore
  alias Ontic.Flows.Run, as: FlowRun
  alias Ontic.Ontology.Fact
  alias Ontic.Pending.Item
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Sessions.Session
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Worker
  alias OnticWeb.Components.HomeOpsComponents
  alias OnticWeb.ObjectComponents

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()

    u = System.unique_integer([:positive])
    pm_ver = Agents.current_version(Agents.get("triage-pm"))

    {:ok, project_a} =
      Projects.create(:owner, %{
        name: "harborview/arrivals #{u}",
        slug: "alpha-ops-#{u}",
        domain: :work
      })

    {:ok, project_b} =
      Projects.create(:owner, %{
        name: "harborview/dispatch #{u}",
        slug: "beta-ops-#{u}",
        domain: :work
      })

    {:ok, %{agent: agent_a}} =
      Agents.create(:owner, %{
        slug: "alpha-pm-#{u}",
        name: "Alpha #{u} PM",
        kind: :chat,
        project_id: project_a.id,
        harness: pm_ver.harness,
        model: pm_ver.model,
        profile: pm_ver.profile,
        permission: pm_ver.permission,
        tools: pm_ver.tools
      })

    {:ok, %{agent: agent_b}} =
      Agents.create(:owner, %{
        slug: "beta-pm-#{u}",
        name: "Beta #{u} PM",
        kind: :chat,
        project_id: project_b.id,
        harness: pm_ver.harness,
        model: pm_ver.model,
        profile: pm_ver.profile,
        permission: pm_ver.permission,
        tools: pm_ver.tools
      })

    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    %{
      u: u,
      project_a: project_a,
      project_b: project_b,
      agent_a: agent_a,
      agent_b: agent_b
    }
  end

  defp item!(kind, summary, refs, opts) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "Home triage test #{kind}", fn _change ->
        {:ok,
         Repo.insert!(%Item{
           kind: kind,
           summary: summary,
           refs: refs,
           project_id: Keyword.get(opts, :project_id),
           agent_id: Keyword.get(opts, :agent_id),
           inserted_at: Keyword.get(opts, :at, DateTime.utc_now())
         })}
      end)

    item
  end

  # The ids of the waiting rows in each answer the traced view has sent.
  defp sent_rows(pid) do
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}
    sent_rows(pid, [])
  end

  defp sent_rows(pid, answers) do
    receive do
      {:trace, ^pid, :send, message, _to} ->
        ids =
          ~r/id=\\?"(waiting-row-[^"\\]+)/
          |> Regex.scan(inspect(message, limit: :infinity, printable_limit: :infinity),
            capture: :all_but_first
          )
          |> Enum.concat()
          |> Enum.uniq()

        sent_rows(pid, if(ids == [], do: answers, else: [ids | answers]))
    after
      0 -> Enum.reverse(answers)
    end
  end

  defp unreviewed_fact!(project, value) do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Node #{value} #{System.unique_integer([:positive])}",
        project_id: project.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: value,
        project_id: project.id
      })

    {:ok, {_change, fact}} =
      Ledger.transact(:owner, "Mark unreviewed", fn _ ->
        {:ok, fact |> Ecto.Changeset.change(review: :unreviewed) |> Repo.update!()}
      end)

    fact
  end

  defp session!(agent, attrs) do
    ver = Agents.current_version(agent)

    Repo.insert!(
      struct!(
        Session,
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: ver.id,
            kind: :chat,
            harness: ver.harness,
            model: ver.model,
            profile: ver.profile,
            domain: :work,
            project_id: agent.project_id,
            status: :idle,
            started_at: DateTime.utc_now()
          },
          attrs
        )
      )
    )
  end

  describe "Live Operations strip & 4-machine fleet health" do
    @tag spec: "ontic.attention.live_operations_strip"
    test "collapses to calm 1-line summary when idle and renders above #home-lead preserving #home-lead + #waiting-on-you",
         %{conn: conn, project_a: project_a, agent_a: agent_a} do
      now = DateTime.utc_now()

      Repo.insert!(%Watch{
        domain: :work,
        kind: :interval,
        status: :active,
        target_type: :agent,
        target_id: agent_a.id,
        project_id: project_a.id,
        interval_seconds: 300,
        next_run_at: DateTime.add(now, 300),
        expires_at: DateTime.add(now, 3600),
        label: "Quiet armed watch"
      })

      {:ok, view, _html} = live(conn, ~p"/")
      render_async(view)

      assert has_element?(view, "#home-live-ops[data-quiet=true]")
      assert has_element?(view, "#live-ops-quiet", "No agent runs")
      assert has_element?(view, "#live-ops-watches", "1 timer set")
      assert has_element?(view, "#live-ops-next-wake")
      assert has_element?(view, "#live-ops-wake-countdown[data-until]")
      # Preserves adjacent hero-over-index geometry (#home-lead + #waiting-on-you)
      assert has_element?(view, "#home-lead + #waiting-on-you")

      # Confirm #home-live-ops appears BEFORE #home-lead in DOM order
      html = render(view)
      {ops_pos, _} = :binary.match(html, ~s(id="home-live-ops"))
      {lead_pos, _} = :binary.match(html, ~s(id="home-lead"))
      assert ops_pos < lead_pos
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "renders active counters with quiet badges, stuck-ink PR cue, and 4-machine fleet pills",
         %{
           conn: conn,
           project_a: project_a,
           agent_a: agent_a,
           u: u
         } do
      now = DateTime.utc_now()

      _pm = session!(agent_a, %{status: :running})

      Repo.insert!(%FlowRun{
        project_id: project_a.id,
        domain: :work,
        title: "Swarm flow #{u}",
        mode: :fan_out_join,
        status: :running
      })

      {:ok, _} =
        Ledger.transact(:owner, "Add worker", fn _ ->
          {:ok,
           Repo.insert!(%Worker{
             ticket_ref: "bw-ops-#{u}",
             title: "Ops worker #{u}",
             repo: "org/ops-#{u}",
             project_id: project_a.id,
             status: :starting,
             domain: :work,
             mode: :ticket
           })}
        end)

      Repo.insert!(%PrWatch{
        repo_slug: "org/ops-#{u}",
        pr_number: 55,
        domain: :work,
        target_kind: :agent,
        target_ref: agent_a.id,
        status: :active,
        checks_state: :failure,
        expires_at: DateTime.add(now, 3600)
      })

      Repo.insert!(%Watch{
        domain: :work,
        kind: :interval,
        status: :active,
        target_type: :agent,
        target_id: agent_a.id,
        project_id: project_a.id,
        interval_seconds: 300,
        next_run_at: DateTime.add(now, 600),
        expires_at: DateTime.add(now, 3600),
        label: "Active ops watch #{u}"
      })

      # Seed 3 remote fleet peers in this async test's isolated Fleet.Store scope
      for peer <- [
            %{
              name: "annex",
              ssh_target: "annex",
              remote_port: 4849,
              ssh_key_path: nil,
              allowed_domains: [:work],
              enabled: true,
              status: :online,
              last_seen_at: now,
              snapshot: %{
                "workers" => [%{"ref" => "rm-9", "title" => "Remote", "state" => "running"}],
                "agents" => []
              }
            },
            %{
              name: "sparebox",
              ssh_target: "sparebox",
              remote_port: 4849,
              ssh_key_path: nil,
              allowed_domains: [:work, :personal],
              enabled: true,
              status: :degraded,
              last_seen_at: now,
              snapshot: %{}
            },
            %{
              name: "minibox",
              ssh_target: "minibox",
              remote_port: 4849,
              ssh_key_path: nil,
              allowed_domains: [:personal],
              enabled: true,
              status: :offline,
              last_seen_at: DateTime.add(now, -300),
              snapshot: %{}
            }
          ] do
        FleetStore.put(peer)
      end

      {:ok, view, _html} = live(conn, ~p"/")
      render_async(view)

      assert has_element?(view, "#home-live-ops[data-quiet=false]")
      assert has_element?(view, "#live-ops-counters .o-live-dot")
      # As many as Your agents and the sidebar say, and the link leads to them.
      working = view |> render() |> LazyHTML.from_fragment()
      count = &(working |> LazyHTML.query(&1) |> LazyHTML.text() |> String.trim())
      assert count.(~s(#live-ops-agents[href="#your-agents"] [data-tone="quiet"])) == "1"
      assert count.("#your-agents header") =~ "1 working"
      assert count.("#rail-machines [data-running]") =~ ~r/\A1\s+working\z/
      assert has_element?(view, "#your-agents li:first-child[data-presence=working]")
      assert has_element?(view, ~s(#live-ops-flows[href="/workers"] [data-tone="quiet"]), "1")
      assert has_element?(view, ~s(#live-ops-workers[href="/workers"] [data-tone="quiet"]), "2")
      assert has_element?(view, ~s(#live-ops-prs[href="/prs"] [data-tone="quiet"]), "1")
      assert has_element?(view, "#live-ops-prs-failing.text-stuck-ink", "1 failing")
      assert has_element?(view, ~s(#live-ops-watches[href="/schedules"] [data-tone="quiet"]), "1")
      assert has_element?(view, "#live-ops-next-wake")

      # Never an orange badge in the Live Operations strip
      refute has_element?(view, ~s(#home-live-ops [data-tone="turn"]))

      # 4-machine fleet health pills
      assert has_element?(view, "#live-ops-fleet")

      assert has_element?(
               view,
               ~s(#live-ops-host-annex[href="/instances?tab=machines&item=annex"][data-status="online"]),
               "1 worker"
             )

      assert has_element?(
               view,
               ~s(#live-ops-host-sparebox[href="/instances?tab=machines&item=sparebox"][data-status="degraded"]),
               "Degraded"
             )

      assert has_element?(
               view,
               ~s(#live-ops-host-minibox[href="/instances?tab=machines&item=minibox"][data-status="offline"]),
               "Offline"
             )
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "updates live counters over PubSub for flows, workers, PR watches, and watches with zero refresh",
         %{conn: conn, project_a: project_a, agent_a: agent_a, u: u} do
      {:ok, view, _html} = live(conn, ~p"/")
      render_async(view)

      assert has_element?(view, "#home-live-ops[data-quiet=true]")

      # 1. Flow starts -> broadcast on test_topic("flows")
      flow =
        Repo.insert!(%FlowRun{
          project_id: project_a.id,
          domain: :work,
          title: "PubSub flow #{u}",
          mode: :sequential,
          status: :running
        })

      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Ontic.Env.test_topic("flows"),
        {:flow_changed, flow.id}
      )

      assert has_element?(view, "#home-live-ops[data-quiet=false]")
      assert has_element?(view, ~s(#live-ops-flows [data-tone="quiet"]), "1")

      # 2. PR watch added -> broadcast on PrWatcher.topic()
      now = DateTime.utc_now()

      Repo.insert!(%PrWatch{
        repo_slug: "org/live-#{u}",
        pr_number: 88,
        domain: :work,
        target_kind: :agent,
        target_ref: agent_a.id,
        status: :active,
        checks_state: :pending,
        expires_at: DateTime.add(now, 3600)
      })

      Phoenix.PubSub.broadcast(Ontic.PubSub, PrWatcher.topic(), {:pr_watch, {:agent, agent_a.id}})
      assert has_element?(view, ~s(#live-ops-prs [data-tone="quiet"]), "1")

      # 3. Watch armed -> broadcast on Watches.topic()
      Repo.insert!(%Watch{
        domain: :work,
        kind: :interval,
        status: :active,
        target_type: :agent,
        target_id: agent_a.id,
        project_id: project_a.id,
        interval_seconds: 300,
        next_run_at: DateTime.add(now, 300),
        expires_at: DateTime.add(now, 3600),
        label: "PubSub watch #{u}"
      })

      Phoenix.PubSub.broadcast(Ontic.PubSub, Watches.topic(), {:watches, {:agent, agent_a.id}})
      assert has_element?(view, ~s(#live-ops-watches [data-tone="quiet"]), "1")

      # 4. Worker queued -> broadcast on "workers"
      {:ok, _} =
        Ledger.transact(:owner, "Queue worker", fn _ ->
          {:ok,
           Repo.insert!(%Worker{
             ticket_ref: "bw-pub-#{u}",
             title: "PubSub worker #{u}",
             repo: "org/ops-#{u}",
             project_id: project_a.id,
             status: :queued,
             domain: :work,
             mode: :ticket
           })}
        end)

      Phoenix.PubSub.broadcast(Ontic.PubSub, "workers", {:workers, :activity, "bw-pub-#{u}"})
      assert has_element?(view, ~s(#live-ops-workers [data-tone="quiet"]), "1")
    end
  end

  describe "By action | By project grouping and safe 1-click batch triage" do
    @tag spec: "ontic.attention.safe_batch_triage"
    test "toggles grouping between By action and By project and shows project attribution in By action mode",
         %{
           conn: conn,
           project_a: project_a,
           project_b: project_b,
           agent_a: agent_a,
           agent_b: agent_b
         } do
      n1 =
        item!(:agent_changed, "Alpha changed", %{},
          project_id: project_a.id,
          agent_id: agent_a.id
        )

      n2 =
        item!(:agent_changed, "Beta changed", %{},
          project_id: project_b.id,
          agent_id: agent_b.id
        )

      {:ok, view, _html} = live(conn, ~p"/")
      render_async(view)

      # #home constrains its implicit grid track to minmax(0, 1fr) so horizontal-scroll strips never widen 390 px Home.
      assert has_element?(view, "#home.grid.min-w-0.grid-cols-1")
      assert has_element?(view, "#waiting-on-you[data-group-by=action]")
      assert has_element?(view, "#waiting-group-by-action[aria-checked=true]")
      assert has_element?(view, "#waiting-group-by-project[aria-checked=false]")

      # In By action mode, open cards display quiet project attribution
      assert has_element?(view, "#object-item-#{n1.id}-project[data-project='#{project_a.name}']")
      assert has_element?(view, "#object-item-#{n2.id}-project[data-project='#{project_b.name}']")

      # Switch to By project
      view |> element("#waiting-group-by-project") |> render_click()

      assert has_element?(view, "#waiting-on-you[data-group-by=project]")
      assert has_element?(view, "#waiting-group-by-project[aria-checked=true]")
      assert has_element?(view, "#waiting-row-item-#{n1.id}[data-group='#{project_a.slug}']")
      assert has_element?(view, "#waiting-row-item-#{n2.id}[data-group='#{project_b.slug}']")

      for project <- [project_a, project_b] do
        label = "#waiting-index [data-group='#{project.slug}'] [title='#{project.name}']"
        assert has_element?(view, "#{label}.wrap-anywhere wbr")
        refute has_element?(view, "#{label}.truncate")
      end

      # Project tag omits redundancy when already grouped by project
      refute has_element?(view, "#object-item-#{n1.id}-project")
    end

    @tag spec: "ontic.attention.home_ticks"
    test "the list opens with its project names, and what comes later sends no other row again",
         %{conn: conn, project_a: project} do
      low = %{"about" => "low_disk"}
      named = item!(:report, "Alpha is full", low, project_id: project.id)
      plain = item!(:report, "Beta is full", low, [])

      {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
      :erlang.trace(view.pid, true, [:send])
      render_patch(view, ~p"/")
      render_async(view)

      assert has_element?(
               view,
               "#object-item-#{named.id}-project[data-project='#{project.name}']"
             )

      [named_row, plain_row] = for item <- [named, plain], do: "waiting-row-item-#{item.id}"

      assert [first | later] = sent_rows(view.pid)
      assert named_row in first and plain_row in first
      refute named_row in List.flatten(later)
      refute plain_row in List.flatten(later)
    end

    @tag spec: "ontic.attention.approval_place"
    test "an approval names its thread and machine, and a delete leads with Deny",
         %{conn: conn, project_a: project_a, agent_a: agent_a} do
      {:ok, _pm} = Projects.Lead.ensure(:owner, project_a)
      project_a = Projects.get_by_slug(project_a.slug, as: :owner)
      {:ok, thread} = Ontic.Threads.create(project_a, %{title: "Clean up branches"})
      session = session!(agent_a, %{status: :waiting, thread_id: thread.id})

      row = %{agent_id: agent_a.id, session_id: session.id, project_id: project_a.id, turn: 1}
      call = &%Ontic.Runtime.Gate.Call{tool: "Bash", command: &1, cwd: "/tmp"}
      {:ok, delete} = Holds.open_tool(row, call.("git push -d origin old"), :remote_delete, "d-1")
      {:ok, spend} = Holds.open_tool(row, call.("buy it"), :spending, "d-2")
      asked = Map.merge(call.("rm -rf /srv/old"), %{input: %{}, tool_use_id: "t"})
      {:ok, ask} = Holds.open_ask(row, asked, "r-1", ~w(allow_once deny), nil, :delete)

      {:ok, view, _html} = live(conn, ~p"/")
      render_async(view)

      for {id, approve, deny} <- [
            {"object-hold-#{delete.ref}", "#object-hold-#{delete.ref}-approve", "primary"},
            {"object-hold-#{spend.ref}", "#object-hold-#{spend.ref}-approve", "secondary"},
            {"object-ask-#{ask.ref}", "#object-ask-#{ask.ref}-allow-once", "primary"}
          ] do
        unless has_element?(view, "##{id}"),
          do:
            view
            |> element("[id$='#{String.replace(id, "object-", "row-")}-open']")
            |> render_click()

        assert has_element?(view, "##{id}-thread[href='/chat/#{thread.id}']", "Clean up branches")
        assert has_element?(view, "##{id}-instance", Ontic.Instances.name())
        assert has_element?(view, "##{id}-deny[data-intent=#{deny}]")
        approves = if deny == "primary", do: "secondary", else: "irreversible"
        assert has_element?(view, approve <> "[data-intent=#{approves}]")
      end
    end

    @tag spec: "ontic.attention.safe_batch_triage"
    test "Thumbs up all N settles only safe reports/digests with 1-click Undo and never touches holds",
         %{conn: conn, project_a: project_a, agent_a: agent_a} do
      f1 = unreviewed_fact!(project_a, "alpha confirmed")
      f2 = unreviewed_fact!(project_a, "beta confirmed")

      r1 = item!(:report, "Safe report 1", %{"fact_ids" => [f1.id]}, project_id: project_a.id)
      r2 = item!(:report, "Safe report 2", %{"fact_ids" => [f2.id]}, project_id: project_a.id)
      d1 = item!(:digest, "Safe digest 3", %{}, project_id: project_a.id)

      # Add an irreversible ask hold that MUST NEVER be batch-approved
      session = session!(agent_a, %{status: :waiting})

      {:ok, hold} =
        Holds.open_ask(
          %{agent_id: session.agent_id, session_id: session.id, project_id: session.project_id},
          %{
            tool: "Bash",
            command: "git push origin main",
            input: %{"command" => "git push origin main"},
            tool_use_id: "tu-home-batch",
            cwd: "/tmp"
          },
          "req-home-batch",
          ["allow_once", "deny"],
          nil
        )

      {:ok, view, _html} = live(conn, ~p"/")
      render_async(view)

      assert has_element?(view, "#att-batch-thumbs", "Thumbs up all 3")
      # Safe batch button is secondary (quiet bordered), never orange irreversible
      assert has_element?(view, "#att-batch-thumbs[data-kind=quiet]")

      view |> element("#att-batch-thumbs") |> render_click()

      # All 3 reports/digests settled and facts confirmed; ask hold completely untouched!
      assert Pending.get(r1.id).status == :settled
      assert Pending.get(r2.id).status == :settled
      assert Pending.get(d1.id).status == :settled
      assert Repo.get!(Fact, f1.id).review == :confirmed
      assert Repo.get!(Fact, f2.id).review == :confirmed
      assert Holds.get(hold.ref).status == :pending
      assert has_element?(view, "#waiting-row-ask-#{hold.ref}")

      # 1-click Undo toast restores all 3 items AND reverts facts!
      assert has_element?(view, "#att-toast", "Thumbs up on 3 items. 2 facts confirmed.")
      view |> element("#att-toast-undo") |> render_click()

      assert Pending.get(r1.id).status == :open
      assert Pending.get(r2.id).status == :open
      assert Pending.get(d1.id).status == :open
      assert Repo.get!(Fact, f1.id).review == :unreviewed
      assert Repo.get!(Fact, f2.id).review == :unreviewed
      assert has_element?(view, "#waiting-row-item-#{r1.id}")
    end

    @tag spec: "ontic.attention.safe_batch_triage"
    test "Clear N stale and Got it on all notes act only on their own safe items (>1) with Undo",
         %{
           conn: conn,
           project_a: project_a
         } do
      old = DateTime.add(DateTime.utc_now(), -5, :day)

      facts = %{"fact_ids" => [Ecto.UUID.generate()]}
      r1 = item!(:report, "Old report 1", facts, project_id: project_a.id, at: old)
      r2 = item!(:report, "Old report 2", facts, project_id: project_a.id, at: old)
      n1 = item!(:unguarded_session, "Old notice 1", %{}, project_id: project_a.id, at: old)
      n2 = item!(:protocol_drift, "Old notice 2", %{}, project_id: project_a.id, at: old)
      # Stale conflict MUST NOT be counted or cleared by either button
      c1 = item!(:conflict, "Old conflict", %{}, project_id: project_a.id, at: old)

      {:ok, view, _html} = live(conn, ~p"/")
      render_async(view)

      assert has_element?(view, "#waiting-notes #att-batch-notes", "Got it, all 2")
      assert has_element?(view, "#att-batch-stale", "Clear 2 stale")

      # Test Clear 2 stale + Undo
      view |> element("#att-batch-stale") |> render_click()
      status = &Pending.get(&1.id).status

      assert Enum.map([r1, r2, n1, n2, c1], status) == [:settled, :settled, :open, :open, :open]
      assert has_element?(view, "#att-toast", "Cleared 2 stale items.")

      view |> element("#att-toast-undo") |> render_click()
      assert Enum.map([r1, r2], status) == [:open, :open]

      # The button of the notes reads the notes alone.
      view |> element("#att-batch-notes") |> render_click()
      assert Enum.map([r1, r2, n1, n2, c1], status) == [:open, :open, :settled, :settled, :open]
      assert has_element?(view, "#att-toast", "Read 2 notes.")
      refute has_element?(view, "#waiting-notes")
    end

    test "hides batch buttons when only 1 eligible safe item exists", %{
      conn: conn,
      project_a: project_a
    } do
      _single = item!(:report, "Only one report", %{}, project_id: project_a.id)

      {:ok, view, _html} = live(conn, ~p"/")
      render_async(view)

      refute has_element?(view, "#att-batch-thumbs")
      refute has_element?(view, "#att-batch-ack")
      refute has_element?(view, "#att-batch-stale")
    end
  end

  describe "ObjectComponents attribution and action-row budget" do
    @tag spec: "ontic.attention.safe_batch_triage"
    test "home_object renders project attribution and keeps at most one non-tertiary button and one orange button" do
      now = DateTime.utc_now()

      report_item = %Item{
        id: Ecto.UUID.generate(),
        kind: :report,
        summary: "Daily report",
        refs: %{}
      }

      row = %Row{
        id: "item-#{report_item.id}",
        group: :thumbs_up,
        kind: :report,
        source: :ontic,
        title: "Daily report",
        action: :thumbs_up,
        at: now,
        who: %{name: "Cedar PM", mark: :unknown},
        data: %{item: report_item}
      }

      html =
        render_component(&ObjectComponents.home_object/1,
          row: row,
          detail: %{facts: [], path: "/projects/cedar?tab=handover"},
          project: "Cedar",
          now: now
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(html, "[data-project='Cedar']") |> Enum.count() == 1
      # Action row budget: 1 orange (:irreversible -> turn), rest ghost (:tertiary)
      assert LazyHTML.query(html, "[data-kind='turn']") |> Enum.count() == 1
      assert LazyHTML.query(html, "[data-kind='quiet']") |> Enum.count() == 0
      assert LazyHTML.query(html, "[data-kind='ghost']") |> Enum.count() == 1

      # A report that lists no facts says nothing about their review.
      text = LazyHTML.text(html)
      assert text =~ "Thumbs up clears it."
      refute text =~ "reviewed"
    end

    @tag spec: "ontic.attention.live_operations_strip"
    @tag spec: "ontic.attention.safe_batch_triage"
    test "HomeOpsComponents renders quiet/active live ops strip, fleet health pills, and batch controls" do
      now = DateTime.utc_now()

      active_ops = %{
        running?: true,
        active_flows: %{count: 2, running: 1, queued: 1, local: 2, remote: 0},
        running_workers: %{count: 3, local: 1, remote: 2},
        watched_prs: %{count: 2, local: 2, remote: 0, failing: 1},
        active_watches: %{count: 1, paused: 0, next_wake_at: DateTime.add(now, 120)},
        hosts: [
          %{
            name: "homebox",
            local?: true,
            status: :online,
            raw_status: :online,
            workers: 1,
            flows: 2,
            last_seen_at: now,
            path: "/instances?tab=machines"
          },
          %{
            name: "annex",
            local?: false,
            status: :online,
            raw_status: :online,
            workers: 2,
            flows: 0,
            last_seen_at: now,
            path: "/instances?tab=machines&item=annex"
          }
        ],
        quiet?: false,
        at: now
      }

      strip =
        render_component(&HomeOpsComponents.live_ops_strip/1,
          ops: active_ops,
          working: 1,
          now: now
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(strip, "#home-live-ops[data-quiet=false]") |> Enum.count() == 1
      assert LazyHTML.query(strip, "#live-ops-prs-failing.text-stuck-ink") |> Enum.count() == 1
      assert LazyHTML.query(strip, "#live-ops-host-homebox") |> Enum.count() == 1
      assert LazyHTML.query(strip, "#live-ops-host-annex") |> Enum.count() == 1
      assert LazyHTML.query(strip, "[data-tone=turn]") |> Enum.count() == 0

      # Compact horizontal scroll rows on mobile (< desk) so #home-live-ops never pushes waiting cards off-fold
      # or widens its parent grid track past 390 px.
      [strip_class] =
        strip |> LazyHTML.query("#home-live-ops") |> LazyHTML.attribute("class")

      [counters_class] =
        strip |> LazyHTML.query("#live-ops-counters") |> LazyHTML.attribute("class")

      [fleet_class] =
        strip |> LazyHTML.query("#live-ops-fleet") |> LazyHTML.attribute("class")

      assert strip_class =~ "w-full"
      assert strip_class =~ "min-w-0"
      assert strip_class =~ "max-w-(--o-layout-object)"
      assert counters_class =~ "o-edge-fade"
      assert counters_class =~ "flex-nowrap"
      assert counters_class =~ "desk:flex-wrap"
      assert fleet_class =~ "o-edge-fade"
      assert fleet_class =~ "flex-nowrap"
      assert fleet_class =~ "desk:flex-wrap"

      # On the phone the strip sits flat on the canvas (its card draws from
      # the desk up), and a counter at zero steps aside.
      assert strip_class =~ "desk:bg-raised"
      refute strip_class =~ ~r/(^|\s)bg-raised/

      idle_ops = put_in(active_ops, [:active_flows, :count], 0)

      idle =
        render_component(&HomeOpsComponents.live_ops_strip/1, ops: idle_ops, working: 1, now: now)
        |> LazyHTML.from_fragment()

      [flows_class] = idle |> LazyHTML.query("#live-ops-flows") |> LazyHTML.attribute("class")
      [agents_class] = idle |> LazyHTML.query("#live-ops-agents") |> LazyHTML.attribute("class")
      assert flows_class =~ "max-desk:hidden"
      refute agents_class =~ "max-desk:hidden"

      controls =
        render_component(&HomeOpsComponents.batch_triage_controls/1,
          thumbs_up_count: 3,
          ack_count: 2,
          stale_count: 4,
          show_stale?: true
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(controls, "#att-batch-thumbs") |> Enum.count() == 1
      assert LazyHTML.query(controls, "#att-batch-ack") |> Enum.count() == 1
      assert LazyHTML.query(controls, "#att-batch-stale") |> Enum.count() == 1
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "idle workers are excluded from Home running_workers count to match /instances",
         %{project_a: project_a, u: u} do
      now = DateTime.utc_now()
      worker_agent = Agents.get("worker")
      ref = "idle-ops-#{u}"

      {:ok, _} =
        Ledger.transact(:owner, "Add idle worker", fn _ ->
          s = session!(worker_agent, %{kind: :worker, ticket_ref: ref, status: :idle})

          {:ok,
           Repo.insert!(%Worker{
             ticket_ref: ref,
             title: "Idle ops worker #{u}",
             repo: "org/ops-#{u}",
             project_id: project_a.id,
             status: :started,
             session_id: s.id,
             domain: :work,
             mode: :ticket
           })}
        end)

      peer = %{
        name: "annex",
        enabled: true,
        status: :online,
        allowed_domains: [:work],
        last_seen_at: now,
        snapshot: %{
          "workers" => [%{"ref" => "rm-idle", "title" => "Remote idle", "state" => "idle"}],
          "agents" => []
        }
      }

      ops = Ontic.Attention.live_operations(now: now, peers: [peer])
      assert ops.running_workers.remote == 0
      refute Enum.any?(ops.hosts, &(&1.name == "annex" and &1.workers > 0))
    end
  end
end
