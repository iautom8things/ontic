Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

Ontic.TestTripwire.check!()
Ontic.TestEnv.init()
# All probes are one test. Who starts them sets how long they may take.
ExUnit.start(timeout: :infinity)

defmodule Ontic.PhoneProbes do
  # async: false -- the browser and simulated peer share a disposable database and Fleet store
  use ExUnit.Case, async: false

  import Ontic.ClaudeTranscript
  alias Ontic.{Agents, FleetStub, TestEnv, TestTmp, ToolsHelpers, UpdaterStub}
  alias Ontic.Fleet.Store
  alias Ontic.Ops.HostTelemetry
  alias Ontic.Updates.Everywhere
  alias OnticWeb.ThreadLive

  # The repository of the new project that the wizard probe makes.
  @loom "northwind/loom-cli"

  # Reconnect probes close LiveViews mid-query, which can end a shared sandbox transaction.
  setup do
    Logger.configure(level: :warning)
    config = Ontic.Repo.config()
    template = Keyword.fetch!(config, :database)
    true = String.starts_with?(template, "ontic_test_" <> System.fetch_env!("ONTIC_LANE") <> "_")

    config =
      Keyword.merge(config,
        database: template <> "_phone_" <> System.pid(),
        template: template,
        pool: DBConnection.ConnectionPool
      )

    TestEnv.put(Ontic.Repo, config)
    :ok = Ecto.Adapters.Postgres.storage_up(config)

    on_exit(fn ->
      Application.stop(:ontic)
      :ok = Ecto.Adapters.Postgres.storage_down(config)
      File.rm_rf!(TestTmp.run_root())
    end)

    # A page's picture is drawn by a browser that enters through the endpoint.
    endpoint = Application.get_env(:ontic, OnticWeb.Endpoint)
    http = Keyword.merge(endpoint[:http] || [], ip: {127, 0, 0, 1}, port: 0)
    TestEnv.put(OnticWeb.Endpoint, Keyword.merge(endpoint, server: true, http: http))

    # This app commits for real, so its pages get change notices as in production.
    TestEnv.put(:change_listener, Ontic.Ledger.Listener)
    # The pictures name no real machine.
    host = Application.get_env(:ontic, Ontic.Instances.Config) || []
    TestEnv.put(Ontic.Instances.Config, Keyword.merge(host, name: "homebox"))
    {:ok, _} = Application.ensure_all_started(:ontic)
    Ontic.AccountsFixtures.seed_owner!()

    # The model that answers questions about a card. "Break" stands for a program that does not start.
    TestEnv.put(Ontic.Cards.Asks, runner: &card_answer/3)
    :ok
  end

  test "phone probes" do
    tmp = TestTmp.dir!("phone")
    requests = Path.join(tmp, "requests")
    File.write!(requests, "")

    acts = %{
      "delete-dependency" => seed_thread(tmp),
      "seed-item-links" => &seed_wave18/0,
      "seed-live-replies" => fn -> seed_wave21("live-replies") end,
      # At the pace a person sees, where the tests take each piece as it comes.
      "seed-live-code" => fn -> seed_wave21("live-code", %{pace: true}) end,
      "live-reply" => fn -> live_reply!("Check it.") end,
      "seed-room" => &seed_wave31/0,
      "seed-widgets" => fn -> seed_wave21("weather-station") end,
      "show-widgets" => &show_wave36/0,
      "ask" => &ask_wave31/0,
      "answer" => &answer_wave31/0,
      "long-code" => &long_reply!/0,
      "linked-code" => &linked_reply/0,
      "pr-reply" => fn -> live_reply!("PR watch: acme/shop#7 checks passed") end,
      "seed-artifact-versions" => fn -> seed_wave23(tmp) end,
      "seed-projects" => &seed_wave19/0,
      "seed-daybreak" => &seed_daybreak/0,
      "seed-helper-picks" => &seed_helper_picks/0,
      "seed-new-project" => &seed_wave82/0,
      "drop-new-project" => &drop_wave82/0,
      "drop-daybreak" => fn ->
        Ontic.HostCatalog.put_for_test(:persistent_term.get(:before_daybreak))
      end,
      "start-new-threads" => &start_wave25/0,
      "drop-new-threads" => &drop_wave25/0,
      "seed-turns" => &seed_wave26/0,
      "seed-agent-turns" => &seed_wave59/0,
      "seed-words" => &seed_wave33/0,
      "seed-charts" => &seed_wave34/0,
      "seed-plan" => fn -> seed_wave21("tide-table") end,
      "plan-turn" => &plan_turn/0,
      "linked-plan" => &linked_plan/0,
      "seed-draft" => &seed_wave36/0,
      "drop-drafts" => &drop_wave36/0,
      "seed-workbench" => fn -> seed_wave21("paint-shop", %{pace: true}) end,
      "seed-update-button" => fn -> seed_wave21("sign-shop", %{pace: true}) end,
      "seed-commands" => fn -> seed_wave26("seed-bank") end,
      "seed-full-screen" => fn -> seed_wave21("boat-shed", %{pace: true}) end,
      "seed-workbench-rail" => fn -> seed_wave21("rope-walk", %{pace: true}) end,
      "seed-card-chat" => &seed_card_chat/0,
      "seed-long-answers" => &seed_wave84/0,
      "seed-workbench-place" => fn -> seed_wave21("sail-loft", %{pace: true}) end,
      "seed-machine-section" => fn -> Agents.get("lamp-room") || seed_wave21("lamp-room") end,
      # sparebox sends its last 10 minutes, over a link for both domains or for work alone.
      "sparebox-history" => fn -> sparebox_link([:work, :personal]) end,
      "sparebox-history-work" => fn -> sparebox_link([:work]) end,
      "sparebox-no-history" => fn -> sparebox_link(nil) end,
      "machine-calm" => fn -> seed_meters(:calm) end,
      "machine-busy" => fn -> seed_meters(:busy) end,
      "machine-trouble" => fn -> seed_meters(:trouble) end,
      "machine-missing" => fn -> seed_meters(:missing) end,
      "machine-first" => fn -> seed_meters(:first) end,
      # This machine at a load, in times its cores.
      "load-1.5" => fn -> seed_load(1.5) end,
      "load-2.5" => fn -> seed_load(2.5) end,
      "load-3.4" => fn -> seed_load(3.4) end,
      "load-back" => fn ->
        :sys.replace_state(Ontic.Ops.HostLoad, &%{&1 | reader: fn -> nil end})
        Ontic.Ops.HostLoad.tick()
        seed_meters(:calm)
      end,
      # Busy since a column at the left end, and since one at the right end.
      "machine-busy-early" => fn -> seed_meters({:since, 7}) end,
      "machine-busy-late" => fn -> seed_meters({:since, 37}) end,
      # Two checks look at this crew, and the second one finds it.
      "seed-lineage" => fn -> Agents.get("harbor-crew") || seed_wave39() end,
      # Two probes look at this thread.
      "seed-thread-info" => fn ->
        :persistent_term.get(:thread_info, nil) || seed_wave42(tmp)
        :persistent_term.put(:thread_info, true)
      end,
      "watch-fails" => &watch_fails/0,
      "seed-linked-projects" => &seed_wave44/0,
      "seed-linked-menu" => &seed_wave45/0,
      "seed-project-there" => &seed_wave48/0,
      "seed-ask-there" => &seed_wave50/0,
      "seed-linked-sessions" => &seed_wave47/0,
      "seed-answered-there" => fn -> Agents.get("invoice-desk") || seed_wave52() end,
      "seed-artifacts-beside" => fn ->
        Agents.get("invoice-desk") || seed_wave52()
        File.exists?(Path.join(tmp, "invoice-totals.html")) || seed_wave64(tmp)
      end,
      "seed-worktrees-there" => &seed_wave51/0,
      "seed-import-there" => &seed_wave53/0,
      "seed-backfill-there" => &seed_wave54/0,
      "seed-inputs-there" => fn -> seed_wave55(false, false) end,
      "seed-inputs-alone" => fn -> seed_wave55(true, false) end,
      "seed-inputs-handover" => fn -> seed_wave55(false, true) end,
      "seed-repos-there" => &seed_wave56/0,
      "seed-swipe-thread" => fn ->
        {:ok, _} = Ontic.Threads.create_standalone(%{title: "Deck swab rota"})
      end,
      "answer-card-c1" => fn -> send(:card_c1, :answer) end,
      "seed-kept-answers" => &seed_wave70/0,
      "kept-answer-too-late" => &too_late_wave70/0,
      "sparebox-away" => fn -> reach("sparebox", :offline) end,
      "sparebox-back" => fn -> reach("sparebox", :online) end,
      "lineage-turn" => &turn_wave39/0,
      "seed-side-by-side" => fn -> seed_wave21("print-room", %{pace: true}) end,
      "ask-workbench" => &ask_wave35/0,
      "ask-long-question" => &ask_wave70/0,
      "seed-pictures" => &seed_wave58/0,
      "seed-skyline" => &seed_wave57/0,
      "seed-terminals" => &seed_wave73/0,
      "terminals-three" => &three_wave73/0,
      "terminals-none" => fn -> terminals_wave73([]) end,
      "terminal-password" => fn -> password_wave73(true) end,
      "terminal-no-password" => fn -> password_wave73(false) end,
      "terminal-native" => fn -> native_wave73(true) end,
      "terminal-no-native" => fn -> native_wave73(false) end,
      # The way to the program breaks once, or stays broken while the program runs.
      "terminal-cut" => fn -> cut_wave73() end,
      "terminal-away" => fn ->
        TestEnv.put(Ontic.Terminals, on?: true, backends: [])
        cut_wave73()
      end,
      "terminal-here" => fn ->
        TestEnv.put(Ontic.Terminals, on?: true, backends: [{"rex", Ontic.FakeTerminals}])
      end,
      "seed-terminal-code" => &code_wave76/0,
      "terminals-agent" => &agent_wave76/0,
      "seed-terminal-rows" => &rows_wave77/0,
      "terminal-proposes" => fn ->
        stage_wave76(
          "git add -A\ngit commit -m \"Tide tables for March, read at all fourteen piers\"",
          %{id: Ecto.UUID.generate(), session: Ecto.UUID.generate()}
        )
      end,
      "terminal-holds" => &hold_wave79/0,
      "terminal-tides-end" => fn ->
        Ontic.FakeTerminals.exit_program(ref_wave73("tide server"), 0)
      end,
      "terminal-stages" => fn ->
        stage_wave76(
          "git add -A\ngit commit -m \"Tide tables for March, read at all fourteen piers\""
        )
      end,
      "terminal-stages-long" => fn ->
        stage_wave76("git status\n" <> String.duplicate("\n", 20) <> "git push")
      end,
      "terminal-asks" => fn ->
        facts = [canonical?: true, echo?: false, foreground: "python3"]
        Ontic.FakeTerminals.put_facts(ref_wave73("tide server"), facts)
        Ontic.FakeTerminals.print(ref_wave73("tide server"), "Your answer? ")
      end,
      "terminal-busy" => fn -> busy_wave76(false) end,
      "terminal-idle" => fn -> busy_wave76(true) end,
      "terminal-marks" => fn ->
        mark_wave76("C")
        mark_wave76("D;0")
      end,
      "terminal-starts" => fn ->
        busy_wave76(false)
        mark_wave76("C", "mix test test/quay/moon_test.exs\r\n")
      end,
      "terminal-ends" => fn ->
        mark_wave76("D;0", "26 tests, 0 failures\r\n$ ")
        busy_wave76(true)
      end,
      "terminal-breaks" => fn ->
        mark_wave76("D;2", "26 tests, 1 failure\r\n$ ")
        busy_wave76(true)
      end,
      "terminal-long" => fn -> long_wave73() end,
      "terminal-fails" => fn -> Ontic.FakeTerminals.exit_program(ref_wave73("checks"), 2) end,
      "terminals-no-tmux" => &no_tmux_wave73/0,
      "terminals-mac" => fn -> mac_wave73("echo 'Error: No room left on the disk'; exit 1") end,
      "terminals-mac-good" => fn -> mac_wave73("exit 0") end,
      "terminals-tmux-there" => fn ->
        TestEnv.put(Ontic.Terminals, on?: true, backends: [{"rex", Ontic.FakeTerminals}])
      end,
      "terminals-off" => fn -> TestEnv.put(Ontic.Terminals, on?: false, backends: []) end,
      "terminals-page" => &seed_wave83/0,
      "terminals-page-empty" => &drop_wave83/0,
      "seed-move-there" => &seed_wave60/0,
      "seed-move-follows" => &seed_wave65/0,
      "crane-leaves" => &crane_leaves/0,
      "crane-arrives" => &crane_arrives/0,
      "seed-skyline-project" => &seed_wave57_project/0,
      "seed-wakes" => &seed_wave61/0,
      "seed-tide-desk" => fn -> Agents.get("tide-desk") || seed_wave69() end,
      "seed-long-usage" => fn -> Agents.get("grain-store") || seed_wave80() end,
      "seed-logins-shown" => &seed_logins_shown/0,
      "seed-context-fill" => &seed_wave85/0,
      "seed-compactions" => fn -> seed_compactions(tmp) end,
      "seed-agent-traffic" => &seed_wave87/0,
      "seed-thread-switch" => fn ->
        seed_wave26("herb-garden")
        seed_wave21("potting-shed")
      end,
      "tide-desk-works" => &work_wave69/0,
      "look-tokyo-night" => fn ->
        {:ok, _} = Ontic.Look.apply_preset("tokyo_night", Ontic.Look.version())
      end,
      "look-back" => fn ->
        n = Ontic.Look.version()
        {:ok, _} = Ontic.Look.undo(n, n)
      end,
      "seed-flows" => &seed_wave22/0,
      "tick-flows" => &tick_wave22/0,
      "drop-flows" => fn -> Ontic.Repo.delete_all(Ontic.Flows.Run) end
    }

    updates = ~w(on hide show next moves back there fails goes done)
    acts = Enum.into(updates, acts, fn step -> {"update-" <> step, fn -> update(step) end} end)

    seed_peer(requests)
    seed_wave17(tmp)

    server = start_supervised!({Bandit, plug: OnticWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    args = [
      Path.join(__DIR__, "run.cjs"),
      "http://localhost:#{port}",
      requests,
      Ontic.Instances.name()
    ]

    node =
      Port.open({:spawn_executable, System.find_executable("node")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 8192},
        args: args
      ])

    assert run_probes(node, acts) == 0
  end

  # The ticket Back probe removes the middle ticket while the last one is open. The item link
  # probe adds its cards when it starts, since Home's probes count what waits, and the split
  # probe its projects, since other probes picture the sidebar.
  defp run_probes(node, acts) do
    receive do
      {^node, {:data, {:eol, line}}} when is_map_key(acts, line) ->
        Port.command(node, act(acts[line]))
        run_probes(node, acts)

      {^node, {:data, {_, line}}} ->
        IO.puts(line)
        run_probes(node, acts)

      {^node, {:exit_status, code}} ->
        code
    end
  end

  # One that fails ends its own probe, and the ones after it still run.
  defp act(fun) do
    fun.()
    "done\n"
  catch
    kind, reason ->
      IO.puts(Exception.format(kind, reason, __STACKTRACE__))
      "failed\n"
  end

  defp seed_workers(seeds, tmp) do
    {:ok, _} = Ontic.Threads.create_standalone(%{title: "Import notes"})

    for n <- 1..6 do
      ref = "bw-#{n}a1"

      state =
        case n do
          6 -> %{status: :ended, end_reason: :crashed, ended_at: DateTime.utc_now()}
          5 -> %{status: :waiting}
          _ -> %{status: :running}
        end

      session =
        Ontic.WorkersHelpers.worker_session!(ref, Map.put(state, :project_id, seeds.triage.id))

      if n == 5, do: Ontic.RuntimeCase.ask_hold!(session, 31)

      Ontic.WorkersHelpers.insert_worker!(%{
        ticket_ref: ref,
        board: tmp,
        repo: tmp,
        project_id: seeds.triage.id,
        started_by_agent_id: seeds.pm.id,
        status: :started,
        session_id: session.id,
        stage: :working
      })
    end
  end

  defp seed_thread(tmp) do
    seeds = ToolsHelpers.seed!()
    seed_workers(seeds, tmp)
    agent = seeds.pm
    version = Agents.current_version(agent)
    board = %{path: tmp, slug: "local", name: "Local", domain: :work}
    TestEnv.put(Ontic.Bw, impl: Ontic.CompatibilityBwStub)
    Ontic.Repos.Catalog.put_for_test(%{repo_key: "octocat/ontic", path: tmp})

    ticket = %{
      "id" => "ont-ab12",
      "title" => "Check the import",
      "status" => "open",
      "description" =>
        String.duplicate("Check the dates and confirm the expected time. ", 70) <> "See ont-cd34.",
      "body_loaded?" => true,
      "updated_at" => "2026-12-08T10:00:00Z"
    }

    middle = %{ticket | "id" => "ont-cd34", "description" => "Review ont-ef56."}
    last = %{ticket | "id" => "ont-ef56", "description" => "Review dates."}
    Ontic.Bw.Store.put_for_test(board, [ticket, middle, last])

    fence = "\n\n```elixir\n" <> Enum.map_join(1..80, "\n", &"IO.puts(#{&1})") <> "\n```"

    uploads = Ontic.Paths.project_dir(Ontic.Paths.roots(), :uploads, seeds.triage.slug)
    notes = Path.join(uploads, "review.md")
    File.mkdir_p!(Path.dirname(notes))
    File.write!(notes, "Import review\nAll rows match.\n")

    {:ok, node} =
      Ontic.Ontology.create_node(:owner, %{
        kind: :decision,
        name: "Import schedule",
        project_id: seeds.triage.id
      })

    {:ok, %{fact: fact}} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "status",
        value: "Daily",
        project_id: seeds.triage.id,
        valid_from: DateTime.utc_now()
      })

    evidence =
      "\n\n## Evidence\n[Review notes](file://#{notes})\n- ont-ab12\n- 96dfa23\n" <>
        Enum.map_join(1..22, "\n", &"- lib/import.ex:#{&1} - Check the import")

    output = String.duplicate("Ready to review the schedule.\n", 150)

    annotation = ~s|The "Schedules" page at `/schedules` in Ontic (390×844, dark).|

    records =
      for n <- 1..12 do
        at = DateTime.add(~U[2026-12-09 07:00:00Z], n, :minute) |> DateTime.to_iso8601()

        [
          prompt(
            case n do
              9 -> annotation <> "\n\nPasted example."
              10 -> annotation
              12 -> annotation <> "\n\nCheck batch 12."
              _ -> "Check batch #{n}."
            end,
            at
          ),
          thinks_and_calls(
            "read-#{n}",
            "Check the log",
            "call-#{n}",
            "Read",
            %{"file_path" => "import.log"},
            at
          ),
          result("call-#{n}", output, at),
          thinks_and_calls(
            "more-#{n}",
            "Review",
            "extra-#{n}",
            "Read",
            %{"file_path" => String.duplicate("another-long-file-name.md", 110)},
            at
          ),
          result("extra-#{n}", output, at),
          said(
            "m-#{n}",
            "Batch #{n} reached the checkpoint. See ont-ab12." <>
              if(n == 7, do: fence, else: "") <>
              if(n == 12,
                do:
                  "\n\nThe [plan](/projects/triage) follows the [guide](https://example.com/guide).\\\nont-ab12 waits for it.\n\n- ont-ab12\n\nRead the [notes](https://example.com/guide) with\\\n`lib/import/steps.ex` first.\n\nThe [entry](https://example.com/guide) names\\\n5b0f3a1c-7d42-4e19-9c60-2f8d1e7a4b35, which is its record.\n\n- `lib/import/alone.ex`",
                else: ""
              ) <> evidence,
            at
          )
        ]
      end

    {id, pointer} = write!(List.flatten(records))

    session =
      ToolsHelpers.session!(agent, %{
        harness: :claude,
        profile: "personal",
        domain: :personal,
        turn: 0,
        status: :ended,
        end_reason: :idle,
        harness_session_id: id,
        pointer: pointer,
        started_at: ~U[2026-12-09 07:00:00.000000Z],
        ended_at: ~U[2026-12-09 08:00:00.000000Z]
      })

    # As an agent's own start does, each worker names the session it came from.
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Name who started the workers", fn _ ->
        from = [started_by_session_id: session.id]
        {:ok, Ontic.Repo.update_all(Ontic.Workers.Worker, set: from)}
      end)

    Ontic.Repo.insert!(%Ontic.Sessions.Turn{
      session_id: session.id,
      seq: 11,
      by: :owner,
      project_id: seeds.triage.id,
      started_at: ~U[2026-12-09 07:11:00.000000Z],
      ended_at: ~U[2026-12-09 07:11:00.000000Z],
      cited_refs: [fact.ref]
    })

    {:ok, image} =
      Ontic.Attachments.put(
        Ontic.Attachments.scope(session),
        Ontic.Parts.SnapStub.png(),
        "Schedules.png"
      )

    for {seq, at} <- [
          {10, ~U[2026-12-09 07:10:00.000000Z]},
          {12, ~U[2026-12-09 07:12:00.000000Z]}
        ] do
      Ontic.Repo.insert!(%Ontic.Sessions.Turn{
        session_id: session.id,
        seq: seq,
        by: :owner,
        project_id: seeds.triage.id,
        started_at: at,
        ended_at: at
      })

      Ontic.Repo.insert!(%Ontic.Runtime.Inbox.Row{
        session_id: session.id,
        message_id: Ecto.UUID.generate(),
        by: :owner,
        delivered_at: at,
        attachments: %{"images" => [image]}
      })
    end

    Ontic.Turns.Evidence.record(session.id, 11, :retained, [
      Ontic.Context.TruthSet.pin(fact, "decision")
    ])

    usage = Path.join(tmp, "usage.json")

    windows =
      for {tool, profile} <-
            Enum.uniq([{:claude, "personal"}, {version.harness, version.profile}]) do
        %{
          "tool" => tool,
          "profile" => profile,
          "window" => "5h",
          "limit" => "default",
          "state" => "ok",
          "used_percent" => 89,
          "elapsed_percent" => 50,
          "ends_at" => DateTime.add(DateTime.utc_now(), 11520)
        }
      end

    weekly = %{
      List.last(windows)
      | "window" => "7d",
        "used_percent" => 61,
        "ends_at" => DateTime.add(DateTime.utc_now(), 98000)
    }

    credits =
      Map.merge(weekly, %{
        "limit" => "extra credits",
        "window" => "monthly",
        "detail" => "$598.71/$2,000.00"
      })

    codex = %{weekly | "tool" => :codex, "profile" => "team", "used_percent" => 77}
    gemini = %{weekly | "tool" => :antigravity, "profile" => "default", "used_percent" => 36}
    third = %{gemini | "limit" => "3p", "state" => "blocked", "used_percent" => 100}

    idle = %{
      weekly
      | "tool" => :grok,
        "profile" => "personal",
        "state" => "inactive",
        "ends_at" => nil,
        "used_percent" => 0
    }

    File.write!(usage, Jason.encode!(windows ++ [weekly, credits, codex, gemini, third, idle]))

    TestEnv.put(Ontic.Usage,
      bin: Path.expand("test/support/bin/agent-usage"),
      env: [
        {"PATH", Path.expand("test/support/bin") <> ":" <> System.fetch_env!("PATH")},
        {"FAKE_AGENT_USAGE_OUT", usage}
      ]
    )

    context = %{seeds: seeds, tmp: tmp, board: board}
    seed_wave9(context)
    seed_wave10(context)
    seed_wave11(context)
    seed_wave14(context)
    seed_wave15()
    seed_wave16()

    fn -> Ontic.Bw.Store.put_for_test(board, [ticket, last]) end
  end

  defp seed_wave9(%{seeds: seeds, tmp: tmp}) do
    alias Ontic.Worktrees.Diff

    {:ok, thread} =
      Ontic.Threads.create(seeds.triage, %{title: "Review the schedule"},
        by: :owner,
        bind: %{worktree: tmp, worktree_state: :ready, worktree_branch: "schedule"}
      )

    System.put_env("ONTIC_REVIEW_THREAD", thread.id)
    file = "lib/schedule.ex"
    rows = Enum.map_join(1..150, "\n", &"+  check_batch(#{&1})")

    patch = """
    --- a/#{file}
    +++ b/#{file}
    @@ -1,2 +1,151 @@
     def run do
    -  check_all()
    #{rows}
    @@ -30,2 +179,2 @@
    -  finish()
    +  summarize()
     end
    """

    answer = %{uncommitted: [%{path: file, added: 151, deleted: 2}], patches: %{file => patch}}
    TestEnv.put(Diff, impl: Diff.Stub, answers: %{tmp => answer})

    html = """
    <main style="padding:1rem;display:grid;gap:1rem">
      <label>Batch size <input type="range" min="1" max="100" value="25"></label>
      <label>Schedule <input type="text"></label>
    </main>
    """

    input = %{"kind" => "html", "spec" => %{"title" => "Import settings", "html" => html}}
    at = "2026-12-09T06:00:00Z"
    shown = Path.join(tmp, "batch.ex")
    File.write!(shown, Enum.map_join(1..20, "", &"  wait_for(#{&1})\n"))
    intro = String.duplicate("Review the schedule before the next import.\n\n", 35)

    {id, pointer} =
      write!([
        prompt("Show the import settings.", at),
        said("notes", intro, at),
        thinks_and_calls(
          "show",
          "Preview",
          "settings",
          "mcp__ontic__thread_show_part",
          input,
          at
        ),
        result("settings", Jason.encode!(%{part_ref: "p-0123456789abcdef", source: nil}), at),
        said("ready", "Try changing the batch size.", at),
        thinks_and_calls(
          "file",
          "Show the batch code",
          "shown",
          "mcp__ontic__thread_show_file",
          %{"files" => [%{"path" => shown, "lines" => "11-14"}]},
          at
        ),
        result(
          "shown",
          Jason.encode!(%{files: [%{path: shown, name: "lib/batch.ex", lines: "11-14"}]}),
          at
        ),
        said("file-ready", "This is the part that waits.", at)
      ])

    session =
      ToolsHelpers.session!(seeds.pm, %{
        thread_id: thread.id,
        project_id: seeds.triage.id,
        harness: :claude,
        profile: "personal",
        domain: :personal,
        turn: 0,
        status: :ended,
        end_reason: :idle,
        harness_session_id: id,
        pointer: pointer,
        started_at: ~U[2026-12-09 06:00:00.000000Z],
        ended_at: ~U[2026-12-09 06:01:00.000000Z]
      })

    System.put_env("ONTIC_REVIEW_SESSION", session.id)
  end

  defp seed_wave10(%{seeds: seeds}) do
    records =
      for n <- 1..60 do
        at = DateTime.add(~U[2026-12-09 07:00:00Z], n, :minute) |> DateTime.to_iso8601()
        plan = String.duplicate("Batch #{n} is ready for the import.\n\n", 6)
        [prompt("Plan batch #{n}.", at), said("plan-#{n}", plan, at)]
      end

    {id, pointer} = write!(List.flatten(records))

    session =
      ToolsHelpers.session!(seeds.chief, %{
        status: :waiting,
        harness: :claude,
        profile: "personal",
        domain: :personal,
        harness_session_id: id,
        pointer: pointer
      })

    Ontic.RuntimeCase.ask_hold!(session, 410)
  end

  defp seed_wave11(%{tmp: tmp}) do
    # Four seeded workers run, so the probe's Start queues without a harness.
    TestEnv.put(Ontic.Workers, cap: 4)

    {:ok, _} =
      Ontic.Projects.create(:owner, %{name: "Garden", slug: "garden", domain: :personal})

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Name the command on the worker request", fn _ ->
        Ontic.Holds.get("h-31")
        |> Ecto.Changeset.change(target: "git status", payload: %{"command" => "git status"})
        |> Ontic.Repo.update()
      end)

    # Search refreshes the repo catalog before the Workers probe opens it.
    root = Path.join(File.cwd!(), ".phone-repos-#{System.pid()}")
    git = Path.join([root, "ontic", ".git"])
    File.mkdir_p!(git)
    on_exit(fn -> File.rm_rf!(root) end)
    File.write!(Path.join(git, "HEAD"), "ref: refs/heads/main\n")

    File.write!(
      Path.join(git, "config"),
      "[remote \"origin\"]\n  url = git@github.com:octocat/ontic.git\n"
    )

    TestEnv.put(Ontic.Repos, roots: [root])
    :ok = Ontic.Repos.Catalog.ensure_loaded()

    usage = Path.join(tmp, "usage.json")
    windows = usage |> File.read!() |> Jason.decode!()
    other = %{hd(windows) | "profile" => "team"}
    File.write!(usage, Jason.encode!([other | windows]))
  end

  # Home's first page holds short rows, and the tall notes wait below it. They are about a full disk,
  # since Home folds plain notes away and keeps these among its rows (ontic.attention.notes_line).
  defp seed_wave14(%{seeds: seeds, board: board}) do
    now = DateTime.utc_now()
    # A report that lists no fact is a note, with no Thumbs up.
    refs = %{"fact_ids" => [hd(Ontic.Repo.all(Ontic.Ontology.Fact)).id]}

    for n <- 1..23 do
      waiting_item!(seeds, "Batch #{n} finished.", refs, DateTime.add(now, n - 60, :minute))
    end

    for n <- 1..30 do
      summary = String.duplicate("The disk of batch #{n} is almost full. ", 18)
      refs = %{"about" => "low_disk", "disk" => "/batch-#{n}"}
      waiting_item!(seeds, summary, refs, DateTime.add(now, n - 30, :minute))
    end

    tickets =
      for n <- 11..22 do
        id = "ont-w#{n}"

        %{
          key: Ontic.Attention.Bw.key(board.path, id),
          board: board.path,
          id: id,
          title: "Confirm batch #{n}",
          labels: ["needs-owner"],
          link: nil,
          marker: "created #{n}",
          question: nil,
          blockers: [],
          later?: false
        }
      end

    # A check dated tomorrow keeps Home's own refresh from replacing them.
    Ontic.Attention.Store.put(:bw, {:ok, tickets}, DateTime.add(now, 1, :day))
  end

  defp card_answer(_pick, _system, input) do
    question = Jason.decode!(input)["question"]
    if question =~ "slowly", do: Process.sleep(3_000)

    cond do
      question =~ "Break" ->
        {:error, "it stopped with exit status 1: Error: Unknown feature flag: goals"}

      question =~ "Friday" ->
        text =
          "Hi Zuri, the poller fix ships Friday.\n\nUntil then a restart clears the queue. Please tell the night shift."

        answer = %{reply: "It says Friday now, and is shorter.", changes: %{body: text}}
        {:ok, %{usage: %{}, text: Jason.encode!(answer)}}

      true ->
        {:ok,
         %{
           usage: %{},
           text:
             Jason.encode!(%{
               reply:
                 "A batch of 50 halves the runs.\n\n- **Today:** 25 rows, 40 runs a night\n- **Then:** 50 rows, 20 runs a night\n\nThe conversation does not say how much memory a run takes."
             })
         }}
    end
  end

  # A Slack draft of a mount that Ontic serves itself, so its text can change without mcpd. Its
  # session holds no conversation, so it belongs to an agent whose thread no other probe opens.
  defp seed_wave36 do
    agent = Agents.get("support-desk") || support_desk()
    session = ToolsHelpers.session!(agent, %{status: :waiting})
    n = System.unique_integer([:positive]) + 900_000

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "A draft", fn _change ->
        {:ok,
         Ontic.Repo.insert!(%Ontic.Holds.Hold{
           n: n,
           ref: Ontic.Holds.Hold.ref(n),
           kind: :draft,
           backend: "local",
           status: Ontic.Holds.Hold.initial_status("local"),
           tool: "slack_post_message",
           target: "#harbor-support",
           payload: %{
             "kind" => "slack_message",
             "to" => "C0HARBOR",
             "body" =>
               "Hi Zuri, the poller fix ships Thursday.\n\nUntil then a restart clears the queue. Please tell the night shift, they saw it twice this week."
           },
           agent_id: agent.id,
           session_id: session.id,
           project_id: session.project_id
         })}
      end)

    Ontic.Attention.broadcast()
  end

  defp support_desk do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "support-desk",
        name: "Support desk",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    agent
  end

  defp drop_wave36 do
    import Ecto.Query
    drafts = from h in Ontic.Holds.Hold, where: h.kind == :draft and h.backend == "local"

    for hold <- Ontic.Repo.all(drafts),
        %{status: :pending, ref: ref} <- [Ontic.Holds.Hold.current(hold)],
        do: {:ok, _} = Ontic.Attention.deny_draft(ref, "ontic-user")
  end

  # One decision that the questions about a card leave open, on a desk no other check answers.
  defp seed_card_chat do
    {:ok, %{agent: desk}} =
      Agents.create(:owner, %{
        slug: "batch-desk",
        name: "Batch desk",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    session = ToolsHelpers.session!(desk, %{status: :idle})
    row = %{agent_id: desk.id, session_id: session.id, project_id: nil, turn: 1}

    {:ok, _hold} =
      Ontic.Holds.open_decision_ask(row, %{
        topic: "Batch size",
        question: "Raise the batch size to 50?",
        options: [%{"label" => "Raise it"}, %{"label" => "Keep 25"}]
      })
  end

  # One decision whose four answers are higher than the room a phone's keyboard leaves.
  defp seed_wave84 do
    {:ok, %{agent: desk}} =
      Agents.create(:owner, %{
        slug: "storage-desk",
        name: "Storage desk",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    session = ToolsHelpers.session!(desk, %{status: :idle})
    row = %{agent_id: desk.id, session_id: session.id, project_id: nil, turn: 1}

    options = [
      "Add a second disk for the archive and move the old pictures there",
      "Delete the archive's copies from before last summer",
      "Make this disk larger (80 GB more) and clear the cache once",
      "Leave it as it is and ask again when 5 GB are left"
    ]

    {:ok, _hold} =
      Ontic.Holds.open_decision_ask(row, %{
        topic: "Disk space",
        question: "The picture archive fills its disk in about nine days. What should happen?",
        impact: "Once the disk is full, new pictures are not saved.",
        recommendation: hd(options),
        options: Enum.map(options, &%{"label" => &1})
      })
  end

  # Two decisions and a held call wait on Release desk, for the sidebar's count.
  defp seed_wave15 do
    [_pm, desk] =
      for {slug, name} <- [{"ontic-pm", "Ontic PM"}, {"release-desk", "Release desk"}] do
        {:ok, %{agent: agent}} =
          Agents.create(:owner, %{
            slug: slug,
            name: name,
            kind: :chat,
            harness: :claude,
            model: "opus",
            profile: "personal",
            permission: :ask
          })

        agent
      end

    session = ToolsHelpers.session!(desk, %{status: :idle})
    row = %{agent_id: desk.id, session_id: session.id, project_id: nil, turn: 1}

    {:ok, _hold} =
      Ontic.Holds.open_decision_ask(row, %{
        topic: "When the import parser ships",
        question: "The new parser passes every check. Ship it tonight, or wait for Monday?",
        impact: "Waiting leaves 40 rows with the wrong date until then.",
        recommendation: "Ship tonight",
        options: [
          %{"label" => "Ship tonight", "summary" => "Deploys at 22:00, after the last import"},
          %{"label" => "Wait for Monday", "summary" => "Someone is at the desk if it fails"}
        ]
      })

    call = %Ontic.Runtime.Gate.Call{
      tool: "Bash",
      command: "rm -rf /srv/import/old-batches",
      cwd: "/srv/import"
    }

    {:ok, _hold} = Ontic.Holds.open_tool(row, call, :delete, "wave15")

    {:ok, _hold} =
      Ontic.Holds.open_decision_ask(row, %{
        topic: "Batch size",
        question: "Raise the batch size to 50?",
        options: [%{"label" => "Raise it"}, %{"label" => "Keep 25"}]
      })
  end

  # A decision and a routine with lists and long instructions, here and on the linked annex.
  defp seed_wave33 do
    {:ok, %{agent: desk}} =
      Agents.create(:owner, %{
        slug: "backup-desk",
        name: "Backup desk",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    session = ToolsHelpers.session!(desk, %{status: :idle})
    row = %{agent_id: desk.id, session_id: session.id, project_id: nil, turn: 1}

    {:ok, decision} =
      Ontic.Holds.open_decision_ask(row, %{
        topic: "Where the old backups go",
        question:
          "The disk is full in **9 days**. Which way?\n\n1. Move them to the `archive` disk\n2. Delete those over a year old\n3. Buy a second disk",
        impact:
          "What each one costs, by `priv/backups/nightly/storage_prices_2026.toml`:\n\n- Moving takes a night, and restores get slower\n- Deleting cannot be taken back\n- A disk is 90 dollars\n\nNothing is lost while you decide.\nThe nightly backup still runs, and the oldest copies stay where they are until you answer.",
        recommendation: "Move them",
        options: [
          %{"label" => "Move them", "summary" => "Starts tonight at 22:00"},
          %{"label" => "Delete them", "summary" => "Frees 400 GB at once"},
          %{"label" => "Buy a disk"}
        ]
      })

    steps =
      Enum.map_join(1..18, "\n", fn n ->
        "#{n}. Restore table #{n} into the scratch database and compare its row count with the live one."
      end)

    {:ok, routine} =
      Ontic.Holds.open_routine_proposal(row, %{
        target_agent: desk,
        name: "Check the backup",
        prompt: "Check last night's backup.\n\n" <> steps <> "\n\nReport only what differs.",
        reason: "It finds a broken backup the same day:\n\n- missing tables\n- lost rows",
        cron: "0 7 * * *",
        cadence: "every day at 07:00",
        delivery: "own_thread"
      })

    rows = Ontic.Attention.state(fleet: false).rows

    waiting =
      for hold <- [decision, routine] do
        waits = Enum.find(rows, &(&1.data[:hold] && &1.data.hold.id == hold.id))
        detail = waits |> OnticWeb.Peer.OperatorController.detail() |> Jason.encode!()
        detail = Jason.decode!(detail)

        %{
          "id" => waits.id,
          "kind" => to_string(waits.kind),
          "group" => "decide",
          "title" => waits.title,
          "who" => "Backup desk",
          "detail" => detail,
          "digest" => Ontic.Fleet.Remote.digest(detail)
        }
      end

    FleetStub.peer!("annex", %{
      status: :online,
      last_seen_at: DateTime.utc_now(),
      snapshot: Map.merge(FleetStub.snapshot(), %{"waiting" => waiting, "workers" => []})
    })
  end

  # A busy chat for each width: their last message is old, deliveries and replies came
  # after it, and they last looked after the 22nd.
  defp seed_wave16 do
    # Its question waits above the message field of both. The checks before may answer the others.
    {:ok, %{agent: desk}} =
      Agents.create(:owner, %{
        slug: "night-desk",
        name: "Night desk",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    session = ToolsHelpers.session!(desk, %{status: :idle})

    {:ok, _hold} =
      Ontic.Holds.open_decision_ask(
        %{agent_id: desk.id, session_id: session.id, project_id: nil, turn: 1},
        %{
          topic: "Night import",
          question: "Start the import at 01:00?",
          options: [%{"label" => "Start it"}, %{"label" => "Keep 02:00"}]
        }
      )

    for width <- [1440, 390] do
      {:ok, %{agent: agent}} =
        Agents.create(:owner, %{
          slug: "import-log-#{width}",
          name: "Import log",
          kind: :chat,
          harness: :claude,
          model: "opus",
          profile: "personal",
          permission: :ask
        })

      at = &DateTime.add(~U[2026-12-09 07:00:00.000000Z], &1, :minute)

      words =
        &if(&1 <= 4,
          do: "Check the dates in batch #{&1}.",
          else: "[Ontic: deploy]\n\nBatch #{&1} finished."
        )

      records =
        for n <- 1..40 do
          stamp = DateTime.to_iso8601(at.(n))
          note = String.duplicate("Batch #{n} matches the schedule. ", 12)
          [prompt(words.(n), stamp), said("log-#{width}-#{n}", note, stamp)]
        end

      {id, pointer} = write!(List.flatten(records))

      session =
        ToolsHelpers.session!(agent, %{
          turn: 0,
          harness: :claude,
          profile: "personal",
          domain: :personal,
          status: :ended,
          end_reason: :idle,
          harness_session_id: id,
          pointer: pointer,
          started_at: at.(0),
          ended_at: at.(41),
          last_visit_at: DateTime.add(at.(22), 30)
        })

      for n <- 1..40 do
        by = if(n <= 4, do: :owner, else: :system)

        Ontic.Repo.insert!(%Ontic.Sessions.Turn{
          session_id: session.id,
          seq: n,
          by: by,
          started_at: at.(n),
          ended_at: at.(n)
        })
      end

      System.put_env("ONTIC_IMPORT_LOG_#{width}", session.id)
    end
  end

  # A long talk with many turns of the owner. Two of them always share a minute.
  defp seed_wave26(slug \\ "garden-plan") do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug,
        name: slug |> String.replace("-", " ") |> String.capitalize(),
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    at = &DateTime.add(~U[2026-12-09 07:00:00.000000Z], div(&1, 2) * 20, :minute)

    asks = [
      "Which beds get the most sun in spring?",
      "Move the beans next to the corn.",
      "How far apart do the tomatoes go?",
      "Write a list of seeds to buy for the north side.",
      "What can I plant after the garlic?",
      "Leave room for a path to the shed."
    ]

    records =
      for n <- 1..36 do
        stamp = DateTime.to_iso8601(at.(n))
        ask = "#{Enum.at(asks, rem(n, 6))} Bed #{n}."
        note = String.duplicate("Bed #{n} has room for two more rows. ", 14)
        [prompt(ask, stamp), said("garden-#{n}", note, stamp)]
      end

    {id, pointer} = write!(List.flatten(records))

    session =
      ToolsHelpers.session!(agent, %{
        turn: 0,
        harness: :claude,
        profile: "personal",
        domain: :personal,
        status: :ended,
        end_reason: :idle,
        harness_session_id: id,
        pointer: pointer,
        started_at: at.(0),
        ended_at: at.(37),
        last_visit_at: at.(38)
      })

    for n <- 1..36 do
      Ontic.Repo.insert!(%Ontic.Sessions.Turn{
        session_id: session.id,
        seq: n,
        by: :owner,
        started_at: at.(n),
        ended_at: at.(n)
      })
    end
  end

  # Threads that another agent drives: the owner wrote nothing in the first and every seventh
  # message in the second. Ontic's own notes stand between.
  defp seed_wave59 do
    from = "Harbor lead, session #{Ecto.UUID.generate()}, sent this with messages.send"
    owner = Ontic.Identity.display_name()
    at = &DateTime.add(~U[2026-12-09 07:00:00.000000Z], &1 * 10, :minute)

    for {slug, name, theirs} <- [
          {"ferry-desk", "Ferry desk", fn _n -> false end},
          {"ferry-office", "Ferry office", &(rem(&1, 7) == 2)}
        ] do
      {:ok, %{agent: agent}} =
        Agents.create(:owner, %{
          slug: slug,
          name: name,
          kind: :chat,
          harness: :claude,
          model: "opus",
          profile: "personal",
          permission: :ask
        })

      turns =
        for n <- 1..72 do
          cond do
            theirs.(n) ->
              {n, :owner, nil, "How is berth #{n} doing?"}

            rem(n, 9) == 0 ->
              {n, :system, "recovery", "[Ontic: recovery]\n\nContinue after berth #{n}."}

            true ->
              words = "Check berth #{n} and tell me what the ferry there still needs."
              {n, :peer, "messages.send", "[Ontic: #{from}. Not from #{owner}.]\n\n#{words}"}
          end
        end

      records =
        for {n, _by, _via, text} <- turns do
          stamp = DateTime.to_iso8601(at.(n))
          note = String.duplicate("Berth #{n} has its ropes and its lamp. ", 14)
          [prompt(text, stamp), said("#{slug}-#{n}", note, stamp)]
        end

      {id, pointer} = write!(List.flatten(records))

      session =
        ToolsHelpers.session!(agent, %{
          turn: 0,
          harness: :claude,
          profile: "personal",
          domain: :personal,
          status: :ended,
          end_reason: :idle,
          harness_session_id: id,
          pointer: pointer,
          started_at: at.(0),
          ended_at: at.(73),
          last_visit_at: at.(74)
        })

      for {n, by, via, _text} <- turns do
        Ontic.Repo.insert!(%Ontic.Sessions.Turn{
          session_id: session.id,
          seq: n,
          by: by,
          via: via,
          started_at: at.(n),
          ended_at: at.(n)
        })
      end
    end
  end

  # More pinned projects than the sidebar's lower pane shows, none with a thread, and enough
  # threads that the upper one scrolls too.
  defp seed_wave19 do
    names =
      ~w(Almanac Bakery Cypress Dovecote Embers Fernery Greenhouse Hayloft Ironwood Juniper Kiln) ++
        ["Lantern repairs", "Meadow", "Night market"]

    for name <- names do
      slug = name |> String.downcase() |> String.replace(" ", "-")
      {:ok, project} = Ontic.Projects.create(:owner, %{name: name, slug: slug, domain: :personal})
      {:ok, _} = Ontic.Projects.update(:owner, project, %{rail_pinned: true})
    end

    for n <- 1..12, do: {:ok, _} = Ontic.Threads.create_standalone(%{title: "Errand #{n}"})

    for name <- ~w(attic cellar shed) do
      FleetStub.peer!(name, %{
        status: :online,
        last_seen_at: DateTime.utc_now(),
        snapshot: %{"waiting" => [], "agents" => [], "workers" => []}
      })
    end

    FleetStub.peer!("annex", %{
      last_seen_at: DateTime.utc_now(),
      snapshot: %{"waiting" => [], "agents" => [], "workers" => [], "projects" => ["orchard"]}
    })
  end

  # A long chat for each width whose cards stand on its newest page, on older ones and
  # nowhere: turn 36 and 12 wait, 20 is settled, and two were raised by no call it shows.
  defp seed_wave18 do
    for {width, first} <- [{1440, 1810}, {390, 1820}] do
      {:ok, %{agent: agent}} =
        Agents.create(:owner, %{
          slug: "release-notes-#{width}",
          name: "Release notes",
          kind: :chat,
          harness: :claude,
          model: "opus",
          profile: "personal",
          permission: :ask
        })

      at = &DateTime.add(~U[2026-12-09 07:00:00.000000Z], &1, :minute)
      command = &"git push origin release-#{&1}"

      records =
        for n <- 1..40 do
          stamp = DateTime.to_iso8601(at.(n))
          note = String.duplicate("Release #{n} matches its notes. ", 12)
          id = "release-#{width}-#{n}"

          call =
            if n in [12, 20, 36],
              do: [
                thinks_and_calls(id, "Push it", id, "Bash", %{"command" => command.(n)}, stamp)
              ],
              else: []

          [prompt("Check release #{n}.", stamp), call, said("note-" <> id, note, stamp)]
        end

      {id, pointer} = write!(List.flatten(records))

      session =
        ToolsHelpers.session!(agent, %{
          turn: 0,
          harness: :claude,
          profile: "personal",
          domain: :personal,
          status: :ended,
          end_reason: :idle,
          harness_session_id: id,
          pointer: pointer,
          started_at: at.(0),
          ended_at: at.(41),
          last_visit_at: DateTime.add(at.(33), 30)
        })

      for n <- 1..40 do
        Ontic.Repo.insert!(%Ontic.Sessions.Turn{
          session_id: session.id,
          seq: n,
          by: :owner,
          started_at: at.(n),
          ended_at: at.(n)
        })
      end

      cards = [
        {1, 36, :pending, true},
        {2, 12, :pending, true},
        {3, 20, :approved, true},
        {4, 8, :pending, false},
        {5, 9, :approved, false}
      ]

      {:ok, _} =
        Ontic.Ledger.transact({:system, :test}, "Asked", fn _ ->
          {:ok,
           for {k, turn, status, call?} <- cards do
             call =
               if call?, do: %{"tool_use_id" => "release-#{width}-#{turn}"}, else: %{}

             Ontic.Repo.insert!(%Ontic.Holds.Hold{
               n: first + k,
               ref: Ontic.Holds.Hold.ref(first + k),
               kind: :tool,
               class: :remote_delete,
               agent_id: agent.id,
               session_id: session.id,
               tool: "Bash",
               target: command.(turn),
               payload: Map.merge(%{"command" => command.(turn), "cwd" => "/srv/release"}, call),
               status: status,
               result: if(status == :approved, do: "Approved. The allowance runs once."),
               inserted_at: DateTime.add(at.(turn), 5)
             })
           end}
        end)
    end
  end

  # A thread whose agent is at work. The probe asks for its turns one by one. All probes share
  # one install, so each takes an agent of its own.
  defp seed_wave21(slug, limits \\ %{}) do
    if Agents.get(slug), do: raise("Another probe has the agent #{slug}. Give this one its own.")
    fake = Ontic.FakeHarness
    fake.setup(keep_paths: true)
    TestEnv.put(Ontic.Harness, modules: %{codex: fake, claude: Ontic.Harness.Claude})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug,
        name: slug |> String.replace("-", " ") |> String.capitalize(),
        kind: :chat,
        harness: :codex,
        model: Ontic.Harness.Models.default_model(:codex),
        profile: "personal",
        permission: :ask
      })

    {:ok, id} = Ontic.Runtime.start_session(Agents.get(agent.id), kind: :chat, limits: limits)
    :persistent_term.put(:live_replies, id)
  end

  # A turn that keeps a plan of many steps, then settles it with one that failed.
  defp plan_turn do
    plan = fn status ->
      id = "plan-#{System.unique_integer([:positive])}"

      [
        %{
          "event" => "tool_started",
          "name" => "TodoWrite",
          "input" => %{"todos" => piers(status)},
          "call_id" => id
        },
        %{"event" => "tool_updated", "status" => "completed", "output" => "ok", "call_id" => id},
        %{"sleep" => 7000}
      ]
    end

    said = [
      %{"event" => "text_delta", "message_id" => "tides", "text" => "The table is ready."},
      %{"event" => "message_done", "message_id" => "tides"}
    ]

    play!("Make the table.", next_reply(), plan.(at_ten()) ++ plan.(settled()) ++ said)
  end

  defp piers(status) do
    for n <- 1..14,
        do: %{"content" => "Read the gauge at pier #{n} and note it", "status" => status.(n)}
  end

  defp at_ten do
    &cond do
      &1 < 10 -> "completed"
      &1 == 10 -> "in_progress"
      true -> "pending"
    end
  end

  defp settled, do: &(%{11 => "failed", 12 => "skipped"}[&1] || "completed")

  # A thread that opens with charts between its messages, one of them in a file.
  defp seed_wave34 do
    seed_wave21("rain-gauge")

    rows =
      &for(n <- 1..&1, do: %{"day" => "Day #{n} at the north wall", "rain" => rem(n * 7, 11)})

    path = Path.join(TestTmp.dir!("rain"), "rain.json")
    File.write!(path, Jason.encode!(rows.(9)))
    sha = Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)

    axes = %{
      "x" => %{"field" => "day", "type" => "nominal"},
      "y" => %{"field" => "rain", "type" => "quantitative"}
    }

    charts = [
      {"few", "bar", %{"values" => rows.(2)}, nil},
      {"many", "bar", %{"values" => rows.(25)}, nil},
      {"line", "line", %{"values" => rows.(12)}, nil},
      {"filed", "line", %{"path" => path}, %{path: path, sha256: sha}}
    ]

    at = DateTime.utc_now()

    said =
      for {{id, mark, data, source}, n} <- Enum.with_index(charts) do
        spec = %{"mark" => mark, "title" => "Rain by day", "data" => data, "encoding" => axes}

        call = %{
          call_id: id,
          name: "mcp__ontic__thread_show_part",
          input: %{"kind" => "chart", "spec" => spec},
          output: Jason.encode!(%{part_ref: "p-000000000000000#{n}", source: source})
        }

        text = String.duplicate("The gauge at the north wall is read each morning. ", 12)
        %{message_id: "on-#{id}", role: :assistant, at: at, text: text, tools: [call]}
      end

    asked = %{message_id: "asked", role: :user, at: at, text: "Show the rain.", tools: []}
    config = Ontic.Env.get(Ontic.FakeHarness, [])
    TestEnv.put(Ontic.FakeHarness, Keyword.put(config, :history, [asked | said]))
  end

  # Six widgets that count and hold what is typed, a chart and a file, in a thread that goes on.
  defp show_wave36 do
    path = Path.join(TestTmp.dir!("weather"), "station.ex")
    File.write!(path, Enum.map_join(1..40, "", &"  read_sensor(#{&1})\n"))

    widgets =
      for n <- 1..6 do
        html = """
        <main style="padding:1rem;display:grid;gap:1rem">
          <h1>Station #{n}</h1>
          <label>Note <input id="note" type="text"></label>
          <p id="drawn">0</p>
        </main>
        <script>
          window.born = Math.random(); window.drawn = 0;
          (function draw() { drawn++; document.getElementById("drawn").textContent = drawn; requestAnimationFrame(draw) })()
        </script>
        """

        {"station-#{n}", "thread_show_part",
         %{"kind" => "html", "spec" => %{"title" => "Station #{n}", "html" => html}},
         %{part_ref: "p-000000000000000#{n}", source: nil}}
      end

    chart = %{
      "mark" => "bar",
      "title" => "Rain by day",
      "data" => %{
        "values" => for({d, r} <- [{"Mon", 3}, {"Tue", 5}], do: %{"day" => d, "rain" => r})
      },
      "encoding" => %{
        "x" => %{"field" => "day", "type" => "nominal"},
        "y" => %{"field" => "rain", "type" => "quantitative"}
      }
    }

    others = [
      {"rain", "thread_show_part", %{"kind" => "chart", "spec" => chart},
       %{part_ref: "p-00000000000000aa", source: nil}},
      {"code", "thread_show_file", %{"files" => [%{"path" => path}]},
       %{files: [%{path: path, name: "station.ex", lines: "1-40"}]}}
    ]

    events =
      for {id, tool, input, output} <- widgets ++ others,
          event <- shown(id, tool, input, output) do
        event
      end

    play!("Show the stations.", next_reply(), events)

    # What a page reads when its line dropped and it opens again.
    at = DateTime.utc_now()
    asked = %{message_id: "asked", role: :user, at: at, text: "Show the stations.", tools: []}

    said =
      for {id, tool, input, output} <- widgets ++ others do
        call = %{call_id: id, name: "mcp__ontic__" <> tool, input: input}
        call = Map.put(call, :output, Jason.encode!(output))
        %{message_id: "on-#{id}", role: :assistant, at: at, text: on(id), tools: [call]}
      end

    config = Ontic.Env.get(Ontic.FakeHarness, [])
    TestEnv.put(Ontic.FakeHarness, Keyword.put(config, :history, [asked | said]))
  end

  # Three decisions, a held call and a draft wait in the thread that is at work.
  defp ask_wave35 do
    id = :persistent_term.get(:live_replies)
    session = Ontic.Repo.get!(Ontic.Sessions.Session, id)
    row = %{agent_id: session.agent_id, session_id: id, project_id: nil, turn: 1}

    picture = picture(session, "Sign.png", 320, 200)

    for {topic, question} <- [
          {"Color of the harbor sign", "Blue as before, or **green** like the boats?"},
          {"When the shop opens", "Open at 8 on weekdays?"},
          {"Which brushes to order", "The flat ones, or both kinds?"}
        ] do
      {:ok, _hold} =
        Ontic.Holds.open_decision_ask(row, %{
          topic: topic,
          question: question,
          about: if(topic =~ "harbor", do: [picture]),
          impact:
            Enum.map_join(1..14, "\n", &"- Shelf #{&1} is full of the paint that is left over."),
          recommendation: "The first one",
          options: [
            %{"label" => "The first one", "summary" => "What we did last year"},
            %{"label" => "The other one", "summary" => "Costs 40 more"},
            %{"label" => "Wait a week"}
          ]
        })
    end

    call = %Ontic.Runtime.Gate.Call{
      tool: "Bash",
      command: "rm -rf /srv/paint/old-labels",
      cwd: "/srv/paint"
    }

    {:ok, _hold} = Ontic.Holds.open_tool(row, call, :delete, "wave35-#{System.unique_integer()}")
  end

  # A decision about a tall and a wide picture.
  defp seed_wave58 do
    seed_wave21("map-room")
    id = :persistent_term.get(:live_replies)
    session = Ontic.Repo.get!(Ontic.Sessions.Session, id)

    {:ok, _hold} =
      Ontic.Holds.open_decision_ask(
        %{agent_id: session.agent_id, session_id: id, project_id: nil, turn: 1},
        %{
          topic: "Map for the harbor wall",
          question: "Which of the two maps goes on the wall?",
          about: [
            picture(session, "Tall.png", 536, 1500),
            picture(session, "Wide.png", 1800, 600)
          ],
          options: [%{"label" => "The tall one"}, %{"label" => "The wide one"}]
        }
      )
  end

  # A picture as a decision's payload names it.
  defp picture(session, name, width, height) do
    {:ok, kept} =
      Ontic.Attachments.put(
        Ontic.Attachments.scope(session),
        IO.iodata_to_binary(photo(width, height)),
        name
      )

    kept
    |> Map.take([:id, :name, :mime, :width, :height])
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.put("kind", "image")
  end

  defp shown(id, tool, input, output) do
    [
      %{"event" => "text_delta", "message_id" => "on-#{id}", "text" => on(id)},
      %{"event" => "message_done", "message_id" => "on-#{id}"},
      %{
        "event" => "tool_started",
        "name" => "mcp__ontic__" <> tool,
        "input" => input,
        "call_id" => id
      },
      %{
        "event" => "tool_updated",
        "status" => "completed",
        "output" => Jason.encode!(output),
        "call_id" => id
      }
    ]
  end

  defp on(id),
    do: "What #{id} says. " <> String.duplicate("It reads the air once a minute. ", 12)

  # The first with all a preview shows, the second as an older release sends it.
  defp lanterns do
    hit = %{
      "place" => "chat",
      "id" => "harbor-lights",
      "name" => "Harbor lights",
      "agent" => "Harbor PM",
      "snippet" => "The lantern at the north pier burns again.",
      "whole" => true,
      "at" => DateTime.utc_now()
    }

    text =
      "The lantern at the north pier burns again.\n\n" <>
        String.duplicate("The keeper changed the wick and wrote it in the book. ", 14)

    more = %{
      "text" => text,
      "by" => "agent",
      "asked" => "Is the north pier dark tonight?",
      "turn" => 12,
      "project" => "Harbor"
    }

    [Map.merge(hit, more), %{hit | "id" => "old-pier", "name" => "Old pier"}]
  end

  # A question of another thread, which stands above the message field of every one, comes
  # and goes.
  defp seed_wave31 do
    seed_wave21("room-at-the-end")

    {:ok, %{agent: desk}} =
      Agents.create(:owner, %{
        slug: "stock-desk",
        name: "Stock desk",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    :persistent_term.put(:stock_desk, ToolsHelpers.session!(desk, %{status: :idle}))
  end

  defp ask_wave31 do
    session = :persistent_term.get(:stock_desk)

    {:ok, hold} =
      Ontic.Holds.open_decision_ask(
        %{agent_id: session.agent_id, session_id: session.id, project_id: nil, turn: 1},
        %{
          topic: "Stock count",
          question: "Count the shelves on Sunday, or leave it for the week after?",
          options: [%{"label" => "Sunday"}, %{"label" => "Later"}]
        }
      )

    :persistent_term.put(:wave31, hold.id)
  end

  defp answer_wave31,
    do: {:ok, _} = Ontic.Holds.answer_decision(:persistent_term.get(:wave31), "Sunday")

  # A turn that Ontic starts with `text`: a call, then a reply that comes in pieces.
  defp live_reply!(text) do
    n = next_reply()
    words = String.split("Row #{n} matches its notes and needs nothing more.", ~r/(?<= )/)
    reply!(text, n, words)
  end

  @long_words for(n <- 1..6, do: "Shelf #{n} holds the parts that its notes name.\n\n") ++
                ["That is all."]

  # A reply that takes a while, at the pace a person sees: a long block of code.
  defp long_reply! do
    [head | lines] = long_reply()
    # A piece takes 40 ms, and a paragraph a while longer to write.
    slow = Enum.flat_map(@long_words, &["", "", "", "", "", "", &1])
    reply!("Check it.", next_reply(), [head] ++ lines ++ slow)
  end

  # A long block of code, then paragraphs, each a block of its own.
  defp long_reply do
    lines = for n <- 1..120, do: "  shelf_#{n} = count(parts, #{n})\n"
    ["The count, in short.\n\n```elixir\n"] ++ lines ++ ["```\n\n"]
  end

  # The same reply in the two linked threads that stand open, as their machine tells it.
  defp linked_reply do
    entry = %{"id" => "msg-linked-#{System.unique_integer([:positive])}", "type" => "agent"}
    entry = Map.merge(entry, %{"head" => true, "at" => DateTime.to_iso8601(DateTime.utc_now())})

    pieces = (long_reply() |> Enum.chunk_every(2) |> Enum.map(&Enum.join/1)) ++ @long_words

    text =
      Enum.reduce(pieces, "", fn piece, text ->
        tell_linked(Map.merge(entry, %{"text" => text <> piece, "done" => false}))
        Process.sleep(if String.starts_with?(piece, "Shelf"), do: 250, else: 60)
        text <> piece
      end)

    tell_linked(Map.merge(entry, %{"text" => text, "done" => true, "reply" => true}))
  end

  defp tell_linked(entry), do: tell_linked("entries", %{"entries" => [entry]})

  defp tell_linked(event, data) do
    data = "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

    for width <- ~w(1440 390),
        {owner, ref} <- [:persistent_term.get({:linked_page, "log-" <> width}, nil)],
        do: send(owner, {:remote_thread, ref, {:data, data}})
  end

  # The turn of plan_turn/0 on another machine, as its stream tells it.
  defp linked_plan do
    tell_linked("status", %{"status" => "running", "live" => %{"text" => "Reading the gauges"}})

    for status <- [at_ten(), settled()] do
      tell_linked("plan", %{"plan" => piers(status)})
      Process.sleep(7000)
    end

    tell_linked("plan", %{"plan" => []})
    tell_linked("status", %{"status" => "idle"})
  end

  defp next_reply,
    do: (Ontic.Runtime.info(:persistent_term.get(:live_replies)).turn_seq || 0) + 1

  defp reply!(text, n, words) do
    call = %{"call_id" => "live-#{n}"}

    events =
      [
        Map.merge(call, %{"event" => "tool_started", "name" => "Bash", "summary" => "ls"}),
        Map.merge(call, %{"event" => "tool_updated", "status" => "completed", "summary" => "ok"})
      ] ++
        Enum.flat_map(words, fn word ->
          [
            %{"event" => "text_delta", "message_id" => "live-#{n}", "text" => word},
            %{"sleep" => 40}
          ]
        end) ++ [%{"event" => "message_done", "message_id" => "live-#{n}"}]

    play!(text, n, events)
  end

  defp play!(text, n, events) do
    id = :persistent_term.get(:live_replies)
    file = Path.join(TestTmp.dir!("live-replies"), "#{n}.jsonl")
    File.write!(file, Enum.map_join(events, &(Jason.encode!(&1) <> "\n")))
    via = "pr-watch-#{Ecto.UUID.generate()}-ok"
    :ok = Ontic.Runtime.send_system(id, "#{text}\n!replay #{file}", "pr.watch", via)
    replied!(id, n)
  end

  defp replied!(id, n, tries \\ 2400) do
    case Ontic.Runtime.info(id) do
      %{status: :idle, turn_seq: ^n} -> :ok
      _busy when tries > 0 -> Process.sleep(25) && replied!(id, n, tries - 1)
      busy -> raise "turn #{n} did not end: #{inspect(Map.take(busy, [:status, :turn_seq]))}"
    end
  end

  # The first messages of the threads the probe opened go to an agent, which stays at work.
  defp start_wave25 do
    fake = Ontic.FakeHarness
    config = Ontic.Env.get(Ontic.Harness, [])
    fake.setup(keep_paths: true, answers: false)
    TestEnv.put(Ontic.Harness, modules: %{codex: fake, claude: fake})
    TestEnv.put(Ontic.Watches, ready: true)
    Enum.each(new_threads(), &start_wave25/1)
    TestEnv.put(Ontic.Harness, config)
  end

  defp start_wave25(%{id: id}) do
    import Ecto.Query, only: [from: 2]

    for job <- Ontic.Repo.all(from j in Oban.Job, where: j.args["thread"] == ^id) do
      :ok = ThreadLive.Kept.perform(job)
      Ontic.Repo.delete!(job)
    end
  end

  # A chat that a night desk's thread leads to: what it started here and on annex, its
  # program's own agents, and what is over.
  defp seed_wave39 do
    seed_wave21("harbor-crew")
    crew = Agents.get("harbor-crew")
    now = DateTime.utc_now()
    ago = &DateTime.add(now, -&1, :second)

    own = fn attrs ->
      base = %{harness: :claude, model: "claude-opus-5-5", profile: "personal"}
      ToolsHelpers.session!(crew, Map.merge(base, Map.new(attrs)))
    end

    opened = fn title, from ->
      bind = Ontic.Threads.Starter.agent("Harbor crew", from)
      {:ok, thread} = Ontic.Threads.create_standalone(%{title: title}, by: :owner, bind: bind)
      thread
    end

    chat = "chat:" <> crew.id
    plan = opened.("Plan the crane slots for January", chat)
    asker = own.(thread_id: plan.id, started_at: ago.(862))

    own.(
      thread_id: opened.("Check the tide table", "thread:" <> plan.id).id,
      started_at: ago.(188)
    ).id
    |> in_tool("Read", %{"file_path" => "tides.csv"})

    flow_wave39(asker, own, ago)

    own.(
      kind: :helper,
      title: "Compare the rope offers",
      status: :waiting,
      parent_session_id: asker.id,
      started_at: ago.(260)
    )
    |> Ontic.RuntimeCase.ask_hold!(390)

    merged = own.(status: :ended, end_reason: :finished, ended_at: ago.(1500))

    worker = %Ontic.Workers.Worker{
      ticket_ref: "crane-5",
      title: "Paint the crane rails",
      repo: "/made-up/quay",
      status: :started,
      domain: :personal,
      session_id: merged.id,
      started_by_session_id: asker.id,
      merged_at: ago.(1500)
    }

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "A worker that is done", fn _change ->
        {:ok, Ontic.Repo.insert!(worker)}
      end)

    own.(
      thread_id: opened.("Quay lights", "thread:" <> plan.id).id,
      status: :idle,
      started_at: ago.(4000)
    )

    for {title, minutes} <- [{"Old quay map", 50}, {"Berth names", 90}, {"Winter rota", 200}] do
      opened.(title, "thread:" <> plan.id)
      |> Ecto.Changeset.change(settled_at: ago.(60 * minutes))
      |> Ontic.Repo.update!()
    end

    Ontic.Repo.insert!(%Ontic.Fleet.RemoteNotify{
      peer: "annex",
      ticket_ref: "crane-7",
      starter_session_id: asker.id,
      starter_agent_id: crew.id,
      starter_thread_id: plan.id
    })

    worker = %{
      "ref" => "crane-7",
      "ticket_id" => "crane-7",
      "title" => "Count the crane hours per berth",
      "state" => "running",
      "harness" => "codex",
      "last_action" => "Bash mix test",
      "session_id" => Ecto.UUID.generate(),
      "at" => DateTime.to_iso8601(ago.(862))
    }

    agent = %{
      "key" => "worker:crane-7",
      "slug" => "crane-7",
      "name" => "Count the crane hours per berth",
      "presence" => "working",
      "open" => true,
      "harness" => "codex",
      "runs" => "GPT-6.2 Sol · High",
      "last_active_at" => DateTime.to_iso8601(ago.(862))
    }

    FleetStub.peer!("annex", %{
      status: :online,
      last_seen_at: now,
      snapshot: Map.merge(FleetStub.snapshot(), %{"workers" => [worker], "agents" => [agent]})
    })

    play!("Plan January.", next_reply(), [
      %{"event" => "work_started", "work_id" => "w1", "name" => "Read the harbor rules"},
      %{"event" => "text_delta", "message_id" => "crew", "text" => "One agent reads the rules."},
      %{"event" => "message_done", "message_id" => "crew"}
    ])
  end

  # Rows of every kind with work finished under them in the last day: eight counts each, the
  # oldest first.
  defp seed_wave57 do
    now = DateTime.utc_now()
    owner = Agents.get(Ontic.Threads.plain_slug())

    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Quay", slug: "quay", domain: :personal})

    rows = [
      {"Tide table", [1, 0, 0, 2, 0, 0, 1, 0], %{}},
      {"Crane slots for January", [0, 0, 3, 1, 0, 2, 3, 4], %{usage: %{"input" => 130_300_000}}},
      {"Rope orders", [3, 0, 1, 0, 0, 2, 5, 9],
       %{usage: %{"input" => 24_600_000}, watched: true, below: 12}},
      {"Anchor log", [0, 2, 0, 1, 0, 0, 4, 6], %{status: :ended, below: 1}},
      {"Harbor rebuild", [2, 5, 9, 4, 0, 6, 12, 8], %{status: :running, below: 3, unread: true}},
      {"Dredging plan", [0, 0, 1, 2, 0, 3, 4, 5], %{ask: 57, below: 2}},
      {"Quay lights", [0, 0, 0, 0, 2, 5, 7, 6], %{watched: true}},
      {"Berth names", [0, 1, 0, 0, 0, 0, 0, 0], %{pinned: true}},
      {"Count the crane hours of every berth along the north quay before the new season",
       [0, 0, 4, 2, 1, 0, 0, 3], %{}},
      {"Ferry timetable", [0, 0, 0, 1, 6, 2, 0, 1], %{ask: 56}},
      {"Sort the mooring lines", [0, 1, 0, 0, 2, 0, 1, 3],
       %{
         under: "Harbor rebuild",
         status: :running,
         usage: %{"input" => 98_700_000},
         below: 1,
         unread: true
       }},
      {"Splice the stern ropes and put the spare ones back in the shed by the slipway",
       [0, 0, 0, 0, 0, 1, 0, 2], %{under: "Sort the mooring lines", unread: true}},
      {"Winter rota", [0, 0, 0, 0, 0, 0, 0, 0], %{}},
      # Its size follows the project's name.
      {"Mooring fees", [0, 1, 0, 2, 0, 0, 3, 4],
       %{project: true, status: :running, usage: %{"input" => 168_900_000}}},
      {"Pilot rota", [0, 0, 0, 0, 0, 0, 0, 0], %{watched: true, usage: %{"input" => 38_200_000}}},
      # A pin and a clock behind a name of two lines, and behind one that takes more.
      {"Harbor state assessment and repair plans", [0, 0, 0, 0, 0, 0, 1, 2],
       %{pinned: true, watched: true, usage: %{"input" => 38_200_000}}},
      {"Check the winch logs of the whole west harbor for rust and for worn cables before the spring storms",
       [0, 0, 0, 0, 0, 0, 0, 0], %{pinned: true, watched: true}},
      {"Tug roster", [0, 0, 0, 0, 0, 0, 0, 0], %{ask: 58, below: 11, watched: true}},
      {"Paint order", [0, 0, 0, 0, 0, 0, 0, 0], %{below: 4}}
    ]

    for {title, parts, more} <- rows do
      {:ok, thread} =
        if more[:project],
          do: Ontic.Threads.create(project, %{title: title}, by: :owner),
          else: Ontic.Threads.create_standalone(%{title: title}, by: :owner)

      if more[:pinned], do: {:ok, _} = Ontic.Threads.pin(thread)

      if more[:under] do
        parent = Ontic.Repo.get_by!(Ontic.Threads.Thread, title: more.under)

        thread
        |> Ecto.Changeset.change(parent_thread_id: parent.id, started_by: :agent)
        |> Ontic.Repo.update!()
      end

      asker =
        ToolsHelpers.session!(owner, %{
          thread_id: thread.id,
          status: if(more[:ask], do: :waiting, else: more[:status] || :idle),
          usage: more[:usage] || %{},
          unread_mark_at: if(more[:unread], do: now),
          end_reason: if(more[:status] == :ended, do: :crashed),
          ended_at: if(more[:status] == :ended, do: now)
        })

      if more[:ask], do: Ontic.RuntimeCase.ask_hold!(asker, more.ask)
      if more[:watched], do: watch_wave57(thread, now)

      for _ <- List.duplicate(nil, more[:below] || 0),
          do: ToolsHelpers.session!(owner, %{kind: :helper, parent_session_id: asker.id})

      for {count, nth} <- Enum.with_index(parts), _ <- List.duplicate(nil, count) do
        ToolsHelpers.session!(owner, %{
          kind: :helper,
          parent_session_id: asker.id,
          status: :ended,
          end_reason: :finished,
          ended_at: DateTime.add(now, -(24 * 60 - nth * 180 - 90), :minute)
        })
      end
    end

    row = fn slug, name, counts ->
      Map.merge(
        %{
          "key" => "thread:" <> slug,
          "slug" => slug,
          "name" => name,
          "presence" => "idle",
          "harness" => "codex",
          "open" => true,
          "domain" => "work",
          "last_active_at" => DateTime.to_iso8601(now),
          "owner_last_wrote_at" => DateTime.to_iso8601(now)
        },
        counts
      )
    end

    rows = [
      row.("ship-log", "Ship log", %{
        "completed_24h" => 24,
        "completed_3h" => [0, 3, 8, 5, 0, 0, 2, 6]
      }),
      # Its Ontic is older and sends the one number.
      row.("buoy-check", "Buoy check", %{"completed_24h" => 9}),
      row.("gull-note", "Gull note", %{
        "unread_reply" => true,
        "finished_at" => DateTime.to_iso8601(now)
      }),
      row.("mast-light", "Mast light", %{
        "unread_reply" => true,
        "finished_at" => DateTime.to_iso8601(now),
        "completed_24h" => 7,
        "completed_3h" => [0, 0, 0, 1, 0, 2, 0, 4]
      })
    ]

    Store.update("sparebox", fn peer ->
      peer
      |> put_in([:snapshot, "capabilities", "thread_tree"], true)
      |> update_in([:snapshot, "agents"], &(&1 ++ rows))
    end)

    changed("sparebox")
  end

  # Two threads of one project, one far busier than the other.
  # A thread with three terminals on a backend that runs nothing. What they show is made up.
  defp seed_wave73 do
    TestEnv.put(Ontic.Terminals, on?: true, backends: [{"rex", Ontic.FakeTerminals}])
    project = Ontic.Projects.get_by_slug("triage")
    {:ok, thread} = Ontic.Threads.create(project, %{title: "Tide tables for March"}, by: :owner)
    :persistent_term.put(:wave73, thread)
  end

  # Terminals of several conversations here, and two on sparebox.
  defp seed_wave83 do
    drop_wave83()
    TestEnv.put(Ontic.Terminals, on?: true, backends: [{"rex", Ontic.FakeTerminals}])
    runs = %{idle_shell?: false, canonical?: true, echo?: true}
    # Its project stays, and seed_wave19 makes one that is called Meadow alone.
    meadow = {"Meadow terminals", :personal, "~/dev/meadow"}
    northstar = {"Northstar API", :work, "~/dev/northstar-api"}

    for {{project, domain, folder}, thread, title, origin, facts} <- [
          {northstar, "Release", "Database migration", :run_in_terminal,
           Map.merge(runs, %{foreground: "sudo", echo?: false})},
          {meadow, "Garden site", "Phoenix dev server", :human,
           Map.put(runs, :foreground, "beam.smp")},
          {meadow, "Garden site",
           "A terminal with a title that is much longer than any row has room for", :agent,
           Map.put(runs, :foreground, "node")},
          {meadow, "Garden site", "Scratch shell", :human, %{foreground: "zsh"}}
        ] do
      slug = "wave83-" <> String.replace(String.downcase(project), " ", "-")

      project =
        Ontic.Projects.get_by_slug(slug, as: :owner) ||
          elem(Ontic.Projects.create(:owner, %{name: project, slug: slug, domain: domain}), 1)

      picks = %{harness: :claude, profile: to_string(domain), title: thread}

      thread =
        Ontic.Repo.get_by(Ontic.Threads.Thread, project_id: project.id, title: thread) ||
          elem(Ontic.Threads.create(project, picks, by: :owner), 1)

      cwd = String.replace_prefix(folder, "~", "/Users/example")
      attrs = %{origin: origin, cwd: cwd, title: title, project_id: project.id}
      {:ok, terminal} = Ontic.Terminals.create("thread:" <> thread.id, domain, attrs)
      Ontic.FakeTerminals.put_facts(terminal.backend_ref, Map.put(facts, :cwd, cwd))
    end

    far = %{
      slug: "weather-far",
      domain: "work",
      access: "read",
      app: "tmux",
      native?: false,
      folder: "/home/example/dev/loom-cli",
      code: nil,
      ended_at: nil
    }

    :persistent_term.put(:wave83_far, [
      Map.merge(far, %{
        id: Ecto.UUID.generate(),
        title: "Build log tail",
        who: "Loom CLI · Release",
        program: "tail",
        state: "running"
      }),
      Map.merge(far, %{
        id: Ecto.UUID.generate(),
        title: "Docker compose",
        who: "Loom CLI · Release",
        program: nil,
        state: "ended",
        code: 1,
        ended_at: DateTime.add(DateTime.utc_now(), -24, :minute)
      })
    ])
  end

  defp drop_wave83 do
    :persistent_term.put(:wave83_far, [])
    import Ecto.Query, only: [from: 2]
    open = from t in Ontic.Terminals.Terminal, where: is_nil(t.closed_at)
    for terminal <- Ontic.Repo.all(open), do: Ontic.Terminals.close(terminal)
    Ontic.Repo.delete_all(Ontic.Terminals.Terminal)
    :ok
  end

  defp no_tmux_wave73 do
    TestEnv.put(Ontic.Terminals, on?: true, backends: [])
    facts = %{tmux: nil, os: {:unix, :linux}, release: "ID=ubuntu\nID_LIKE=debian\n"}
    TestEnv.put(Ontic.Terminals.Setup, facts: facts)
  end

  # A Mac without tmux. Its Homebrew is a script that installs nothing.
  defp mac_wave73(ends) do
    TestEnv.put(Ontic.Terminals, on?: true, backends: [])
    brew = Path.join(System.tmp_dir!(), "ontic-phone-brew-#{System.pid()}")
    File.write!(brew, "#!/bin/sh\nsleep 2\n#{ends}\n")
    File.chmod!(brew, 0o755)
    facts = %{tmux: nil, os: {:unix, :darwin}, release: "", brew: brew}
    TestEnv.put(Ontic.Terminals.Setup, facts: facts)
  end

  defp three_wave73 do
    TestEnv.put(Ontic.Terminals, on?: true, backends: [{"rex", Ontic.FakeTerminals}])

    terminals_wave73([
      {"shell", :human, wave73_tests()},
      {"checks", :run_in_terminal, wave73_diff()},
      {"shell 2", :human, "\e[32mtides\e[0m \e[34m~/quay\e[0m $ "}
    ])
  end

  defp terminals_wave73(wanted) do
    thread = :persistent_term.get(:wave73)

    for terminal <- Ontic.Terminals.shown("thread:" <> thread.id) do
      Ontic.Terminals.close(terminal)
      Ontic.Repo.delete(terminal, allow_stale: true)
    end

    for {title, origin, screen} <- wanted do
      attrs = %{origin: origin, cwd: "/work/quay", title: title}

      {:ok, terminal} =
        Ontic.Terminals.create("thread:" <> thread.id, Ontic.Threads.domain(thread), attrs)

      Ontic.FakeTerminals.print(terminal.backend_ref, screen)
    end

    :ok
  end

  defp ref_wave73(title) do
    thread = :persistent_term.get(:wave73)
    Enum.find(Ontic.Terminals.list("thread:" <> thread.id), &(&1.title == title)).backend_ref
  end

  # A thread whose agent wrote code for a shell, and one where that agent has a terminal of its own.
  defp code_wave76 do
    thread = thread_wave76("Check the gauges")

    text = """
    The tests need the new gauge. Run them once:

    ```sh
    mix test test/quay/moon_test.exs
    ```

    Then bring the table up to date:

    ```bash
    mix ecto.migrate
    mix quay.tides --month march
    ```

    The module looks like this now:

    ```elixir
    def high_waters(day), do: length(tides(day, :high))
    ```
    """

    talk_wave76(thread, fn at ->
      [prompt("How do I check it?", at.(1)), said("code", text, at.(2))]
    end)

    terminals_wave73([])
  end

  defp thread_wave76(title) do
    TestEnv.put(Ontic.Terminals, on?: true, backends: [{"rex", Ontic.FakeTerminals}])
    project = Ontic.Projects.get_by_slug("triage")
    {:ok, thread} = Ontic.Threads.create(project, %{title: title}, by: :owner)
    :persistent_term.put(:wave73, thread)
    thread
  end

  # One ended session of the thread, with what `records` gives for the minutes of its turn.
  defp talk_wave76(thread, records) do
    at = &DateTime.add(DateTime.utc_now(), &1 - 10, :minute)
    {id, pointer} = (&DateTime.to_iso8601(at.(&1))) |> records.() |> List.flatten() |> write!()

    session =
      ToolsHelpers.session!(Agents.get(thread.agent_id), %{
        turn: 0,
        harness: :claude,
        profile: "work",
        domain: :work,
        status: :ended,
        end_reason: :idle,
        thread_id: thread.id,
        harness_session_id: id,
        pointer: pointer,
        started_at: at.(0),
        ended_at: at.(3)
      })

    Ontic.Repo.insert!(%Ontic.Sessions.Turn{
      session_id: session.id,
      seq: 1,
      by: :owner,
      started_at: at.(1),
      ended_at: at.(2)
    })
  end

  # A thread whose agent opened a terminal of its own, beside one that the owner shares.
  defp rows_wave77 do
    thread = thread_wave76("Serve the tide tables")
    agent_wave76()

    %{id: id} =
      Enum.find(Ontic.Terminals.list("thread:" <> thread.id), &(&1.title == "tide server"))

    opened = Jason.encode!(%{terminal: %{id: id, title: "tide server", you_may: "type"}})
    input = %{"title" => "tide server"}

    talk_wave76(thread, fn at ->
      [
        prompt("Show me the tables in the browser.", at.(1)),
        said("m-1", "I start the server in a terminal of its own.", at.(1)),
        thinks_and_calls("m-1", "A server.", "c-1", "mcp__ontic__terminal_open", input, at.(1)),
        result("c-1", opened, at.(1)),
        said("m-2", "Quay runs at http://localhost:4000. Next I commit the tables.", at.(2))
      ]
    end)

    :ok
  end

  defp agent_wave76 do
    terminals_wave73([
      {"shell", :human, wave73_tests()},
      {"checks", :run_in_terminal, wave73_diff()},
      {"tide server", :agent, "$ mix phx.server\r\nRunning Quay at http://localhost:4000\r\n"}
    ])
  end

  defp stage_wave76(command, agent \\ nil) do
    thread = :persistent_term.get(:wave73)
    %{id: id} = Enum.find(Ontic.Terminals.list("thread:" <> thread.id), &(&1.title == "checks"))
    Ontic.Terminals.Hub.stage(id, command, "Tide clerk", agent)
  end

  # Two commands of the thread's agent that Ask first holds in its own terminal.
  defp hold_wave79 do
    import Ecto.Query, only: [from: 2]
    thread = :persistent_term.get(:wave73)
    {:ok, _thread} = Ontic.Threads.update(thread, %{permission: :ask}, by: :owner)

    %{id: id} =
      Enum.find(Ontic.Terminals.list("thread:" <> thread.id), &(&1.title == "tide server"))

    session = Ontic.Repo.one!(from s in Ontic.Sessions.Session, where: s.thread_id == ^thread.id)
    row = %{agent_id: session.agent_id, session_id: session.id, project_id: nil, turn: 1}

    for {command, class} <- [
          {"rm -rf priv/static/tides\nmix quay.tides --month march --piers all", :delete},
          {"mix quay.tides --check", nil}
        ] do
      call = %Ontic.Runtime.Gate.Call{
        tool: "terminal.run",
        command: command,
        cwd: "/tmp",
        input: %{"terminal" => id, "title" => "tide server"}
      }

      digest = "wave79-#{System.unique_integer()}"
      {:ok, _hold} = Ontic.Holds.open_tool(row, call, class, digest)
    end

    :ok
  end

  # What the shell of the first terminal says of its commands (Ontic.Terminals.ShellMarks).
  defp mark_wave76(mark, output \\ "") do
    thread = :persistent_term.get(:wave73)
    [%{id: id, backend_ref: ref} | _] = Ontic.Terminals.list("thread:" <> thread.id)
    Ontic.FakeTerminals.print(ref, output <> "\e]133;#{mark};aid=#{id}\a")
  end

  defp busy_wave76(idle?) do
    thread = :persistent_term.get(:wave73)

    for terminal <- Ontic.Terminals.list("thread:" <> thread.id),
        do: Ontic.FakeTerminals.put_facts(terminal.backend_ref, idle_shell?: idle?)

    :ok
  end

  defp cut_wave73 do
    thread = :persistent_term.get(:wave73)

    for %{id: id} <- Ontic.Terminals.list("thread:" <> thread.id),
        pid = Ontic.Terminals.Supervisor.whereis(id),
        do: Process.exit(pid, :kill)

    :ok
  end

  defp password_wave73(asks?) do
    ref = ref_wave73("checks")

    Ontic.FakeTerminals.put_facts(ref,
      canonical?: asks?,
      echo?: false,
      foreground: if(asks?, do: "sudo", else: "sh")
    )

    Ontic.FakeTerminals.print(
      ref,
      if(asks?, do: "sudo make install\r\n[sudo] and now yours: ", else: "\r\n$ ")
    )
  end

  defp native_wave73(on?) do
    ref = ref_wave73("checks")
    Ontic.FakeTerminals.own(ref, if(on?, do: {140, 40}))
  end

  defp long_wave73 do
    ref = ref_wave73("shell")

    for n <- 1..4000,
        do:
          Ontic.FakeTerminals.print(
            ref,
            "line #{n} of the tide gauge, #{String.duplicate("~", rem(n, 60))}\r\n"
          )

    Ontic.FakeTerminals.print(ref, "the end\r\n$ ")
  end

  defp wave73_tests do
    "\e[32mtides\e[0m \e[34m~/quay\e[0m $ mix test\r\n" <>
      "Compiling 4 files (.ex)\r\n\r\n" <>
      "\e[32m..................\e[0m\e[33m*\e[0m\e[32m......\e[0m\r\n\r\n" <>
      "  1) test the moon pulls twice a day (Quay.MoonTest)\r\n" <>
      "     \e[2mtest/quay/moon_test.exs:14\e[0m\r\n" <>
      "     \e[31mAssertion with == failed\e[0m\r\n" <>
      "     \e[36mcode:\e[0m  assert high_waters(day) == 2\r\n" <>
      "     \e[36mleft:\e[0m  \e[31m1\e[0m\r\n     \e[36mright:\e[0m \e[32m2\e[0m\r\n\r\n" <>
      "Finished in \e[35m0.4\e[0m seconds\r\n" <>
      "26 tests, \e[1;31m1 failure\e[0m, \e[33m1 skipped\e[0m\r\n" <>
      "\e[32mtides\e[0m \e[34m~/quay\e[0m $ "
  end

  defp wave73_diff do
    "$ git diff --stat\r\n lib/quay/moon.ex | 6 \e[32m++++\e[31m--\e[0m\r\n" <>
      " lib/quay/tides.ex | 2 \e[32m+\e[31m-\e[0m\r\n 2 files changed\r\n$ "
  end

  defp seed_wave57_project do
    now = DateTime.utc_now()
    pm = Agents.get("triage-pm")
    project = Ontic.Projects.get(pm.project_id, as: :owner)

    for {title, count} <- [{"Sort the harbor mail", 2}, {"Read the harbor log", 32}] do
      {:ok, thread} = Ontic.Threads.create(project, %{title: title}, by: :owner)
      asker = ToolsHelpers.session!(pm, %{thread_id: thread.id, status: :idle})

      for _ <- 1..count do
        ToolsHelpers.session!(pm, %{
          kind: :helper,
          parent_session_id: asker.id,
          status: :ended,
          end_reason: :finished,
          ended_at: DateTime.add(now, -30, :minute)
        })
      end
    end
  end

  # A chat with three turns that did something and one that only talked. Other probes keep the
  # session that their turns go to.
  defp seed_wave69 do
    before = :persistent_term.get(:live_replies, nil)
    seed_wave21("tide-desk")
    id = :persistent_term.get(:live_replies)
    :persistent_term.put(:tide_desk, id)
    if before, do: :persistent_term.put(:live_replies, before)

    list = %{"command" => "ls tables", "description" => "List the tables"}
    test = %{"command" => "mix test", "description" => "Run the table tests"}
    log = %{"command" => "git log -3", "description" => "Show the last commits"}

    edit = %{
      "file_path" => "tables/march.csv",
      "old_string" => "30,4.1",
      "new_string" => "31,4.2"
    }

    said =
      turn_wave69(1, "Which files hold the tide tables?", "They are in tables and tides.csv.", [
        {"Bash", list, "march.csv"},
        {"Read", %{"file_path" => "tides.csv"}, "31,4.2"}
      ]) ++
        turn_wave69(2, "Run the tests of the tables.", "One fails. March has no last row.", [
          {"Bash", test, {:error, "1 test, 1 failure"}},
          {"Bash", log, "a1b2c3 Add March"}
        ]) ++
        turn_wave69(3, "Thanks.", "You are welcome.", []) ++
        turn_wave69(4, "Add the row for March.", "The row is in, and the tests pass.", [
          {"Read", %{"file_path" => "tables/march.csv"}, "30,4.1"},
          {"Edit", edit, "ok"},
          {"Bash", test, "1 test, 0 failures"}
        ])

    # The session counts its turns, and the page finds the one that runs by that number.
    for {%{text: text, message_id: message}, n} <-
          said |> Enum.filter(&(&1.role == :user)) |> Enum.with_index(1) do
      :ok = Ontic.Runtime.send_message(id, message, text <> "\n!reply Done.")
      replied!(id, n)
    end

    :persistent_term.put(:tide_said, said)
    TestEnv.put(Ontic.FakeHarness, histories: %{pointer_wave69(id) => said})
  end

  defp pointer_wave69(id, tries \\ 200) do
    case Ontic.Repo.get!(Ontic.Sessions.Session, id).pointer do
      %{"id" => pointer} -> pointer
      _none when tries > 0 -> Process.sleep(25) && pointer_wave69(id, tries - 1)
    end
  end

  defp turn_wave69(n, ask, reply, calls) do
    from = DateTime.add(DateTime.utc_now(), (n - 6) * 420)
    at = &(from |> DateTime.add(&1) |> DateTime.to_iso8601())

    tools =
      for {{name, input, output}, i} <- Enum.with_index(calls) do
        {error, output} =
          if is_binary(output), do: {false, output}, else: {true, elem(output, 1)}

        %{
          call_id: "tide-#{n}-#{i}",
          name: name,
          input: input,
          output: output,
          error: error,
          started_at: at.(5 + i * 9),
          ended_at: at.(11 + i * 9)
        }
      end

    [
      %{message_id: "tide-ask-#{n}", role: :user, text: ask, tools: [], at: at.(0)},
      %{message_id: "tide-#{n}", role: :assistant, text: reply, tools: tools, at: at.(40)}
    ]
  end

  # Helpers whose context is calm, full by the total alone, near its end, in the largest window,
  # without a window and not begun.
  defp seed_wave85 do
    crew = Agents.get("triage-pm")
    now = DateTime.utc_now()
    yesterday = now |> DateTime.add(-1, :day) |> DateTime.to_date() |> DateTime.new!(~T[11:36:00])
    at = &DateTime.to_iso8601/1

    fills = [
      {:claude,
       %{
         "used" => 108_400,
         "window" => 200_000,
         "input" => 9_210,
         "cached" => 96_400,
         "output" => 2_790,
         "auto_compact_at" => 180_000,
         "at" => at.(now)
       }, 18_400_000},
      {:grok, %{"used" => 215_040, "window" => 256_000, "at" => at.(now)}, 31_200_000},
      {:codex,
       %{
         "used" => 242_900,
         "window" => 258_400,
         "input" => 6_120,
         "cached" => 233_400,
         "output" => 3_380,
         "at" => at.(now)
       }, 24_900_000},
      {:claude,
       %{
         "used" => 1_003_900,
         "window" => 1_000_000,
         "input" => 9_210,
         "cached" => 992_000,
         "output" => 2_690,
         "auto_compact_at" => 967_000,
         "at" => at.(yesterday)
       }, 1_200_000_000},
      {:claude,
       %{
         "used" => 142_300,
         "input" => 8_100,
         "cached" => 131_900,
         "output" => 2_300,
         "at" => at.(now)
       }, 9_700_000},
      {:claude, nil, 0}
    ]

    for {{harness, fill, input}, n} <- Enum.with_index(fills) do
      ToolsHelpers.session!(crew, %{
        id: "01a2c000-0000-7000-8000-00000000085#{n}",
        kind: :helper,
        harness: harness,
        model: "claude-opus-5-5",
        profile: "work",
        domain: :work,
        cwd: "/made-up/greenhouse",
        title: "Read the spring seed list #{n}",
        fill: fill,
        compactions:
          if(harness == :grok, do: [%{"id" => "g", "trigger" => "auto", "pre_tokens" => 231_020}]),
        usage: if(input > 0, do: %{"input" => input, "output" => 2_400_000}, else: %{})
      })
    end
  end

  # Helpers with a summary to open, with Codex's that none can, with a transcript that is gone and
  # with no compaction yet.
  defp seed_compactions(tmp) do
    crew = Agents.get("triage-pm")
    yesterday = DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.to_date()
    at = DateTime.new!(yesterday, ~T[11:36:00.000000])
    now = DateTime.utc_now()
    fill = %{"used" => 1_003_900, "window" => 1_000_000, "at" => DateTime.to_iso8601(now)}

    told = [{-7200, :manual}, {-3600, :auto}, {0, :auto}]
    pointer = Ontic.CompactionStores.grok!(Path.join(tmp, "grok"), "g-1", told, at)
    gone = %{pointer | "id" => "g-2", "store" => "/made-up/updates.jsonl"}

    codex =
      for n <- 1..3 do
        %{
          "id" => "t-1:#{n}",
          "session_id" => "01a2c000-0000-7000-8000-000000000861",
          "at" => at |> DateTime.add(-n, :hour) |> DateTime.to_iso8601(),
          "pre_tokens" => 246_880,
          "post_tokens" => if(n > 1, do: 31_400)
        }
      end

    seeds = [
      %{harness: :grok, pointer: pointer, harness_session_id: "g-1"},
      %{
        harness: :codex,
        compactions: codex,
        compactions_total: 3,
        compactions_backfilled_at: now
      },
      %{harness: :grok, pointer: gone, harness_session_id: "g-2"},
      %{harness: :claude, compactions: [], compactions_total: 0, compactions_backfilled_at: now}
    ]

    for {seed, n} <- Enum.with_index(seeds) do
      runs = %{
        id: "01a2c000-0000-7000-8000-00000000086#{n}",
        kind: :helper,
        model: "claude-opus-5-5",
        profile: "work",
        domain: :work,
        cwd: "/made-up/greenhouse",
        title: "Sort the seed drawers #{n}",
        status: :ended,
        started_at: DateTime.add(at, -1, :day),
        fill: fill,
        usage: %{"input" => 18_400_000, "output" => 2_400_000}
      }

      ToolsHelpers.session!(crew, Map.merge(runs, seed))
    end
  end

  # What agents tell each other in one thread: messages that came in, from here, from another
  # machine and from Ontic, and one turn that sent some, of which one waits and two failed.
  defp seed_wave87 do
    at = &DateTime.add(~U[2026-12-09 10:30:00.000000Z], &1, :minute)
    stamp = &DateTime.to_iso8601(at.(&1))
    owner = Ontic.Identity.display_name()

    [beds, moss, birch] =
      for name <- ["Spring beds", "Moss", "Birch"] do
        {:ok, %{agent: agent}} =
          Agents.create(:owner, %{
            slug: name |> String.downcase() |> String.replace(" ", "-"),
            name: name,
            kind: :chat,
            harness: :claude,
            model: "opus",
            profile: "personal",
            permission: :ask
          })

        agent
      end

    session = fn agent, attrs ->
      %{turn: 0, harness: :claude, profile: "personal", domain: :personal, status: :ended}
      |> Map.merge(%{end_reason: :idle, started_at: at.(0), ended_at: at.(40)})
      |> Map.merge(attrs)
      |> then(&ToolsHelpers.session!(agent, &1))
    end

    moss = session.(moss, %{})
    birch = session.(birch, %{})
    far = Ecto.UUID.generate()

    from = fn name, id, text ->
      "[Ontic: #{name}, session #{id}, sent this with messages.send. Not from #{owner}.]\n\n#{text}"
    end

    bench = "The north bench is free again, so the next seed import can start there. "

    asked = [
      {:owner, nil, "Can the tomato beds start this week?"},
      {:peer, "messages.send", from.("Moss", moss.id, String.duplicate(bench, 5))},
      {:peer, "messages.send", from.("Pip", far, "The valve change is built.")},
      {:system, "recovery", "[Ontic: recovery]\n\nContinue where you left off."},
      {:peer, "messages.send", from.("Birch", birch.id, "The pump login is safe to merge.")},
      {:peer, "messages.send", from.("Moss", moss.id, "4 of 12 trays are in.")}
    ]

    sent = [
      {"moss", "Start the seed import.", {moss.id, at.(8)}},
      {"birch", "Please check the pump login. " <> String.duplicate("Read it twice. ", 24),
       {birch.id, nil}},
      {"pip", "Go ahead with bench 3.", %{status: :delivered, target_name: "Pip"}},
      {"late", "Bench 3 gets water today.",
       %{status: :expired, target_name: "Greenhouse Operator"}},
      {"wait", "Which seedlings stand there?",
       %{status: :queued, target_name: "Greenhouse Operator"}},
      {"last", "The east shelf is yours.", {birch.id, at.(9)}}
    ]

    calls =
      for {id, text, _where} <- sent do
        input = %{"to" => id, "text" => text}
        answer = Jason.encode!(%{message_id: "msg-beds-" <> id})

        [
          thinks_and_calls(
            "beds-calls",
            "Tell them",
            "beds-" <> id,
            "mcp__ontic__messages_send",
            input,
            stamp.(7)
          ),
          result("beds-" <> id, answer, stamp.(7))
        ]
      end

    answer = "Checks are green, so Pip can open the valve on bench 3."

    [first | others] =
      for {{_by, _via, text}, n} <- Enum.with_index(asked),
          do: prompt(text, stamp.(n + 1), "msg-beds-in-#{n}")

    {last, before} = List.pop_at(others, -1)

    records =
      [first, said("beds-first", "Yes, if two things land today.", stamp.(1)), before] ++
        [last, calls, said("beds-answer", answer, stamp.(8))]

    {id, pointer} = records |> List.flatten() |> write!()

    main =
      session.(beds, %{harness_session_id: id, pointer: pointer, last_visit_at: at.(41)})

    for {{by, via, _text}, n} <- Enum.with_index(asked, 1) do
      ends = if n == length(asked), do: at.(9), else: at.(n)
      turn = %Ontic.Sessions.Turn{session_id: main.id, seq: n, by: by, via: via}
      Ontic.Repo.insert!(%{turn | started_at: at.(n), ended_at: ends})
    end

    # It came from another machine, which only its delivery says.
    Ontic.Repo.insert!(%Ontic.Runtime.Inbox.Row{
      session_id: main.id,
      message_id: "msg-beds-in-2",
      sender_session_id: far,
      sender_instance: "greenhouse-box",
      sender_name: "Pip",
      by: :peer,
      via: "messages.send",
      text: "The valve change is built.",
      delivered_at: at.(3)
    })

    for {id, text, where} <- sent do
      message = %{message_id: "msg-beds-" <> id, sender_session_id: main.id, via: "messages.send"}

      case where do
        {to, read_at} ->
          %Ontic.Runtime.Inbox.Row{session_id: to, by: :peer, text: text, delivered_at: read_at}
          |> Map.merge(message)
          |> Ontic.Repo.insert!()

        there ->
          %Ontic.Fleet.Outbox{
            sender_agent_id: beds.id,
            sender_name: beds.name,
            sender_domain: :personal,
            target_instance: "greenhouse-box",
            target_ref: "pip",
            target_session_id: if(there.status == :delivered, do: far),
            body: text,
            expires_at: DateTime.add(DateTime.utc_now(), 1, :hour)
          }
          |> Map.merge(message)
          |> Map.merge(there)
          |> Ontic.Repo.insert!()
      end
    end
  end

  # A helper and a worker with long names, whose headers name the login.
  defp seed_logins_shown do
    crew = Agents.get("triage-pm")

    runs = %{
      harness: :claude,
      model: "claude-opus-5-5",
      effort: :high,
      profile: "work",
      domain: :work,
      cwd: "/made-up/harbor-scheduler-with-a-long-folder-name",
      fill: %{"used" => 76_000, "window" => 200_000}
    }

    parent = ToolsHelpers.session!(crew, runs)

    ToolsHelpers.session!(
      crew,
      Map.merge(runs, %{
        id: "01a2c000-0000-7000-8000-000000000084",
        kind: :helper,
        parent_session_id: parent.id,
        title: "Compare the three offers for the new mooring ropes"
      })
    )

    worker = %{kind: :worker, ticket_ref: "harbor-84a", status: :running}
    session = ToolsHelpers.session!(crew, Map.merge(runs, worker))

    Ontic.WorkersHelpers.insert_worker!(%{
      ticket_ref: "harbor-84a",
      title: "Show the tide table beside every berth of the north quay",
      repo: "/made-up/harbor",
      domain: :work,
      session_id: session.id,
      status: :started
    })
  end

  # A thread whose Usage has long words in each row: many models, workers and harnesses.
  defp seed_wave80 do
    seed_wave21("grain-store")
    agent = Agents.get("grain-store")
    now = DateTime.utc_now()

    used = fn session, model, usd ->
      tokens = %{"input" => 1_200_000, "cache_read" => 21_400_000, "output" => 310_000}
      said = %{"model" => model, "model_confirmed" => true, "cost_usd" => usd}
      Ontic.Usage.Entries.add!(session, Map.merge(tokens, said), now)
    end

    runs = [
      {:claude, "claude-opus-4-6", "personal"},
      {:codex, "gpt-6.3-astra", "team"},
      {:antigravity, "gemini-4-hydrogen", "default"},
      {:claude, "claude-sonnet-5-6", "personal"}
    ]

    own = fn {harness, model, profile}, attrs ->
      base = %{harness: harness, model: model, profile: profile, status: :idle, domain: :personal}
      ToolsHelpers.session!(agent, Map.merge(base, attrs))
    end

    TestEnv.put(Ontic.Terminals, on?: true, backends: [{"rex", Ontic.FakeTerminals}])
    title = "Grain store working folder, second loft"
    attrs = %{origin: :human, cwd: "/made-up/grain-store", title: title}
    {:ok, _} = Ontic.Terminals.create("chat:" <> agent.id, :personal, attrs)

    top = own.(hd(runs), %{})
    used.(top, "claude-opus-4-6", 1284.5)

    for {run, n} <- runs |> Stream.cycle() |> Enum.take(18) |> Enum.with_index(1) do
      ref = "grain-#{n}"
      worker = own.(run, %{kind: :worker, ticket_ref: ref})
      used.(worker, elem(run, 1), 96.25 * n)

      row = %Ontic.Workers.Worker{
        ticket_ref: ref,
        title:
          "Weigh every sack in the north loft and compare it with the harbor's own list, #{n}",
        repo: "/made-up/grain-store",
        status: :started,
        domain: :personal,
        session_id: worker.id,
        started_by_session_id: top.id
      }

      {:ok, _} =
        Ontic.Ledger.transact({:system, :test}, "A worker with a long name", fn _change ->
          {:ok, Ontic.Repo.insert!(row)}
        end)
    end
  end

  # A home with repos in it, one of them real, so that its size is known.
  defp seed_wave82 do
    seed_wave44()

    if Store.get("boathouse") == nil do
      FleetStub.peer!("boathouse", %{
        status: :online,
        last_seen_at: DateTime.utc_now(),
        snapshot: %{"waiting" => [], "agents" => [], "workers" => []}
      })

      start_supervised!({Ontic.Fleet.Peer, name: "boathouse", callers: [self()]}, id: :boathouse)
    end

    home = Path.join(File.cwd!(), ".phone-home-#{System.pid()}")
    :persistent_term.put(:before_wave82, Ontic.Env.get(Ontic.Repos, []))
    on_exit(fn -> File.rm_rf!(home) end)

    for folder <- ~w(Documents Music dev/work/rota dev/own/garden-plans dev/own/.attic),
        do: File.mkdir_p!(Path.join(home, folder))

    for {path, remote} <- [
          {"dev/work/loom-cli", @loom},
          {"dev/work/harbor-api", "northwind/harbor-api"},
          {"dev/work/tide-tables-for-every-pier-of-the-harbor", "northwind/tide-tables"},
          {"dev/own/wren-notes", "octocat/wren-notes"},
          {"dev/own/kiln", "octocat/kiln"},
          {"dev/own/seed-swap", "octocat/seed-swap"}
        ] do
      path = Path.join(home, path)
      File.mkdir_p!(path)
      File.write!(Path.join(path, "README.md"), "Notes\n")
      me = ~w(-c user.name=Someone -c user.email=someone@example.com)

      for args <- [
            ~w(init --quiet --initial-branch main),
            ["remote", "add", "origin", "git@github.com:#{remote}.git"],
            ~w(add README.md),
            me ++ ~w(commit --quiet --message notes)
          ],
          do: {_said, 0} = System.cmd("git", ["-C", path | args])
    end

    TestEnv.put(Ontic.Repos,
      roots: [Path.join(home, "dev/work"), Path.join(home, "dev/own")],
      domain_rules: [
        {Path.join(home, "dev/work"), :work},
        {Path.join(home, "dev/own"), :personal}
      ],
      work_owners: ["northwind"]
    )

    Ontic.Repos.Catalog.reset!()
    :ok = Ontic.Repos.Catalog.ensure_loaded()
  end

  defp drop_wave82 do
    TestEnv.put(Ontic.Repos, :persistent_term.get(:before_wave82))
    Ontic.Repos.Catalog.reset!()
    :ok = Ontic.Repos.Catalog.ensure_loaded()
  end

  defp seed_daybreak do
    daybreak_login("work")

    {:ok, _thread} =
      Ontic.Threads.create_standalone(
        %{
          title: "Check the harbour locks",
          harness: :codex,
          profile: "work",
          model: "gpt-6.2-sol"
        },
        by: :owner
      )
  end

  # A Codex login that has Daybreak for its older models.
  defp daybreak_login(profile) do
    data =
      for line <- File.stream!("test/fixtures/codex/probe_models_work.jsonl"),
          %{"dir" => "in", "msg" => %{"result" => %{"data" => [%{"model" => _} | _] = data}}} <-
            [Jason.decode!(line)],
          model <- data,
          do: model

    models = Ontic.Harness.Codex.model_entries(data)
    :ok = Ontic.Harness.Models.Catalog.put(:codex, profile, models)

    login = %{
      signed_in?: true,
      name: "Harbour Works",
      key: "harbour",
      since: nil,
      at: DateTime.utc_now()
    }

    hosts = Ontic.HostCatalog.snapshot()
    :persistent_term.put(:before_daybreak, :persistent_term.get(:before_daybreak, hosts))

    Ontic.HostCatalog.put_for_test(%{
      hosts
      | profiles: Map.put(hosts.profiles, :codex, [profile]),
        accounts: Map.put(hosts.accounts, {:codex, profile}, login)
    })
  end

  # A Codex helper in the middle of its turn, on a model that has Daybreak.
  defp seed_helper_picks do
    daybreak_login("personal")
    id = "01a2c000-0000-7000-8000-000000000085"
    runs = %{harness: :codex, model: "gpt-6-sol", effort: :high, profile: "personal"}
    runs = Map.put(runs, :domain, :personal)

    if Ontic.Runtime.whereis(id) do
      # The pick of the last round is taken back.
      :ok = Ontic.Helpers.switch(id, Map.merge(runs, %{access_program: nil}))
    else
      parent = ToolsHelpers.session!(Agents.get("triage-pm"), runs)

      row =
        ToolsHelpers.session!(
          Agents.get("helper"),
          Map.merge(runs, %{
            id: id,
            kind: :helper,
            status: :starting,
            turn: 0,
            parent_session_id: parent.id,
            title: "Compare the three offers for the new mooring ropes"
          })
        )

      fake = Ontic.FakeHarness
      fake.setup(keep_paths: true)
      TestEnv.put(Ontic.Harness, modules: %{codex: fake, claude: Ontic.Harness.Claude})
      {:ok, ^id} = Ontic.Runtime.start_session(row.agent_id, resume: row)
      say = "!reply The second offer is cheapest.\n!hang"
      :ok = Ontic.Runtime.send_message(id, "ropes", say)
    end
  end

  # Its next turn, which goes on, and a helper beside it.
  defp work_wave69 do
    id = :persistent_term.get(:tide_desk)
    now = DateTime.utc_now()

    helper =
      ToolsHelpers.session!(Agents.get("tide-desk"), %{
        kind: :helper,
        title: "Compare the two tide tables",
        harness: :claude,
        model: "claude-opus-5-5",
        effort: :high,
        profile: "personal",
        parent_session_id: id,
        started_at: DateTime.add(now, -95)
      })

    in_tool(helper.id, "Read", %{"file_path" => "tides.csv"})
    test = self()

    # It still owes its answer.
    spawn_link(fn ->
      {:ok, _} =
        Registry.register(Ontic.Runtime.Registry, Ontic.Helpers.Watcher.key(helper.id), nil)

      send(test, :owes)
      Process.sleep(:infinity)
    end)

    receive do: (:owes -> :ok)

    call = %{"event" => "tool_started", "name" => "Bash", "summary" => ""}
    test = %{"command" => "mix test", "description" => "Run all tests"}
    check = %{"command" => "mix tides.check", "description" => "Check every table"}
    done = %{"event" => "tool_updated", "status" => "completed", "output" => "ok"}
    file = Path.join(TestTmp.dir!("tide-desk"), "work.jsonl")

    events = [
      Map.merge(call, %{"call_id" => "tide-now", "input" => test}),
      Map.merge(done, %{"call_id" => "tide-now", "summary" => ""}),
      Map.merge(call, %{"call_id" => "tide-open", "input" => check})
    ]

    File.write!(file, Enum.map_join(events, &(Jason.encode!(&1) <> "\n")))
    via = "pr-watch-#{Ecto.UUID.generate()}-ok"

    :ok =
      Ontic.Runtime.send_system(id, "Check them all.\n!replay #{file}\n!hang", "pr.watch", via)
  end

  # A row that wakes at a time, a pinned one that wakes for its pull request, and one put away.
  defp seed_wave61 do
    now = DateTime.utc_now()
    owner = Agents.get(Ontic.Threads.plain_slug())

    [night, _lamp, away] =
      for title <- ["Night round", "Lamp oil", "Paint the buoys"] do
        {:ok, thread} = Ontic.Threads.create_standalone(%{title: title}, by: :owner)
        ToolsHelpers.session!(owner, %{thread_id: thread.id, status: :idle})
        if title != "Paint the buoys", do: watch_wave57(thread, now)
        if title == "Lamp oil", do: {:ok, _} = Ontic.Threads.pin(thread)
        thread
      end

    Ontic.Repo.insert!(%Ontic.Watches.Watch{
      kind: :interval,
      domain: :personal,
      target_type: :thread,
      target_id: night.id,
      created_by_agent_id: owner.id,
      label: "Look at the lights",
      interval_seconds: 10_800,
      next_run_at: DateTime.add(now, 3, :hour)
    })

    {:ok, _} = Ontic.Threads.snooze(away, DateTime.add(now, 1, :day))
    changed("sparebox")
  end

  # What will wake a row.
  defp watch_wave57(thread, now) do
    Ontic.Repo.insert!(%Ontic.PrWatcher.Watch{
      repo_slug: "harbor/quay",
      pr_number: 56,
      domain: :personal,
      target_kind: :thread,
      target_ref: thread.id,
      status: :active,
      checks_state: :pending,
      review_state: :review_required,
      mergeable: :mergeable,
      details: %{"title" => "feat: lights follow the tide"},
      last_checked_at: now,
      last_succeeded_at: now,
      state_changed_at: now,
      next_check_at: DateTime.add(now, 1, :hour),
      expires_at: DateTime.add(now, 30, :day)
    })
  end

  # A thread with tickets, pull requests and a changed folder.
  defp seed_wave42(tmp) do
    crew = Agents.get("harbor-crew")
    bind = Ontic.Threads.Starter.agent("Harbor crew", "chat:" <> crew.id)

    {:ok, thread} =
      Ontic.Threads.create_standalone(%{title: "Rebuild the quay scheduler"},
        by: :owner,
        bind: bind
      )

    # A thread of work, as one that began on a work login.
    thread
    |> Ecto.Changeset.change(
      domain: :work,
      harness: :claude,
      profile: "work",
      model: "claude-opus-5-5"
    )
    |> Ontic.Repo.update!()

    {:ok, _quiet} =
      Ontic.Threads.create_standalone(%{title: "Weekly crane rota"}, by: :owner, bind: bind)

    folder = Path.join(tmp, "quay-scheduler")
    File.mkdir_p!(Path.join(folder, "lib/quay"))
    git = &({_out, 0} = System.cmd("git", ["-C", folder | &1], stderr_to_stdout: true))
    git.(~w(init --quiet --initial-branch feat/tide-aware-slots))
    lines = &Enum.map_join(&1, "\n", fn n -> "slot #{n}" end)
    File.write!(Path.join(folder, "lib/quay/slots.ex"), lines.(1..40))
    File.write!(Path.join(folder, "lib/quay/tides.ex"), lines.(1..20))
    git.(~w(add --all))

    git.(~w(-c user.name=Ontic -c user.email=test@ontic.invalid commit --quiet --message init))
    File.write!(Path.join(folder, "lib/quay/slots.ex"), lines.(8..96))
    File.write!(Path.join(folder, "lib/quay/tides.ex"), lines.(1..24))
    File.write!(Path.join(folder, "lib/quay/moon.ex"), lines.(1..12))
    diff = Ontic.Worktrees.Diff
    {:ok, listing} = diff.list(folder, :uncommitted, "origin/main", diff.max_files())
    stub = Ontic.Env.get(diff, [])
    answers = Map.put(stub[:answers] || %{}, folder, %{uncommitted: listing.files})
    TestEnv.put(diff, Keyword.put(stub, :answers, answers))

    asker =
      ToolsHelpers.session!(Agents.get(Ontic.Threads.plain_slug()), %{
        harness: :claude,
        model: "claude-opus-5-5",
        effort: :high,
        profile: "work",
        domain: :work,
        thread_id: thread.id,
        cwd: folder,
        fill: %{"used" => 76_000, "window" => 200_000}
      })

    tickets = [
      {"quay-4f", "Slots follow the tide table", "in_progress"},
      {"quay-7c", "Warn before a berth runs dry", "open"},
      {"quay-2a", "Read the moon phases once a day", "closed"},
      {"quay-9d", "Show the next low water", "open"}
    ]

    Ontic.Bw.Store.put_for_test(
      %{path: folder, slug: "quay", name: "Quay", domain: :work},
      for {id, title, status} <- tickets do
        %{
          "id" => id,
          "title" => title,
          "status" => status,
          "updated_at" => "2026-12-08T10:00:00Z"
        }
      end
    )

    # One of the other domain, which a link for work alone never hears of.
    Ontic.Bw.Store.put_for_test(
      %{path: folder <> "-garden", slug: "garden", name: "Garden", domain: :personal},
      [
        %{
          "id" => "rose-1a",
          "title" => "Prune the roses",
          "status" => "open",
          "updated_at" => "2026-12-08T10:00:00Z"
        }
      ]
    )

    Ontic.Repo.insert!(%Ontic.Bw.Opened{session_id: asker.id, ticket_id: "rose-1a"})

    for {id, title, _status} <- tickets do
      Ontic.WorkersHelpers.insert_worker!(%{
        ticket_ref: id,
        title: title,
        repo: folder,
        domain: :work,
        started_by_session_id: asker.id,
        status: :started,
        stopped_at: DateTime.utc_now()
      })
    end

    now = DateTime.utc_now()

    for {number, title, checks, status} <- [
          {41, "feat: slots follow the tide table", :failure, :active},
          {38, "feat: read the moon phases", :success, :active}
        ] do
      Ontic.Repo.insert!(%Ontic.PrWatcher.Watch{
        repo_slug: "harbor/quay",
        pr_number: number,
        domain: :work,
        target_kind: :thread,
        target_ref: thread.id,
        status: status,
        checks_state: checks,
        review_state: :review_required,
        mergeable: :mergeable,
        details: %{"title" => title},
        last_checked_at: now,
        last_succeeded_at: now,
        state_changed_at: now,
        next_check_at: DateTime.add(now, 1, :hour),
        expires_at: DateTime.add(now, 30, :day)
      })
    end

    # sparebox runs the same thread, as its snapshot tells it.
    watches =
      for {number, checks} <- [{38, "success"}, {41, "failure"}] do
        %{
          "id" => "far-#{number}",
          "repo_slug" => "harbor/quay",
          "pr_number" => number,
          "domain" => "work",
          "target_kind" => "thread",
          "target_ref" => thread.id,
          "status" => "active",
          "checks_state" => checks,
          "last_succeeded_at" => DateTime.to_iso8601(now)
        }
      end

    Store.update("sparebox", &put_in(&1.snapshot["pr_watches"], watches))
    changed("sparebox")
  end

  # GitHub refuses a watch of that thread, and the linked desk of invoices says the same.
  defp watch_fails do
    Ontic.PrWatcher.Watch
    |> Ontic.Repo.get_by!(repo_slug: "harbor/quay", pr_number: 41)
    |> Ecto.Changeset.change(status: :errored, error: "GitHub asks for a new sign-in")
    |> Ontic.Repo.update!()

    :persistent_term.put(:watch_failed, true)
  end

  # A flow at its second of three stages. Two of its steps have run or run now.
  defp flow_wave39(asker, own, ago) do
    run =
      Ontic.Repo.insert!(%Ontic.Flows.Run{
        title: "Weigh the two crane plans",
        mode: :fan_out_join,
        status: :running,
        current_stage: 1,
        parent_session_id: asker.id,
        started_at: ago.(420)
      })

    helper = fn status ->
      own.(kind: :helper, status: status, parent_session_id: asker.id, started_at: ago.(95)).id
    end

    wind = helper.(:running)
    in_tool(wind, "Bash", %{"command" => "mix wind.report"})

    for {stage, name, status, id} <- [
          {0, "Read both plans", :completed, helper.(:idle)},
          {1, "Check the wind", :running, wind},
          {1, "Check the crew", :pending, nil},
          {2, "Choose one", :pending, nil}
        ] do
      Ontic.Repo.insert!(%Ontic.Flows.Step{
        flow_run_id: run.id,
        stage_index: stage,
        name: name,
        prompt: "Do it.",
        status: status,
        session_id: id,
        started_at: if(id, do: ago.(95)),
        finished_at: if(status == :completed, do: ago.(100))
      })
    end
  end

  # Stands in for the live session `id` and says only which tool it is in.
  defp in_tool(id, name, input) do
    test = self()

    spawn_link(fn ->
      {:ok, _} = Registry.register(Ontic.Runtime.Registry, {:in_tool, id}, id)
      send(test, {:in_tool, id})
      say_tool(%{name: name, input: input})
    end)

    receive do: ({:in_tool, ^id} -> :ok)
  end

  defp say_tool(step) do
    receive do
      {:"$gen_call", from, :running_step} -> GenServer.reply(from, step)
      _other -> :ok
    end

    say_tool(step)
  end

  # A turn whose own agent is done when the turn ends.
  defp turn_wave39 do
    n = next_reply()

    done = %{
      "event" => "work_done",
      "status" => "completed",
      "tool_uses" => 9,
      "tokens" => 19_100
    }

    summary = "Both rotas name the same crew. Only the third week differs."

    before = if n > 1, do: [Map.put(done, "work_id", "crew-#{n - 1}")], else: []

    play!(
      "Compare the rotas.",
      n,
      before ++
        [
          %{"event" => "work_started", "work_id" => "rota-#{n}", "name" => "Compare both rotas"},
          Map.merge(done, %{"work_id" => "rota-#{n}", "summary" => summary}),
          # This one goes on after the turn.
          %{
            "event" => "work_started",
            "work_id" => "crew-#{n}",
            "name" => "Read the crew lists of all three quays and note who is missing",
            "agent_type" => "Explore"
          },
          %{
            "event" => "work_updated",
            "work_id" => "crew-#{n}",
            "tool_uses" => 3,
            "tokens" => 17_187,
            "last_action" => "Read"
          },
          %{"event" => "text_delta", "message_id" => "rota-#{n}", "text" => "The rotas agree."},
          %{"event" => "message_done", "message_id" => "rota-#{n}"}
        ]
    )
  end

  # Other probes read the lists after it.
  defp drop_wave25 do
    for thread <- new_threads() do
      if id = Ontic.Runtime.lookup({:thread, thread.id}), do: Ontic.Runtime.end_session(id)
      {:ok, _} = Ontic.Threads.archive(thread)
    end
  end

  defp new_threads do
    import Ecto.Query, only: [from: 2]

    Ontic.Repo.all(
      from t in Ontic.Threads.Thread,
        where: not is_nil(t.opener) and t.started_by == :owner and is_nil(t.archived_at)
    )
  end

  defmodule Pages do
    @moduledoc false
    @behaviour Ontic.Artifacts.Exoterm
    @impl Ontic.Artifacts.Exoterm
    def read(_id) do
      {:ok,
       %{source: Ontic.PhoneProbes.page("Weekly review", "#7c3aed"), type: "html", version: 1}}
    end
  end

  # A thread in Cedar, which sparebox has too. One linked machine has other projects only, one is
  # linked for personal things, and one is away.
  @crane_thread "01a2cd00-0000-7000-8000-000000000059"
  @crane_there "01a2cd00-0000-7000-8000-000000000065"
  # The thread that Check the crane goes on as on sparebox.
  defp seed_wave65 do
    if Ontic.Threads.get(@crane_thread) == nil, do: seed_wave60()
    project = Ontic.Projects.get_by_slug("cedar", as: :owner)

    {:ok, thread} =
      Ontic.Threads.create(
        project,
        %{title: "Check the crane", harness: :claude, profile: "work", model: "opus"},
        by: :owner,
        bind: %{id: @crane_there}
      )

    ToolsHelpers.session!(Agents.get(thread.agent_id), %{
      thread_id: thread.id,
      project_id: project.id,
      status: :ended,
      end_reason: :idle,
      harness_session_id: Ecto.UUID.generate()
    })
  end

  # The two ends of its move, as `Ontic.Jobs.ThreadAway` runs them.
  defp crane_leaves do
    {:ok, thread} =
      Ontic.Threads.get(@crane_thread) |> Ecto.Changeset.change(away: nil) |> Ontic.Repo.update()

    to = %{move: Ecto.UUID.generate(version: 7), instance: "sparebox", project: "Cedar"}
    {:ok, thread} = Ontic.Threads.Away.leave(thread, to)
    {:ok, %{"title" => _}} = Ontic.Threads.Away.pack(thread, to.move)
  end

  defp crane_arrives do
    thread = Ontic.Threads.get(@crane_thread)
    {:ok, _} = Ontic.Threads.Away.gone(thread, thread.away["move"], "crane-moved")
  end

  defp seed_wave60 do
    seed_wave44()
    project = Ontic.Projects.get_by_slug("cedar", as: :owner)

    # Its repository is on this machine and on sparebox.
    path = TestTmp.board!(TestTmp.physical_dir!("cedar"), beadwork: false)
    File.write!(Path.join(path, "plans.bin"), :binary.copy(<<0>>, 42_000_000))
    me = ~w(-c user.name=Someone -c user.email=someone@example.com)

    for args <- [
          ~w(remote add origin https://github.com/made-up/cedar.git),
          ~w(add plans.bin),
          me ++ ~w(commit --quiet --message plans)
        ],
        do: {_said, 0} = System.cmd("git", ["-C", path | args])

    {:ok, project} = Ontic.Projects.update(:owner, project, %{workdir: path})

    Store.update("sparebox", fn peer ->
      update_in(peer.snapshot["leads"], fn leads ->
        for lead <- leads do
          if lead["slug"] == "cedar",
            do: lead |> Map.delete("no_repo") |> Map.put("repo", "made-up/cedar"),
            else: lead
        end
      end)
    end)

    changed("sparebox")

    {:ok, thread} =
      Ontic.Threads.create(
        project,
        %{title: "Check the crane", harness: :claude, profile: "work", model: "opus"},
        by: :owner,
        bind: %{id: @crane_thread}
      )

    ToolsHelpers.session!(Agents.get(thread.agent_id), %{
      thread_id: thread.id,
      project_id: project.id,
      status: :ended,
      end_reason: :idle,
      harness_session_id: Ecto.UUID.generate()
    })

    folder = Ontic.Threads.Place.path(thread)
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "crane-notes.md"), "x")

    quay = %{"slug" => "quay", "name" => "Quay", "domain" => "work", "no_repo" => true}
    snapshot = %{"waiting" => [], "agents" => [], "workers" => [], "leads" => [quay]}
    on = %{status: :online, last_seen_at: DateTime.utc_now(), snapshot: snapshot}
    FleetStub.peer!("lighthouse", Map.put(on, :allowed_domains, [:personal]))

    # It is asked whether it can take Cedar, over a connection of its own.
    FleetStub.peer!("boathouse")
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Fleet.Peer.topic())
    start_supervised!({Ontic.Fleet.Peer, name: "boathouse", callers: [self()]}, id: :boathouse)

    receive do
      {:fleet_changed, "boathouse", :snapshot} -> :ok
    after
      15_000 -> raise "boathouse sent no snapshot"
    end

    on = put_in(on, [:snapshot, "protocol_version"], Ontic.Fleet.Protocol.version())
    Store.update("boathouse", &Map.merge(&1, on))
  end

  # Cedar, which sparebox has too, with artifacts and tickets on both.
  defp seed_wave48 do
    seed_wave44()
    project = Ontic.Projects.get_by_slug("cedar", as: :owner)

    for {name, minutes} <- [{"Berth plan for spring", 12}, {"Tide tables", 200}] do
      at = DateTime.utc_now() |> DateTime.add(-minutes, :minute) |> DateTime.to_iso8601()
      props = %{"url" => "https://example.com/plans/#{minutes}", "last_published_at" => at}

      {:ok, _node} =
        Ontic.Ontology.create_node(:owner, %{
          kind: "artifact",
          name: name,
          props: props,
          domain: :work,
          project_id: project.id
        })
    end
  end

  # The PMs of Cedar and Harbor run on sparebox. Harbor takes over from somebody.
  defp seed_wave50 do
    seed_wave44()
    pin = %{"number" => 1, "machine" => "sparebox", "at" => "2026-12-20T10:00:00Z"}

    Store.update("sparebox", fn peer ->
      update_in(peer.snapshot["leads"], fn leads ->
        cedar = leads |> Enum.find(&(&1["slug"] == "cedar")) |> Map.put("lead_pin", pin)
        lead = %{"slug" => "harbor-pm", "name" => "Harbor lead"}
        harbor = Map.merge(cedar, %{"slug" => "harbor", "name" => "Harbor", "lead" => lead})
        [cedar, harbor | Enum.reject(leads, &(&1["slug"] == "cedar"))]
      end)
    end)

    for slug <- ~w(cedar harbor) do
      project = Ontic.Projects.get_by_slug(slug, as: :owner)
      {:ok, project} = Ontic.Projects.LeadPin.learn(project, pin, "sparebox")

      if slug == "harbor",
        do: {:ok, _} = Ontic.Projects.update(:owner, project, %{handover_from: "harbor-chief"})
    end

    changed("sparebox")
  end

  # A thread that asked for two decisions and a push. The first and the push were answered, the
  # last one waits, and one of an older conversation was answered too.
  defp seed_wave52 do
    # The answers wake its agent. A check before this one may have left a program to start, and a
    # session that begins now has none of the conversation below.
    TestEnv.put(Ontic.Runtime.Launch, shim_dir: TestTmp.dir!("no-programs"))

    {:ok, %{agent: desk}} =
      Agents.create(:owner, %{
        slug: "invoice-desk",
        name: "Invoice desk",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    session = ToolsHelpers.session!(desk, %{status: :ended, end_reason: :idle})
    row = %{agent_id: desk.id, session_id: session.id, project_id: nil, turn: 1}

    ask = fn topic, question, options, more ->
      options =
        for option <- options, do: if(is_map(option), do: option, else: %{"label" => option})

      asked = Map.merge(%{topic: topic, question: question, options: options}, more)
      {:ok, hold} = Ontic.Holds.open_decision_ask(row, asked)
      hold
    end

    settle = fn hold, choice, note ->
      {:ok, _kept} = Ontic.Holds.answer_decision(hold.id, choice, note)
      {:ok, _sent} = Ontic.Holds.send_answer(hold.id, DateTime.add(DateTime.utc_now(), 60))
    end

    older = ask.("Paper size", "A4 or letter?", ["A4", "Letter"], %{})
    settle.(older, "A4", nil)

    {:ok, sample} =
      Ontic.Attachments.put(
        Ontic.Attachments.scope(session),
        IO.iodata_to_binary(photo(320, 200)),
        "Sample invoice.png"
      )

    sample =
      sample
      |> Map.take([:id, :name, :mime, :width, :height])
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.put("kind", "image")

    link = %{"kind" => "link", "name" => "The bank's rule", "url" => "https://example.com/rule"}

    rounding =
      ask.(
        "Rounding",
        "The lines and the total differ by a cent on 12 of 40 invoices. Round **each line** or **only the total**?",
        [
          %{"label" => "Only the total", "summary" => "One cent off a line now and then"},
          %{"label" => "Each line", "summary" => "The total can differ from the bank's"},
          "Ask me each time"
        ],
        %{
          about: [sample, link],
          impact: "The invoices that went out stay as they are.",
          recommendation: "Only the total, since the bank compares that one."
        }
      )

    settle.(rounding, "Only the total", "From January on.\nThe old ones stay.")

    call = %Ontic.Runtime.Gate.Call{
      tool: "Bash",
      command: "git push -d origin invoices-old",
      tool_use_id: "toolu_push"
    }

    {:ok, push} = Ontic.Holds.open_tool(row, call, :remote_delete, "wave52")
    {:ok, _push} = Ontic.Holds.approve(:owner, push.ref)

    waits =
      ask.("Send date", "Send the invoices on Friday or on Monday?", ["Friday", "Monday"], %{})

    at = &DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), &1 - 12, :second))
    out = &Jason.encode!(%{"hold" => &1.ref})
    decide = "mcp__ontic__decisions_ask"
    branch = %{"command" => call.command, "description" => "Delete the old branch"}

    {id, pointer} =
      List.flatten([
        prompt("Round the invoices and send them.", at.(1)),
        said("a-1", "The lines and the total differ by a cent.", at.(2)),
        thinks_and_calls(
          "a-2",
          "I ask.",
          "toolu_round",
          decide,
          %{"topic" => "Rounding"},
          at.(3)
        ),
        result("toolu_round", out.(rounding), at.(3)),
        thinks_and_calls("a-3", "The old branch goes.", "toolu_push", "Bash", branch, at.(5)),
        result("toolu_push", "deleted", at.(5)),
        said("a-4", "Only the total is rounded now, and the old branch is gone.", at.(6)),
        prompt("When do they go out?", at.(8)),
        thinks_and_calls(
          "a-5",
          "I ask.",
          "toolu_date",
          decide,
          %{"topic" => "Send date"},
          at.(9)
        ),
        result("toolu_date", out.(waits), at.(9)),
        said("a-6", "All 40 are ready. I check the addresses while you decide.", at.(10))
      ])
      |> write!()

    session
    |> Ecto.Changeset.change(harness_session_id: id, pointer: pointer)
    |> Ontic.Repo.update!()

    waits_far(session)
  end

  # What waits in the session waits on the linked thread too.
  defp waits_far(session) do
    waiting =
      for %{"session_id" => id} = item <- OnticWeb.Peer.ReadController.build_snapshot()["waiting"],
          id == session.id,
          do: item |> Jason.encode!() |> Jason.decode!() |> Map.put("thread", "invoice-far")

    Store.update("sparebox", fn peer ->
      update_in(peer.snapshot["waiting"], fn before ->
        waiting ++ Enum.reject(List.wrap(before), &(&1["thread"] == "invoice-far"))
      end)
    end)

    changed("sparebox")
  end

  # A question of a few paragraphs, with three answers and with one.
  defp ask_wave70 do
    import Ecto.Query, only: [from: 2]
    %{id: desk} = Agents.get("invoice-desk")

    session =
      Ontic.Repo.one!(from s in Ontic.Sessions.Session, where: s.agent_id == ^desk, limit: 1)

    question = """
    Will you look at the new invoice before it goes out? It takes a minute. The first one goes to forty customers on Friday.

    1. Open the sample. The address stands at the left now, and the total is in a box of its own.
    2. Look at the dates. They read January 8 and no longer 01/08, since two customers took that for August.
    3. Look at the last line. It says how to pay, and it names the bank.

    What changes for the customers: the number of the invoice is longer. Whoever pays by hand has to type four digits more.
    """

    for {topic, options} <- [
          {"The sample for Friday", ["Looks right", "Something is off", "Keep the old one"]},
          {"Read the new invoice", ["I read it"]}
        ] do
      {:ok, _hold} =
        Ontic.Holds.open_decision_ask(
          %{agent_id: desk, session_id: session.id, project_id: nil, turn: 1},
          %{
            topic: topic,
            question: question,
            impact: "If you do nothing, the old one goes out on Friday.",
            options: Enum.map(options, &%{"label" => &1})
          }
        )
    end

    waits_far(session)
  end

  defp cedar_tickets(limit) do
    titles = [
      "Repair the crane rail",
      "Order rope and paint",
      "Move the night rota",
      "Check berth 4"
    ]

    rows =
      for n <- 1..min(limit, 58) do
        %{
          "id" => "quay-#{n}",
          "title" => Enum.at(titles, rem(n - 1, 4)),
          "status" => if(n == 1, do: "in_progress", else: "open"),
          "board" => "quay"
        }
      end

    board = %{"slug" => "quay", "name" => "quay", "domain" => "work", "state" => "ready"}
    %{"boards" => [board], "rows" => rows, "total" => 58, "closed" => 212}
  end

  defp cedar_artifacts do
    for {n, name, minutes} <- [{1, "Crane inspection", 5}, {2, "Rope order", 90}] do
      %{
        "key" => "n-cedar-#{n}",
        "name" => name,
        "at" => DateTime.add(DateTime.utc_now(), -minutes, :minute),
        "provider" => "field_note",
        "content_type" => "markdown",
        "domain" => "work",
        "thread" => %{"path" => "/chat/harbor-desk", "name" => "Harbor desk"}
      }
    end
  end

  # Projects of two linked machines: with names, one opened by hand for the link, one that this
  # machine has too, and one on an older Ontic that sends slugs alone.
  defp seed_wave44 do
    # Several probes start from here, all in one install.
    for name <- ~w(Cedar Harbor),
        slug = String.downcase(name),
        Ontic.Projects.get_by_slug(slug, as: :owner) == nil do
      {:ok, project} = Ontic.Projects.create(:owner, %{name: name, slug: slug, domain: :work})
      {:ok, project} = Ontic.Projects.update(:owner, project, %{rail_pinned: true})
      {:ok, _lead} = Ontic.Projects.Lead.ensure(:owner, project)
    end

    leads =
      for {slug, name, more} <- [
            {"cedar", "Cedar", %{"no_repo" => true}},
            {"larch", "The larch", %{}},
            {"quarry", "Quarry delivery schedule and rota", %{}},
            {"rose-garden", "Rose garden", %{"domain" => "personal", "shared" => true}}
          ] do
        lead = %{"slug" => slug <> "-pm", "name" => name <> " lead"}
        Map.merge(%{"slug" => slug, "name" => name, "domain" => "work", "lead" => lead}, more)
      end

    listed =
      for %{"slug" => slug, "domain" => "work"} <- leads,
          do: %{"slug" => slug, "domain" => "work"}

    Store.update(
      "sparebox",
      &%{&1 | snapshot: Map.merge(&1.snapshot, %{"projects" => listed, "leads" => leads})}
    )

    changed("sparebox")

    FleetStub.peer!("annex", %{
      last_seen_at: DateTime.utc_now(),
      snapshot: %{"waiting" => [], "agents" => [], "workers" => [], "projects" => ["orchard"]}
    })
  end

  # A thread of sparebox in a project there, with a session, and an agent's own chat.
  # The worktrees that sparebox has for Cedar, as `OnticWeb.LinkedWorktrees` sends them.
  defp seed_wave51 do
    seed_wave44()

    Store.update(
      "sparebox",
      &put_in(&1, [:snapshot, "capabilities", "project_worktrees"], true)
    )

    changed("sparebox")
  end

  # The repositories of sparebox that no project there tracks.
  defp seed_wave56 do
    Store.update("sparebox", &put_in(&1, [:snapshot, "capabilities", "repos"], true))
    changed("sparebox")
  end

  @sparebox_repos [
    {"crane-logs", "made-up/crane-logs", "work"},
    {"rope-orders", "made-up/rope-orders", "work"},
    {"seed-swap", nil, "personal"}
  ]

  defp sparebox_repos do
    for {name, key, domain} <- @sparebox_repos do
      board? = name == "crane-logs"

      %{
        "id" => "id-" <> name,
        "name" => name,
        "key" => key,
        "domain" => domain,
        "bw_board" => board?
      }
    end
  end

  defp seed_wave54 do
    seed_wave44()
    Store.update("sparebox", &put_in(&1, [:snapshot, "capabilities", "project_backfill"], true))
    changed("sparebox")
  end

  # Cedar there also sends what its backfill reads, over a link for one domain with `alone?`.
  defp seed_wave55(alone?, handover?) do
    if :persistent_term.get(:cedar_inputs, nil) == nil, do: seed_wave54()

    :persistent_term.put(:cedar_inputs, %{
      alone?: alone?,
      handover?: handover?,
      import: nil,
      missed: 0,
      sources: [{"slack", "#quay-rota"}, {"bw", "quay"}]
    })
  end

  defp cedar_inputs do
    if state = :persistent_term.get(:cedar_inputs, nil) do
      %{
        "alone" => state.alone?,
        "domain" => "work",
        "repo" => true,
        "files" => if(state.import, do: 14, else: 12),
        "import" => state.import,
        "list" => %{
          "id" => "list-1",
          "status" => "approved",
          "sources" =>
            for(
              {kind, name} <- state.sources,
              do: %{"kind" => kind, "name" => name, "read" => true}
            )
        },
        "kinds" => ~w(slack bw jira artifacts),
        "ask" => true,
        "missed" => state.missed
      }
    end
  end

  defp cedar_scan do
    alone? = :persistent_term.get(:cedar_inputs).alone?
    ago = &DateTime.add(DateTime.utc_now(), -&1, :hour)

    session = fn n, harness, worktree, more ->
      Map.merge(
        %{
          "harness" => harness,
          "profile" => "work",
          "profile_domain" => "work",
          "session_id" => "cedar-session-#{n}",
          "worktree" => worktree,
          "first_at" => ago.(20 * n + 3),
          "last_at" => ago.(20 * n),
          "modified_at" => ago.(20 * n),
          "size" => 410_000 * n,
          "recent" => true,
          "checked" => true
        },
        more
      )
    end

    host = &%{"host" => &1, "status" => &2, "sessions" => &3}

    own = [
      session.(1, "claude", "quay", %{}),
      session.(2, "codex", "quay-rope-order", %{}),
      session.(3, "claude", "quay", %{"checked" => false, "imported" => true})
    ]

    others = [
      host.("millbox", "ok", [session.(4, "claude", "quay", %{})]),
      host.("shedbox", "offline", [])
    ]

    %{"hosts" => [host.(nil, "ok", own) | if(alone?, do: [], else: others)]}
  end

  # One step of the owner on them, as that machine does it.
  defp cedar_step(%{"step" => step} = params) do
    state = :persistent_term.get(:cedar_inputs, nil)
    put = &:persistent_term.put(:cedar_inputs, Map.merge(state, &1))

    case step do
      "import" ->
        put.(%{import: %{"total" => length(params["sessions"]), "done" => 1}})
        cedar_backfill()

      "add-source" ->
        name = Path.basename(params["value"])

        if name == "all" do
          %{"refused" => "No folder at all."}
        else
          put.(%{sources: state.sources ++ [{params["kind"], name}]})
          cedar_backfill()
        end

      "missed" ->
        put.(%{missed: 1})
        cedar_backfill(%{"text" => "Added. The PM is looking for the answer."})

      _merge ->
        text = "Merged A. Ruiz into Ana Ruiz. Undo makes them two again and puts 6 facts back."
        cedar_backfill(%{"text" => text, "undo" => "undo-1"})
    end
  end

  # The import there ends between two reads.
  defp cedar_import_ends do
    case :persistent_term.get(:cedar_inputs, nil) do
      %{import: %{"total" => total}} = state ->
        import = %{"imported" => total, "left" => []}
        :persistent_term.put(:cedar_inputs, %{state | import: import})

      _none ->
        :ok
    end
  end

  defp cedar_handover do
    %{
      "from" => "the old desk",
      "count" => 3,
      "saved_at" => DateTime.utc_now(),
      "questions" => %{"1" => "Who orders the rope?", "2" => "When is the rail checked?"},
      "archive" => %{"at" => DateTime.utc_now(), "files" => ["desk.jsonl"]},
      "downloads" => [],
      "list" => nil,
      "digest" => nil,
      "acceptance" => nil
    }
  end

  # The backfill of Cedar there is done, with one part that failed and pairs to merge.
  defp cedar_backfill(said \\ nil) do
    at = &DateTime.add(DateTime.utc_now(), &1, :minute)

    source = fn name, chunks, failed ->
      %{
        "source" => name,
        "chunks" => chunks,
        "done" => chunks - failed,
        "failed" => failed,
        "candidates" => 14 * chunks,
        "facts" => 11 * chunks
      }
    end

    pairs = [
      {"node", "ana", "Ana Ruiz", "A. Ruiz", "Same kind, 93% alike"},
      {"fact", "gate", "The gate opens at 7", "The gate opens at seven", "note, 91% alike"}
    ]

    %{
      "handover" => match?(%{handover?: true}, :persistent_term.get(:cedar_inputs, nil)),
      "from" => "the old desk",
      "inputs" => cedar_inputs(),
      "login" => "Claude work",
      "run" => %{
        "id" => "run-1",
        "status" => "done",
        "updated_at" => at.(-50),
        "started_at" => at.(-90),
        "finished_at" => at.(-50),
        "sources" => [
          source.("archive", 12, 0),
          source.("slack", 2, 0),
          source.("artifacts", 1, 1)
        ],
        "failed" => [
          %{
            "chunk" => "part-1",
            "source" => "artifacts",
            "n" => 0,
            "target" => "quay-papers",
            "reason" => "The folder could not be read",
            "at" => at.(-52)
          }
        ],
        "facts" => 154,
        "secrets" => 1,
        "queued_behind" => [],
        "merge_stopped" => false
      },
      "pending" => %{"files" => 0, "sources" => 0, "read" => 2},
      "digest" => %{
        "item" => "digest-1",
        "facts" => 154,
        "secrets" => 1,
        "coverage" => %{"done" => 12, "total" => 12},
        "states" => %{"unreviewed" => 149, "conflict" => 5},
        "source_count" => 3,
        "sources" => [
          %{"id" => "s1", "label" => "#quay-rota", "count" => 61},
          %{"id" => "s2", "label" => "#harbor-store", "count" => 22}
        ],
        "merges" =>
          for {kind, id, a, b, why} <- pairs, said == nil or id != "ana" do
            %{
              "kind" => kind,
              "a_id" => id,
              "b_id" => id <> "-2",
              "a" => a,
              "b" => b,
              "why" => why
            }
          end,
        "settled_at" => nil
      },
      "said" => said
    }
  end

  defp cedar_worktrees do
    tree = %{
      "sha" => "3f9c2ab",
      "main" => false,
      "locked" => false,
      "live" => false,
      "removable" => true,
      "status" => %{"dirty" => 0, "ahead" => 0, "behind" => 0},
      "threads" => [],
      "workers" => [],
      "prs" => []
    }

    main = %{"id" => "tree-main", "name" => "quay", "folder" => "quay", "branch" => "main"}

    crane = %{
      "id" => "tree-crane",
      "name" => "quay-crane-rota",
      "folder" => "quay-crane-rota",
      "branch" => "feat/crane-rota",
      "live" => true,
      "status" => %{"dirty" => 3, "ahead" => 2, "behind" => 1},
      "threads" => [%{"id" => "crane-thread", "title" => "Crane rota", "harness" => "claude"}]
    }

    rope = %{
      "id" => "tree-rope",
      "name" => "quay-rope-order",
      "folder" => "quay-rope-order",
      "branch" => "fix/rope-order"
    }

    %{
      "repo" => true,
      "worktrees" => [
        Map.merge(tree, Map.merge(main, %{"main" => true, "removable" => false})),
        Map.merge(tree, crane),
        Map.merge(tree, rope)
      ],
      "pending" => []
    }
  end

  defp seed_wave45 do
    ago = &(DateTime.utc_now() |> DateTime.add(-&1, :minute) |> DateTime.to_iso8601())

    row = fn key, slug, name, more ->
      Map.merge(
        %{
          "key" => key,
          "slug" => slug,
          "name" => name,
          "presence" => "idle",
          "harness" => "claude",
          "open" => true,
          "session_id" => "far-" <> slug,
          "last_active_at" => ago.(3),
          "finished_at" => ago.(3),
          "domain" => "work"
        },
        more
      )
    end

    larch = %{"project_slug" => "larch", "project_name" => "The larch"}

    rows = [
      row.("thread:quay-rota", "quay-rota", "Plan the quay rota", larch),
      row.("chat:harbor-desk", "harbor-desk", "Harbor desk", %{})
    ]

    Store.update("sparebox", fn peer ->
      peer
      |> put_in([:snapshot, "capabilities", "row_acts"], true)
      |> update_in([:snapshot, "agents"], &(&1 ++ rows))
    end)

    {:ok, _} = Ontic.ThreadGroups.create("Harbor works", [])
    changed("sparebox")
  end

  # One update of all machines, by the real server over a stand-in updater. sparebox takes it,
  # attic is off, and this machine fails first.
  defp update("on") do
    dir = UpdaterStub.install!(UpdaterStub.approval())
    TestEnv.put(:updater_dir, dir)
    UpdaterStub.says!(dir, "approve", UpdaterStub.quiet())
    UpdaterStub.says!(dir, "restart", %{work: "installing"})
    FleetStub.peer!("attic", %{snapshot: %{"updates" => runs("0.2.50")}})
    there("0.2.50")
    change = &%{group: "New", text: &1, url: "https://github.com/a"}

    changes =
      Enum.map(["Drafts keep their text over a restart", "Times read in AM and PM"], change)

    builds = Jason.encode!([%{version: "0.2.51", at: nil, changes: changes}])
    File.write!(Path.join(dir, "nightlies.json"), builds)
    UpdaterStub.everywhere!()
    shows!(&(&1.show == :offer and &1.total > 1))
  end

  defp update("hide"), do: say(%{Everywhere.state() | show: nil})
  defp update("show"), do: say(Everywhere.state())

  # With more news than a screen holds.
  defp update("next") do
    more = for n <- 2..20, do: "Change #{n} with a name that goes over two lines on the phone"
    news = ["The search finds archived threads" | more]
    say(%{Everywhere.state() | version: "0.2.52", news: news})
  end

  # One of the machines of the offer takes the build by itself, and is behind again.
  defp update("moves") do
    there("0.2.51")
    shows!(&(&1.show == :offer and &1.total == 1))
  end

  defp update("back") do
    there("0.2.50")
    shows!(&(&1.show == :offer and &1.total == 2))
  end

  defp update("there") do
    there("0.2.51")
    shows!(&(&1.done == 1))
  end

  defp update("fails") do
    skipped = %{waiting: %{why: "skipped", version: "0.2.51"}}
    at = DateTime.to_iso8601(DateTime.utc_now(:second))
    now(Map.merge(put_in(UpdaterStub.failure().last.at, at), skipped))
    shows!(&(&1.show == :stopped))
  end

  defp update("goes"), do: shows!(&(&1.show == :going))

  defp update("done") do
    now(put_in(UpdaterStub.installed().runs.version, "0.2.51"))
    Store.update("attic", &%{&1 | status: :online, snapshot: %{"updates" => runs("0.2.51")}})
    changed("attic")
    shows!(&(&1.show == :done))
  end

  defp now(status) do
    UpdaterStub.says!(Ontic.Env.get(:updater_dir), "status", status)
    Ontic.Updates.Machine.ask()
  end

  defp there(version) do
    Store.update("sparebox", &put_in(&1.snapshot["updates"], runs(version)))
    changed("sparebox")
  end

  # Two open decisions of a linked thread, which the owner answers while sparebox is out of reach.
  defp seed_wave70 do
    Agents.get("invoice-desk") || seed_wave52()

    asks = [
      {"h-7001", "Old invoices", "Keep the invoices from before 2020, or delete them?",
       ["Keep them", "Delete them"]},
      {"h-7002", "Reminder day", "On which day do reminders go out?", ["Monday", "Thursday"]}
    ]

    items =
      for {ref, topic, question, options} <- asks do
        payload = %{"topic" => topic, "question" => question, "options" => options}

        detail = %{
          "hold" => %{
            "ref" => ref,
            "kind" => "decision_ask",
            "payload" => payload,
            "inserted_at" => DateTime.to_iso8601(DateTime.utc_now())
          }
        }

        %{
          "id" => "decision-" <> ref,
          "kind" => "decision_ask",
          "group" => "decide",
          "title" => topic,
          "who" => "Invoice desk",
          "thread" => "invoice-far",
          "detail" => detail,
          "digest" => Ontic.Fleet.Remote.digest(detail)
        }
      end

    for {ref, _, _, _} <- asks,
        do: Ontic.Fleet.KeptAnswers.seen("sparebox", "peer-sparebox--decision-" <> ref)

    # What other probes need there keeps waiting.
    ids = Enum.map(items, & &1["id"])

    Store.update("sparebox", fn peer ->
      update_in(peer.snapshot["waiting"], fn waiting ->
        items ++ Enum.reject(waiting || [], &(&1["id"] in ids))
      end)
    end)

    changed("sparebox")
  end

  # What the job writes when somebody settled the first card there before the answer arrived.
  defp too_late_wave70 do
    late = %{
      "state" => "over",
      "why" =>
        "It was settled on sparebox before. They chose Delete them. Your answer was not sent."
    }

    Store.update("sparebox", fn peer ->
      update_in(peer.kept_answers["peer-sparebox--decision-h-7001"], &Map.merge(&1, late))
    end)

    reach("sparebox", :online)
    Ontic.Attention.broadcast()
  end

  defp reach(name, status) do
    Store.update(name, &%{&1 | status: status})
    changed(name)
  end

  defp runs(version) do
    %{runs: %{version: version, commit: "b"}, automatic: "on", everywhere: %{}}
    |> Jason.encode!()
    |> Jason.decode!()
  end

  defp changed(name) do
    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.Fleet.Peer.topic(),
      {:fleet_changed, name, :snapshot}
    )
  end

  defp say(state) do
    message = {:update_everywhere, state}
    Phoenix.PubSub.broadcast(Ontic.PubSub, Everywhere.topic(), message)
  end

  defp shows!(fun) do
    assert Ontic.RuntimeCase.eventually(fn -> fun.(Everywhere.state()) end),
           inspect(Everywhere.state())
  end

  # Artifacts for /artifacts, their pictures drawn by the real browser. The real home
  # holds it, as in test/ontic/parts/snap_host_test.exs.
  defp seed_wave17(tmp) do
    shell = Ontic.Parts.Snap.newest_shell(Ontic.TestTripwire.real_home())
    if shell, do: TestEnv.put(:snap_browser, shell)
    TestEnv.put(Ontic.Artifacts.Thumbs, enabled: true)
    TestEnv.put(Ontic.Artifacts.Exoterm, reader: Pages)

    files = [
      {"retry-report.html", page("Retry report", "#0f766e")},
      {"latency.html", page("Poller latency", "#b45309")},
      {"endless.html", "<h1>Never settles</h1><script>for(;;){}</script>"},
      {"photo.png", photo(2400, 1500)},
      {"small.png", photo(320, 200)}
    ]

    for {name, content} <- files do
      path = Path.join(tmp, name)
      File.write!(path, content)
      artifact!(name, %{"path" => path, "summary" => "What changed in the poller this week."})
    end

    artifact!("Weekly review", %{
      "provider" => "exoterm",
      "content_type" => "html",
      "external_id" => "weekly"
    })

    artifact!("Team notes", %{
      "path" => Path.join(tmp, "notes.md"),
      "summary" => "Three open questions."
    })

    for n <- 1..60 do
      artifact!("Dock log #{n}", %{
        "summary" => "Boats at the dock.",
        "last_published_at" => DateTime.to_iso8601(dock_at(n))
      })
    end
  end

  # The logs of the two machines take turns, one a minute.
  defp dock_at(n), do: DateTime.add(~U[2026-12-08 07:00:00Z], -n, :minute)

  defp dock_once(_q, nil, _gone), do: dock(nil)

  defp dock_once(q, cursor, gone) do
    seen? = Agent.get_and_update(gone, &{q in &1, MapSet.put(&1, q)})
    if seen?, do: %{"rows" => [], "next" => nil}, else: dock(cursor)
  end

  # As many of the linked machine, a page of 48 at a time.
  defp dock(cursor) do
    from = if cursor, do: String.to_integer(cursor), else: 1

    rows =
      for n <- from..min(from + 47, 60)//1 do
        %{
          "key" => "n-dock-#{n}",
          "name" => "Dock log of sparebox #{n}",
          "at" => n |> dock_at() |> DateTime.add(-30) |> DateTime.to_iso8601(),
          "provider" => "field_note",
          "content_type" => "html",
          "summary" => "Boats at the other dock.",
          "domain" => "work",
          "thread" => %{"path" => "/chat/triage-pm", "name" => "Harbor desk"}
        }
      end

    %{"rows" => rows, "next" => if(from + 48 <= 60, do: to_string(from + 48))}
  end

  # What one worker left before scratch pages were told apart: its report and the copies it
  # looked at. Beside them a page it showed three times, corrected twice.
  defp seed_wave23(tmp) do
    agent = Agents.get("triage-pm")

    session =
      Ontic.Repo.insert!(%Ontic.Sessions.Session{
        agent_id: agent.id,
        agent_version_id: Agents.current_version(agent).id,
        kind: :worker,
        ticket_ref: "release-speed",
        harness: :claude,
        model: "opus",
        profile: "personal",
        domain: :personal,
        status: :ended,
        started_at: DateTime.utc_now()
      })

    made = fn name, title, minutes, props ->
      path = Path.join(tmp, name)
      File.write!(path, page(title, "#1d4ed8"))
      at = DateTime.utc_now() |> DateTime.add(-minutes, :minute) |> DateTime.to_iso8601()
      own = %{"path" => path, "session_id" => session.id, "last_published_at" => at}
      Map.merge(own, props)
    end

    for {{title, name}, i} <-
          Enum.with_index([
            {"Poller review", "a.html"},
            {"Poller review (corrected)", "b.html"},
            {"Poller review (totals corrected)", "c.html"}
          ]) do
      host = %{"provider" => "claude_artifact", "content_type" => "html", "title" => title}
      artifact!(title, made.(name, "Poller review", 40 - 20 * i, host))
    end

    for name <- ~w(light dark m p0 p1 p2 p3 pd0),
        do: artifact!(name <> ".html", made.(name <> ".html", "Release speed", 2, %{}))

    # A temporary folder holds this one too, so it counts as linked.
    artifact!("speed.html", made.("speed.html", "Release speed", 1, %{"linked" => true}))
  end

  # What the agent of the invoices made, with pictures drawn by the real browser.
  defp seed_wave64(tmp) do
    import Ecto.Query, only: [from: 2]
    shell = Ontic.Parts.Snap.newest_shell(Ontic.TestTripwire.real_home())
    if shell, do: TestEnv.put(:snap_browser, shell)
    TestEnv.put(Ontic.Artifacts.Thumbs, enabled: true)
    %{id: desk} = Agents.get("invoice-desk")

    [session | _older] =
      Ontic.Repo.all(from s in Ontic.Sessions.Session, where: s.agent_id == ^desk)

    notes = "# Rounding\n\nThe bank compares the total. A line may be a cent off."

    files = [
      {"invoice-totals.html", page("Invoice totals", "#0f766e")},
      {"late-payers.html", page("Late payers", "#b45309")},
      {"sample-invoice.png", photo(1600, 1000)},
      {"rounding-rule.md", notes},
      {"january-plan.html", page("January plan", "#1d4ed8")}
    ]

    more = for n <- 1..12, do: {"receipt-#{n}.md", "# Receipt #{n}\n\nPaid by transfer."}

    for {{name, content}, minutes} <- Enum.with_index(files ++ more, 2) do
      path = Path.join(tmp, name)
      File.write!(path, content)
      at = DateTime.utc_now() |> DateTime.add(-minutes, :minute) |> DateTime.to_iso8601()
      # A temporary folder holds it, so it counts as linked.
      props = %{"path" => path, "session_id" => session.id, "turn_seq" => 1, "linked" => true}
      {:ok, node} = artifact!(name, Map.put(props, "last_published_at", at), session.domain)

      Ontic.Repo.insert!(%Ontic.Artifacts.Membership{
        artifact_id: node.id,
        session_id: session.id,
        turn: 1
      })
    end
  end

  defp artifact!(name, props, domain \\ :personal) do
    {:ok, _node} =
      Ontic.Ontology.create_node({:system, :fixture}, %{
        kind: "artifact",
        name: name,
        props: props,
        domain: domain
      })
  end

  # A page with a look of its own for day and night.
  def page(title, accent) do
    bars =
      for {height, n} <- Enum.with_index([38, 62, 45, 80, 57, 92, 70, 48, 66, 85]),
          do: ~s(<i style="height:#{height}%" title="#{n}"></i>)

    """
    <style>
      :root{color-scheme:light dark}
      body{margin:0;font:16px/1.5 system-ui;background:light-dark(#fff,#15171c);color:light-dark(#1c1f26,#e8eaf0)}
      header{background:#{accent};color:#fff;padding:36px 64px}h1{margin:0;font-size:44px}
      main{padding:36px 64px;display:grid;gap:28px}
      .n{display:grid;grid-template-columns:repeat(3,1fr);gap:24px}
      .n div{border:1px solid light-dark(#d9dce3,#343944);border-radius:12px;padding:20px 24px}
      .n b{display:block;font-size:36px}
      .c{display:flex;align-items:end;gap:14px;height:260px}
      .c i{flex:1;background:#{accent};border-radius:6px 6px 0 0}
    </style>
    <header><h1>#{title}</h1>Seven days, all pollers</header>
    <main>
      <div class="n"><div><b>1,204</b>Runs</div><div><b>38</b>Retries</div><div><b>99.2%</b>Landed</div></div>
      <div class="c">#{bars}</div>
      #{String.duplicate("<p>Every retry waits twice as long as the one before it.</p>", 40)}
    </main>
    """
  end

  # A gradient with grain, so it weighs what a photo does.
  defp photo(width, height) do
    rows =
      for y <- 0..(height - 1) do
        grain = :crypto.strong_rand_bytes(width)
        [0, for(<<g <- grain>>, do: <<div(y * 200, height) + rem(g, 24), 90 + rem(g, 24), 170>>)]
      end

    chunk = fn type, data ->
      [<<IO.iodata_length(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]
    end

    [
      <<137, "PNG\r\n", 26, 10>>,
      chunk.("IHDR", <<width::32, height::32, 8, 2, 0, 0, 0>>),
      chunk.("IDAT", :zlib.compress(rows)),
      chunk.("IEND", "")
    ]
  end

  # A linked thread that gains messages each time it opens, 50 to a page.
  # The first of a turn's messages carries the name of who speaks.
  defp replies do
    [first | rest] = linked_log(1, 3)
    [Map.put(first, "head", true) | rest]
  end

  # One turn of a thread of this machine, as another machine sends it.
  defp far_activity(conn, slug) do
    run = Plug.Conn.fetch_query_params(conn).query_params["run"]
    thread = ThreadLive.Thread.load(slug)
    {turn, next} = ThreadLive.RemoteActivity.look(thread, run, nil, nil, :all)
    started = %{"workers" => [], "flows" => []}
    Req.Test.json(conn, %{"turn" => turn, "next" => next, "helpers" => [], "started" => started})
  end

  # The tide desk, from a machine that answers its turns.
  defp far_tides(conn, ["activity"]), do: far_activity(conn, "tide-desk")
  defp far_tides(conn, rest), do: far_station(conn, rest, "tide-desk")

  # The invoice desk of this machine, as another machine sends it.
  defp far_desk(conn, ["activity"]), do: far_activity(conn, "invoice-desk")

  defp far_desk(conn, ["holds"]) do
    thread = ThreadLive.Thread.load("invoice-desk")
    cards = &ThreadLive.RemoteHolds.cards(&1, thread, nil)
    Req.Test.json(conn, ThreadLive.Answered.to_json(thread, nil, cards))
  end

  defp far_desk(conn, ["holds", ref]) do
    case ThreadLive.RemoteHolds.card(ThreadLive.Thread.load("invoice-desk"), ref, nil) do
      nil -> Plug.Conn.send_resp(conn, 410, "")
      card -> Req.Test.json(conn, %{"entry" => card})
    end
  end

  defp far_desk(conn, ["artifacts"]) do
    json =
      ThreadLive.RemoteArtifacts.list_json(ThreadLive.Thread.load("invoice-desk"), [
        :work,
        :personal
      ])

    older? = Plug.Conn.fetch_query_params(conn).query_params["older"] != nil
    Req.Test.json(conn, if(older?, do: %{"rows" => []}, else: json))
  end

  defp far_desk(conn, ["artifacts", key]) do
    thread = ThreadLive.Thread.load("invoice-desk")
    {:ok, json} = ThreadLive.RemoteArtifacts.preview_json(thread, key, [:work, :personal])
    Req.Test.json(conn, json)
  end

  defp far_desk(conn, rest), do: far_station(conn, rest, "invoice-desk")

  # A ferry thread as a linked machine sends it. An older Ontic counts the owner's turns alone
  # and knows of no others.
  defp far_ferry(conn, name, rest) do
    slug = String.replace_suffix(name, "-old", "")
    old? = slug != name
    thread = ThreadLive.Thread.load(slug)
    params = Plug.Conn.fetch_query_params(conn).query_params
    agents? = not old? and params["agents"] == "1"
    number = &(params[&1] && String.to_integer(params[&1]))

    case rest do
      ["stream"] ->
        far_station(conn, rest, slug, old?)

      ["marks"] ->
        session = ThreadLive.Remote.session(thread, nil)
        page = ThreadLive.Marks.page(thread, session, number.("from"), 30, :all, agents?)
        Req.Test.json(conn, if(old?, do: Map.delete(page, :agents), else: page))

      [] ->
        opts = [before: params["before"], after: params["after"], turn: number.("turn")]
        {page, _state, _id} = ThreadLive.Remote.page(thread, [agents: agents?] ++ opts)
        Req.Test.json(conn, if(old?, do: Map.delete(page, "earlier_agent_turns"), else: page))

      _other ->
        Plug.Conn.send_resp(conn, 404, "")
    end
  end

  defp far_station(conn, rest, slug \\ "weather-station", old? \\ false)

  defp far_station(conn, ["stream"], slug, old?) do
    {owner, ref} = conn.private.req_private.ontic_thread
    thread = OnticWeb.ThreadLive.Thread.load(slug)
    {page, _state, _id} = OnticWeb.ThreadLive.Remote.page(thread)
    page = if old?, do: Map.delete(page, "earlier_agent_turns"), else: page
    takes = if slug == "tide-desk", do: ["activity"], else: []

    page =
      page
      |> Jason.encode!()
      |> Jason.decode!()
      |> update_in(["thread", "takes"], &(List.wrap(&1) ++ takes))

    data = "event: page\ndata: #{Jason.encode!(page)}\n\n"
    send(owner, {:remote_thread, ref, {:data, data}})

    if :persistent_term.get(:watch_failed, false) do
      counts = Jason.encode!(%{"active" => 1, "waiting" => 2, "failed" => 1})
      send(owner, {:remote_thread, ref, {:data, "event: counts\ndata: #{counts}\n\n"}})
    end

    monitor = Process.monitor(owner)

    receive do
      {:DOWN, ^monitor, _, _, _} -> Plug.Conn.send_resp(conn, 200, "")
    end
  end

  defp far_station(conn, ["shown", id | content], _slug, _old?) do
    conn = Plug.Conn.fetch_query_params(conn)

    %{conn | params: Map.merge(conn.query_params, %{"slug" => "weather-station", "id" => id})}
    |> Plug.Conn.assign(:peer_domains, [:work, :personal])
    |> OnticWeb.Peer.ThreadFilesController.call(
      if(content == [], do: :shown, else: :shown_content)
    )
  end

  defp far_station(conn, _rest, _slug, _old?), do: Plug.Conn.send_resp(conn, 404, "")

  # sparebox lists its sessions, as `OnticWeb.LinkedSessions` answers.
  defp seed_wave47 do
    seed_wave45()
    Store.update("sparebox", &put_in(&1.snapshot["capabilities"]["sessions"], true))
    changed("sparebox")
  end

  # sparebox reads its disk for sessions of a CLI, as `OnticWeb.Peer.CliSessionController` answers.
  defp seed_wave53 do
    seed_wave45()
    Store.update("sparebox", &put_in(&1.snapshot["capabilities"]["cli_sessions"], true))
    changed("sparebox")
  end

  defp cli_sessions do
    found = [
      {"claude", "Plan the night shift for the two cranes", "quay-rota", 14, 6, true},
      {"codex", "Why does the tide table skip the first hour?", "tide-table", 9, 52, false},
      {"claude", "Order rope and paint for the north quay", "harbor-store", 31, 190, false},
      {"grok", "Read rota.yml and list the free days", "quay-rota", 4, 1500, false}
    ]

    sessions =
      for {{harness, said, folder, turns, ago, live?}, n} <- Enum.with_index(found) do
        %{
          "ref" => "ref-#{n}",
          "harness" => harness,
          "profile" => "work",
          "session_id" => "0193a0a0-0000-7000-8000-00000000000#{n}",
          "folder" => folder,
          "first_prompt" => said,
          "turn_count" => turns,
          "modified_at" => DateTime.add(DateTime.utc_now(), -ago, :minute),
          "live" => live?
        }
      end

    %{"sessions" => sessions, "projects" => [%{"slug" => "cedar", "name" => "Cedar"}]}
  end

  # 40 sessions there, two pages of them. The newest is the one `linked_session/1` opens.
  defp linked_sessions(%{query_params: asked}) do
    names = ["Harbor desk", "Plan the quay rota", "Check the crane log", "Order rope and paint"]
    first = String.to_integer(asked["cursor"] || "1")

    rows =
      for n <- first..min(first + 29, 40) do
        at = DateTime.add(DateTime.utc_now(), -(3 + n * 47), :minute)
        why = Enum.at(~w(idle crashed handoff idle), rem(n, 4))
        running? = n == 1

        %{
          "id" => if(running?, do: "rota", else: "rota-#{n}"),
          "session" => %{
            "kind" => "chat",
            "harness" => Enum.at(~w(claude codex), rem(n, 2)),
            "model" => Enum.at(~w(claude-opus-5-5 gpt-6), rem(n, 2)),
            "effort" => "high",
            "status" => if(running?, do: "running", else: "ended"),
            "end_reason" => if(running?, do: nil, else: why),
            "domain" => "work",
            "started_at" => at,
            "inserted_at" => at,
            "ended_at" => if(running?, do: nil, else: DateTime.add(at, 21, :minute))
          },
          "usage" => %{"input" => 9_000 * n, "output" => 700 * n},
          "agent" => %{
            "slug" => "far-#{rem(n, 4)}",
            "name" => Enum.at(names, rem(n - 1, 4)),
            "kind" => "chat"
          },
          "version" => 2,
          "after" => if(why == "handoff" and not running?, do: "Handed off")
        }
      end

    rows = for row <- rows, asked["why"] in [nil, row["session"]["end_reason"]], do: row
    %{"sessions" => rows, "cursor" => if(first == 1, do: "31")}
  end

  # A long session of sparebox that runs, asked for as `OnticWeb.Peer.SessionController` answers.
  defp linked_session(%{query_params: asked}) do
    number = &(asked[&1] && String.to_integer(asked[&1]))

    first =
      cond do
        before = number.("before") -> max(before - 25, 1)
        turn = number.("turn") -> max(min(turn - 12, 36), 1)
        last = number.("after") -> last + 1
        asked["at"] == "latest" -> 36
        # An older page asks for no place and gets the first turns.
        true -> 1
      end

    last = if before = number.("before"), do: before - 1, else: min(first + 24, 60)

    %{
      "id" => "rota",
      "kind" => "chat",
      "harness" => "claude",
      "model" => "claude-opus-5-5",
      "effort" => "high",
      "status" => "running",
      "started_at" => "2026-12-09T07:00:00Z",
      "usage" => %{"input" => 412_000, "output" => 31_000, "cost_usd" => 2.4},
      "name" => "Harbor desk",
      "agent" => "Harbor desk",
      "version" => 4,
      "profile" => "default",
      "domain" => "work",
      "started_by" => "You",
      "thread" => "quay-rota",
      "earlier" => "rota-before",
      "later" => nil,
      "asker" => nil,
      "said" => "ok",
      "before" => if(first > 1, do: first),
      "next" => if(last < 60, do: last),
      "turns" => for(n <- first..last//1, do: linked_turn(n)),
      "way" => %{
        "send" => "live",
        "line" => nil,
        "go" => %{"kind" => "thread", "thread" => "quay-rota"}
      }
    }
  end

  # How three sessions of sparebox go on. The thread of the first takes what is sent.
  defp linked_way("ended") do
    go = %{"kind" => "thread", "thread" => "triage-pm"}
    way = %{"send" => "resume", "line" => nil, "go" => go}
    %{"status" => "ended", "end_reason" => "idle", "thread" => "triage-pm", "way" => way}
  end

  defp linked_way("busy"), do: Map.put(linked_way("ended"), "name", "Night desk")

  defp linked_way("worker") do
    go = %{"kind" => "thread", "thread" => "quay-rota"}
    line = "This worker takes messages in its thread."
    %{"kind" => "worker", "way" => %{"send" => nil, "line" => line, "go" => go}}
  end

  defp linked_turn(n) do
    at = DateTime.add(~U[2026-12-09 07:00:00Z], n * 2, :minute) |> DateTime.to_iso8601()
    shown = &Map.merge(%{"type" => "shown", "at" => at, "session_id" => "rota"}, &1)

    more =
      case n do
        58 ->
          chart = %{"kind" => "part", "part" => "chart", "mark" => "bar", "rows" => 4}
          [shown.(Map.merge(chart, %{"id" => "part-hours", "title" => "Crane hours"}))]

        59 ->
          files = [%{"name" => "rota.yml", "lines" => 6}]
          [shown.(%{"id" => "files-plan", "kind" => "files", "files" => files})]

        60 ->
          [
            shown.(%{
              "id" => "part-gone",
              "kind" => "part",
              "part" => "widget",
              "title" => "Tides"
            })
          ]

        _plain ->
          []
      end

    reply = %{
      "id" => "reply-#{n}",
      "type" => "agent",
      "at" => at,
      "text" => "Shift #{n} is on the rota.",
      "done" => true
    }

    %{
      "seq" => n,
      "by" => "owner",
      "started_at" => at,
      "prompt" => %{"id" => "you-#{n}", "type" => "you", "at" => at, "text" => "Plan shift #{n}."},
      "replied" => true,
      "reply_at" => at,
      "entries" => [reply | more]
    }
  end

  defp linked_log(first, last) do
    for n <- max(first, 1)..last//1 do
      at = DateTime.add(~U[2026-12-09 07:00:00Z], n, :minute) |> DateTime.to_iso8601()
      note = String.duplicate("Row #{n} matches the schedule. ", 8)

      if n == 5,
        do: %{"id" => "you-5", "type" => "you", "at" => at, "text" => "Check the dates."},
        else: %{"id" => "msg-#{n}", "type" => "agent", "at" => at, "text" => note, "done" => true}
    end
  end

  defp waiting_item!(seeds, summary, refs, at) do
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Add a waiting item", fn _ ->
        {:ok,
         Ontic.Repo.insert!(%Ontic.Pending.Item{
           kind: :report,
           summary: summary,
           refs: refs,
           agent_id: seeds.pm.id,
           inserted_at: at
         })}
      end)
  end

  # Artifacts of the linked machine, more than a screen of them, the first with a picture.
  defp harbor(width) do
    for n <- 1..30 do
      %{
        "key" => if(n == 1, do: "n-harbor-#{width}", else: "n-harbor-#{width}-#{n}"),
        "name" => "Harbor log #{n}",
        "at" => ~U[2026-12-09 07:00:00Z] |> DateTime.add(-n, :minute) |> DateTime.to_iso8601(),
        "provider" => "field_note",
        "content_type" => "html",
        "summary" => "Boats in and out.",
        "domain" => "work",
        "pictured" => n == 1
      }
    end
  end

  # One flow that runs, one that ended well and one that failed.
  defp seed_wave22 do
    project = Ontic.Projects.get_by_slug("triage", as: :owner)

    flow = fn title, goal, status, minutes, error, steps ->
      now = DateTime.utc_now()
      start = DateTime.add(now, -minutes, :minute)

      run =
        Ontic.Repo.insert!(%Ontic.Flows.Run{
          title: title,
          project_id: project.id,
          domain: :work,
          mode: :fan_out_join,
          status: status,
          error: error,
          definition: %{"goal" => goal},
          inserted_at: start,
          started_at: start,
          finished_at: if(status != :running, do: DateTime.add(start, 260))
        })

      for {step, n} <- Enum.with_index(steps) do
        ended = step.status in [:completed, :failed]

        Ontic.Repo.insert!(
          struct!(
            %Ontic.Flows.Step{
              flow_run_id: run.id,
              attempt: 1,
              harness: "claude",
              session_id: Ecto.UUID.generate(),
              inserted_at: DateTime.add(start, n),
              started_at: if(step.status != :pending, do: start),
              finished_at: if(ended, do: DateTime.add(start, 95 + n * 40))
            },
            step
          )
        )
      end
    end

    details = "\n\n## Details\n\n" <> String.duplicate("- One more line of evidence.\n", 30)

    flow.("Check the search release", nil, :failed, 300, "raw", [
      %{
        name: "Measure slow searches",
        stage_index: 0,
        prompt: "You are a careful tester. Measure the ten slowest searches. Then list them.",
        status: :completed,
        output: "Nine of ten searches answer in under 200 ms." <> details
      },
      %{
        name: "Rebuild the index",
        stage_index: 0,
        attempt: 2,
        prompt: "Rebuild the index on a copy and compare the counts.",
        status: :failed,
        error: "The copy ran out of disk space at 82 percent, so the counts were never compared."
      },
      %{
        name: "Decide on the release",
        stage_index: 1,
        prompt: "Say if the search release can go out.",
        status: :cancelled,
        session_id: nil
      }
    ])

    flow.(
      "Review the login change",
      "Find out if the new login can go out today.",
      :completed,
      90,
      nil,
      [
        %{
          name: "Audit login tests",
          stage_index: 0,
          prompt: "Read every login test and find the ones that never run.",
          status: :completed,
          output:
            "**Summary:** Two of 14 login tests never run, both in `session_test.exs`. The other twelve pass." <>
              details
        },
        %{
          name: "Try to break the login",
          stage_index: 0,
          role: "skeptic",
          harness: "codex",
          prompt: "Try to sign in with old, cut and reused links.",
          status: :completed,
          output: "A reused link signs in a second time for up to one minute." <> details
        },
        %{
          name: "Decide on the release",
          stage_index: 1,
          prompt: "Weigh both answers and say if the change can go out.",
          status: :completed,
          output:
            "## Verdict\n\nHold the release until a used link stops working. The two silent tests can follow later." <>
              details
        }
      ]
    )

    flow.(
      "Plan the import cleanup",
      "Find what the nightly import can drop, and what still reads it.",
      :running,
      4,
      nil,
      [
        %{
          name: "List unused columns",
          stage_index: 0,
          prompt: "List the import columns that no query reads.",
          status: :completed,
          output: "Seven of 41 import columns have no reader." <> details
        },
        %{
          name: "Trace the nightly report",
          stage_index: 0,
          role: "reader",
          harness: "codex",
          prompt: "Find every place where the nightly report reads the import.",
          status: :running
        },
        %{
          name: "Write the cleanup plan",
          stage_index: 1,
          prompt: "Turn both answers into a plan of at most five steps.",
          status: :pending,
          attempt: 0,
          session_id: nil
        }
      ]
    )
  end

  # The step's next tool, from the process that stands for its watcher.
  defp tick_wave22 do
    [run] = Ontic.Flows.list_runs(status: :running)
    id = Enum.find(run.steps, &(&1.status == :running)).session_id
    tools = ~w(Bash Read mcp__ontic__helpers_ask)
    _ = Registry.register(Ontic.Flows.Live, id, %{tool: nil, tools: 10})

    Registry.update_value(Ontic.Flows.Live, id, fn %{tools: n} ->
      %{tool: Enum.at(tools, rem(n, 3)), tools: n + 1}
    end)

    Phoenix.PubSub.broadcast(Ontic.PubSub, Ontic.Flows.live_topic(), {:flow_activity, run.id})
  end

  # The last 10 minutes of a made-up machine, at rest unless a check asks for another one. Real
  # readings would show the machine the check runs on. The clock runs from 10 minutes ago
  # through every column and goes on from now.
  defp seed_meters(kind \\ :calm) do
    stop_supervised(HostTelemetry)
    ran = start_supervised!({Agent, fn -> {0, 0} end}, id: make_ref())
    shift = :atomics.new(1, signed: true)
    slot = to_timeout(second: 15)
    began = System.os_time(:millisecond) - 39 * slot
    clock = fn -> System.os_time(:millisecond) + :atomics.get(shift, 1) end
    now = fn -> machine_at(kind, div(clock.() - began, slot)) end
    :atomics.put(shift, 1, -39 * slot)

    read = %{
      now: clock,
      clock: clock,
      load: fn -> Ontic.Ops.HostLoad.snapshot({now.().load * 16, 6.0, 5.0}, 16) end,
      kinds: fn -> %{cores: 16, fast_cores: 6, slow_cores: 10} end,
      cpu: fn ->
        Agent.get_and_update(ran, fn {busy, all} ->
          next = {busy + round(now.().cpu * 10_000), all + 10_000}
          {next, next}
        end)
      end,
      memory: fn -> now.().memory end,
      disk: fn -> %{disk_total: 256_000_000_000, disk_free: now.().free} end,
      trees: fn -> now.().agents && %{} end,
      name: fn _used, _doing? -> now.().agents end
    }

    TestEnv.put(HostTelemetry, name: :fixture_meters)
    options = [name: :fixture_meters, read: read, topic: HostTelemetry.topic()]
    start_supervised!({HostTelemetry, options})

    for i <- 0..39, kind != :first or i > 19 do
      :atomics.put(shift, 1, (i - 39) * slot)
      HostTelemetry.tick(:fixture_meters)
    end
  end

  # The sidebar reads the load by itself, and a new state stands after two readings.
  defp seed_load(times) do
    read = fn -> {times * 16, times * 14, times * 9} end
    :sys.replace_state(Ontic.Ops.HostLoad, &%{&1 | reader: read, cores: 16})
    for _twice <- 1..2, do: Ontic.Ops.HostLoad.tick()
    seed_meters({:load, times})
  end

  # The machine in its column `i` of 40.
  defp machine_at(kind, i) do
    gib = 2 ** 30
    grown = fn from, to, at, over -> from + (to - from) * min(max((i - at) / over, 0), 1) end
    # The same wobble in each run.
    wobble = :math.sin(i * 2.4) * 0.02

    memory = fn used, app ->
      %{memory_total: 64 * gib, memory_free: round((64 - used) * gib)}
      |> Map.merge(%{memory_app: round(app * gib), memory_cached: round(30.4 * gib)})
      |> Map.merge(%{swap_total: 8 * gib, swap_used: gib})
    end

    calm = %{
      cpu: 0.3 + wobble,
      load: 0.28,
      memory: memory.(14.1, 9.8),
      free: 108_000_000_000,
      agents: at_work([{0, 0.16 + wobble, 1.4}, {1, 0.05, 0.6}, {2, 0.02, 0.4}])
    }

    busy_agents =
      [
        i > 14 && {0, grown.(0.17, 0.26, 15, 2) + wobble, grown.(0.4, 1.4, 15, 14)},
        {1, grown.(0.04, 0.19, 14, 3), grown.(1.2, 3.1, 13, 18)},
        {2, 0.14 - wobble, 0.5},
        {3, 0.06, 2.1},
        {4, 0.03, 0.3},
        {5, 0.01, 1.2},
        {6, 0.01, 0.4}
      ]
      |> Enum.filter(& &1)

    busy = %{
      calm
      | cpu: 0.09 + wobble + (busy_agents |> Enum.map(&elem(&1, 1)) |> Enum.sum()),
        load: grown.(1.41, 2.62, 15, 22),
        memory: memory.(grown.(19.6, 23.4, 13, 20), grown.(13.6, 17.3, 13, 20)),
        agents: at_work(busy_agents)
    }

    case kind do
      :calm ->
        calm

      :busy ->
        busy

      :first ->
        %{busy | agents: if(i > 34, do: busy.agents)}

      {:since, first} ->
        if i < first, do: calm, else: %{calm | cpu: 0.8, load: 2.4}

      {:load, load} ->
        %{calm | cpu: 0.75 + wobble, load: load}

      :missing ->
        %{calm | memory: %{}}

      :trouble ->
        held = grown.(3.2, 38.2, 8, 30)
        short = %{memory_stall: if(i > 27, do: 24.0, else: if(i > 21, do: 3.0, else: 0.0))}
        swap = %{swap_used: round(grown.(0.4, 6.4, 18, 21) * gib)}

        %{
          calm
          | cpu: 0.52 + wobble,
            load: 0.94,
            free: 9_000_000_000,
            memory:
              grown.(23.4, 61.8, 8, 30)
              |> memory.(grown.(15, 52, 8, 30))
              |> Map.merge(short)
              |> Map.merge(swap),
            agents:
              at_work([{1, 0.31 + wobble, held}, {0, 0.05, 3.4}, {3, 0.05, 1.9}, {4, 0.02, 1.1}])
        }
    end
  end

  defp at_work(took) do
    all = working()

    for {n, cpu, gigabytes} <- took do
      agent = Map.new(Enum.at(all, n), fn {key, value} -> {String.to_atom(key), value} end)

      Map.merge(agent, %{
        session_id: agent.slug,
        harness: String.to_atom(agent.harness),
        domain: :work,
        cpu: cpu,
        rss: round(gigabytes * 2 ** 30)
      })
    end
  end

  defp working do
    gib = 2 ** 30

    for {slug, name, harness, model, doing, command?, cpu, rss} <- [
          {"w1", "Import the harbour log", "claude", "claude-opus-5-6", "mix test", true, 0.42,
           1.4 * gib},
          {"w2", "Paint the pier, plan every coat and count the tins that are left", "codex",
           "gpt-6.3-astra", "rg harbour/", true, 0.1, 0.6 * gib},
          {"w3", "Tide table", "claude", "claude-opus-5-6", "Thinking", false, 0.02, 0.4 * gib},
          {"w4", "Lamp check", "antigravity", "gemini-4-neon", "Reading lamps.ex", false, 0.01,
           0.3 * gib},
          {"w5", "Rope stock", "grok", nil, nil, false, 0.0, 0.2 * gib},
          {"w6", "Buoy numbers", "claude", "claude-opus-5-6", "Thinking", false, 0.0, 0.2 * gib},
          {"w7", "Gull watch", "codex", "gpt-6.3-astra", nil, false, 0.0, 0.1 * gib}
        ] do
      %{"slug" => slug, "name" => name, "harness" => harness, "model" => model, "doing" => doing}
      |> Map.merge(%{
        "command?" => command?,
        "cpu" => cpu,
        "rss" => round(rss),
        "domain" => "work"
      })
    end
  end

  # More wants to run than it has cores, and memory is short.
  defp busy_machine do
    gib = 2 ** 30

    Map.merge(HostTelemetry.unknown(), %{
      cpu: 0.92,
      cores: 10,
      memory_total: 32 * gib,
      memory_free: round(2.2 * gib),
      memory_stall: 24.0,
      swap_total: 4 * gib,
      swap_used: round(3.2 * gib),
      disk_total: 500_000_000_000,
      disk_free: 40_000_000_000
    })
  end

  # An older Ontic, which names five agents, until a check asks for one that sends its history.
  defp sparebox_load(conn) do
    case :persistent_term.get(:sparebox_load, nil) do
      nil ->
        %{
          "telemetry" => HostTelemetry.to_json(busy_machine()),
          "working" => Enum.take(working(), 5),
          "working_count" => 7
        }

      domains ->
        now = HostTelemetry.History.slot(System.os_time(:second))
        since = String.to_integer(conn.query_params["since"])

        history =
          for i <- 0..39, reduce: HostTelemetry.History.new() do
            history ->
              at = machine_at(:trouble, i)
              load = Ontic.Ops.HostLoad.snapshot({at.load * 16, 6.0, 5.0}, 16)

              HostTelemetry.History.add(
                history,
                now - 39 + i,
                sparebox_at(at),
                sparebox_agents(at),
                15_000,
                load
              )
          end

        at = machine_at(:trouble, 39)
        shown = OnticWeb.LinkedTelemetry.shared(sparebox_agents(at), domains)

        %{
          "telemetry" => HostTelemetry.to_json(sparebox_at(at)),
          "working" =>
            Enum.map(shown, &Map.new(&1, fn {key, value} -> {to_string(key), value} end)),
          "working_count" => length(shown),
          "history" => OnticWeb.LinkedTelemetry.history_json(history, domains, since)
        }
    end
  end

  defp sparebox_at(at) do
    HostTelemetry.unknown()
    |> Map.merge(at.memory)
    |> Map.merge(%{cpu: at.cpu, cores: 16, disk_total: 256_000_000_000, disk_free: at.free})
  end

  # The one that holds the most memory is personal.
  defp sparebox_link(domains) do
    :persistent_term.put(:sparebox_load, domains)
    Store.update("sparebox", &%{&1 | allowed_domains: domains || [:work]})
  end

  defp sparebox_agents(at),
    do: Enum.map(at.agents, &if(&1.slug == "w2", do: %{&1 | domain: :personal}, else: &1))

  defp seed_peer(requests) do
    TestEnv.put(Ontic.Fleet, transport: FleetStub)
    Req.Test.set_req_test_to_shared()

    load = Ontic.Ops.HostLoad.snapshot({18.0, 14.2, 9.6}, 10)

    snapshot =
      FleetStub.snapshot()
      |> Map.merge(%{
        "capabilities" => %{
          "thread_pictures" => true,
          "mcpd_cards" => true,
          "artifacts" => true
        }
      })
      |> Map.merge(%{
        "workers" => [],
        "host_load" => Ontic.Ops.HostLoad.to_json(load),
        "telemetry" => HostTelemetry.to_json(busy_machine())
      })
      |> Map.update!("agents", &Enum.take(&1, 1))

    card = Enum.find(snapshot["waiting"], &(&1["kind"] == "card"))
    detail = put_in(card["detail"], ["card", "risk"], "low")
    card = %{card | "detail" => detail, "digest" => Ontic.Fleet.Remote.digest(detail)}
    hold = Enum.find(snapshot["waiting"], &(&1["id"] == "hold-h-8"))

    thumbs = :counters.new(1, [])
    gone = start_supervised!({Agent, fn -> MapSet.new() end})
    picture = IO.iodata_to_binary(photo(960, 600))
    lost = start_supervised!({Agent, fn -> MapSet.new() end}, id: :lost_answers)

    # How many messages each linked thread gains between two opens.
    gains = %{"log" => 30, "leap" => 120, "flood" => 400}

    opens =
      for gain <- Map.keys(gains),
          w <- ~w(1440 390),
          into: %{},
          do: {gain <> "-" <> w, :counters.new(1, [])}

    seed_meters()

    FleetStub.online!("sparebox", %{snapshot | "waiting" => [card, hold]}, fn
      %{request_path: "/peer/v1/operator/terminals"} = conn ->
        # The stub answers for every linked machine, and boathouse has none.
        boathouse? = inspect(Plug.Conn.get_req_header(conn, "authorization")) =~ "boathouse"
        far = if boathouse?, do: [], else: :persistent_term.get(:wave83_far, [])
        Req.Test.json(conn, %{terminals: far})

      %{request_path: "/peer/v1/operator/telemetry"} = conn ->
        Req.Test.json(conn, conn |> Plug.Conn.fetch_query_params() |> sparebox_load())

      %{path_info: ["peer", "v1", "sessions", "rota-" <> which]} = conn
      when which in ~w(ended busy worker) ->
        session = conn |> Plug.Conn.fetch_query_params() |> linked_session()
        Req.Test.json(conn, Map.merge(session, linked_way(which)))

      %{path_info: ~w(peer v1 operator sessions rota-ended continue)} = conn ->
        Req.Test.json(conn, %{"thread" => "triage-pm"})

      %{path_info: ~w(peer v1 operator sessions rota-busy continue)} = conn ->
        words = "This agent has a live session now. Open its thread to go on."
        conn |> Plug.Conn.put_status(409) |> Req.Test.json(%{"error" => words})

      %{method: "POST", request_path: "/peer/v1/operator/cli_sessions"} = conn ->
        Req.Test.json(conn, %{"thread" => "quay-rota"})

      %{request_path: "/peer/v1/operator/cli_sessions"} = conn ->
        Req.Test.json(conn, cli_sessions())

      %{request_path: "/peer/v1/operator/sessions"} = conn ->
        Req.Test.json(conn, conn |> Plug.Conn.fetch_query_params() |> linked_sessions())

      %{path_info: ~w(peer v1 sessions rota)} = conn ->
        Req.Test.json(conn, conn |> Plug.Conn.fetch_query_params() |> linked_session())

      %{path_info: ~w(peer v1 operator threads quay-rota shown part-hours)} = conn ->
        points =
          for {day, n} <- [{"Mon", 6}, {"Tue", 9}, {"Wed", 4}, {"Thu", 11}], do: [day, n, nil]

        Req.Test.json(conn, %{
          "kind" => "chart",
          "mark" => "bar",
          "title" => "Crane hours",
          "encoding" => %{"x" => "Day", "y" => "Hours"},
          "points" => points,
          "domain" => "work"
        })

      %{path_info: ~w(peer v1 operator threads quay-rota shown part-gone)} = conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "It is gone."})

      %{path_info: ~w(peer v1 operator threads quay-rota shown files-plan)} = conn ->
        lines = for n <- 1..6, do: "crane_#{n}: night"
        block = %{"name" => "rota.yml", "from" => 1, "range" => "1-6", "lines" => lines}
        Req.Test.json(conn, %{"kind" => "files", "blocks" => [block], "domain" => "work"})

      %{path_info: ~w(peer v1 operator threads quay-rota act projects)} = conn ->
        projects = [
          %{"id" => "p-larch", "name" => "The larch", "domain" => "work"},
          %{"id" => "p-quarry", "name" => "Quarry delivery schedule and rota", "domain" => "work"}
        ]

        Req.Test.json(conn, %{"projects" => projects, "current" => "p-larch"})

      %{path_info: ~w(peer v1 operator threads quay-rota act suggest_name)} = conn ->
        Req.Test.json(conn, %{
          "record" => %{"title" => "Quay rota for January"},
          "was" => %{"title" => "Plan the quay rota", "title_source" => "manual"}
        })

      # The weather station of this machine, as another machine sends it.
      %{path_info: ~w(peer v1 operator threads weather-far) ++ rest} = conn ->
        far_station(conn, rest)

      # boathouse can clone a project that it does not have, and has no checkout of Loom.
      %{method: "GET", request_path: "/peer/v1/operator/projects"} = conn ->
        asked = Plug.Conn.fetch_query_params(conn).query_params
        boathouse? = inspect(Plug.Conn.get_req_header(conn, "authorization")) =~ "boathouse"

        answer =
          cond do
            Map.has_key?(asked, "clone_url") ->
              %{"state" => "clone"}

            boathouse? and asked["repo"] == @loom ->
              %{"state" => "cannot", "why" => "No checkout."}

            true ->
              %{"state" => "can"}
          end

        Req.Test.json(conn, answer)

      %{method: "GET", request_path: "/peer/v1/operator/folders"} = conn ->
        asked = Plug.Conn.fetch_query_params(conn).query_params
        Req.Test.json(conn, OnticWeb.LinkedFolders.answer(asked, [:work, :personal]))

      # A thread of this machine, as sparebox sends it, with the acts of the place menu.
      %{path_info: ~w(peer v1 operator threads crane-far act) ++ [act]} = conn ->
        thread = ThreadLive.Thread.load(@crane_thread)
        {:ok, params, _conn} = Plug.Conn.read_body(conn)
        params = if params == "", do: %{}, else: Jason.decode!(params)
        {:ok, answer} = ThreadLive.Act.run(thread, act, params)

        answer =
          with %Ontic.Threads.Thread{away: away} <- answer, do: %{"record" => %{"away" => away}}

        Req.Test.json(conn, answer)

      %{method: "POST", path_info: ~w(peer v1 operator threads crane-moved send)} = conn ->
        Req.Test.json(conn, %{"state" => "queued"})

      %{path_info: ~w(peer v1 operator threads crane-moved) ++ rest} = conn ->
        far_station(conn, rest, @crane_there)

      %{path_info: ~w(peer v1 operator threads crane-far) ++ rest} = conn ->
        far_station(conn, rest, @crane_thread)

      # A settled card names the thread as its own machine does.
      %{path_info: ~w(peer v1 operator threads invoice-desk holds) ++ [ref]} = conn ->
        far_desk(conn, ["holds", ref])

      %{path_info: ~w(peer v1 operator files) ++ [id]} = conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        %{conn | params: Map.put(conn.query_params, "id", URI.decode(id))}
        |> Plug.Conn.assign(:peer_domains, [:work, :personal])
        |> OnticWeb.Peer.OperatorController.call(:file)

      %{path_info: ~w(peer v1 operator threads tide-far) ++ rest} = conn ->
        far_tides(conn, rest)

      %{path_info: ~w(peer v1 operator threads invoice-far) ++ rest} = conn ->
        far_desk(conn, rest)

      %{path_info: ~w(peer v1 operator threads) ++ ["ferry-" <> _ = name | rest]} = conn ->
        far_ferry(conn, name, rest)

      %{path_info: ~w(peer v1 operator threads spring-beds) ++ rest} = conn ->
        far_ferry(conn, "spring-beds", rest)

      %{path_info: ~w(peer v1 operator threads) ++ ["import-" <> name, "stream"]} = conn ->
        {owner, ref} = conn.private.req_private.ontic_thread
        :counters.add(opens[name], 1, 1)
        [gain, _width] = String.split(name, "-")
        last = 30 + gains[gain] * :counters.get(opens[name], 1)

        :persistent_term.put({:linked_page, name}, {owner, ref})

        page = %{
          "status" => "idle",
          "entries" => linked_log(last - 49, last),
          "cursor" => if(last > 50, do: to_string(last - 50))
        }

        send(
          owner,
          {:remote_thread, ref, {:data, "event: page\ndata: #{Jason.encode!(page)}\n\n"}}
        )

        monitor = Process.monitor(owner)

        receive do
          {:DOWN, ^monitor, :process, ^owner, _} -> Plug.Conn.send_resp(conn, 200, "")
        end

      %{path_info: ~w(peer v1 operator threads) ++ ["import-" <> _name]} = conn ->
        %{"before" => before} = Plug.Conn.fetch_query_params(conn).query_params
        last = String.to_integer(before)
        cursor = if(last > 50, do: to_string(last - 50))
        Req.Test.json(conn, %{"entries" => linked_log(last - 49, last), "cursor" => cursor})

      %{request_path: "/peer/v1/operator/threads/triage-pm/stream"} = conn ->
        {owner, ref} = conn.private.req_private.ontic_thread

        # Short messages: a drawing of this page goes here as JSON, and Req's stand-in for a
        # machine takes 1 MB, where a real one takes 8.
        page = %{
          "status" => "waiting",
          "session_id" => hold["session_id"],
          "entries" =>
            for(
              entry <- linked_log(1, 20),
              do: %{entry | "text" => hd(String.split(entry["text"], " matches"))}
            ) ++
              [
                %{
                  "id" => "msg-21",
                  "type" => "agent",
                  "at" => "2026-12-09T07:21:00Z",
                  "text" =>
                    "The [plan](/projects/triage) follows the [guide](https://example.com/guide).\\\nont-gh78 waits for it.\n\n- ont-gh78\n\nRead the [notes](https://example.com/guide) with\\\n`lib/import/steps.ex` first.\n\nThe [entry](https://example.com/guide) names\\\n5b0f3a1c-7d42-4e19-9c60-2f8d1e7a4b35, which is its record.\n\n- `lib/import/alone.ex`",
                  "tickets" => [
                    %{"id" => "ont-gh78", "board" => "harbour", "title" => "Paint the pier"}
                  ],
                  "head" => true,
                  "done" => true,
                  "reply" => true
                }
              ]
        }

        send(
          owner,
          {:remote_thread, ref, {:data, "event: page\ndata: #{Jason.encode!(page)}\n\n"}}
        )

        monitor = Process.monitor(owner)

        receive do
          {:DOWN, ^monitor, :process, ^owner, _} -> Plug.Conn.send_resp(conn, 200, "")
        end

      # This machine's own thread stands in for one of sparebox, and so does what opens under it.
      %{path_info: ~w(peer v1 operator threads new-threads children) ++ rest} = conn ->
        children(conn, rest, lost, requests)

      %{path_info: ["peer", "v1", "operator", "threads", slug, "artifacts"]} = conn
      when slug == "new-threads" or byte_size(slug) == 36 ->
        Req.Test.json(conn, %{"rows" => []})

      # A link that serves work alone.
      %{path_info: ["peer", "v1", "operator", "threads", slug, "info"]} = conn
      when byte_size(slug) == 36 ->
        thread = ThreadLive.Thread.load(slug)
        session = ThreadLive.Remote.session(thread, nil)
        json = ThreadLive.Info.to_json("thread:" <> slug, thread, session, :work)
        Req.Test.json(conn, json)

      %{path_info: ["peer", "v1", "operator", "threads", slug, "context"]} = conn
      when byte_size(slug) == 36 ->
        thread = ThreadLive.Thread.load(slug)
        Req.Test.json(conn, ThreadLive.RemoteTabs.json(thread, "context", :work))

      %{path_info: ["peer", "v1", "operator", "threads", slug, "compactions", id]} = conn
      when byte_size(slug) == 36 ->
        thread = ThreadLive.Thread.load(slug)
        Req.Test.json(conn, ThreadLive.Remote.compaction_json(thread, URI.decode(id), :work))

      %{path_info: ["peer", "v1", "operator", "threads", slug, "diff"]} = conn
      when byte_size(slug) == 36 ->
        params = Plug.Conn.fetch_query_params(conn).query_params

        {:ok, json} =
          slug |> ThreadLive.Thread.load() |> ThreadLive.RemoteDiff.files_json(params, :work)

        Req.Test.json(conn, json)

      %{path_info: ["peer", "v1", "operator", "threads", slug, "stream"]} = conn
      when slug == "new-threads" or byte_size(slug) == 36 ->
        {owner, ref} = conn.private.req_private.ontic_thread
        local = if slug == "new-threads", do: "triage-pm", else: slug
        thread = ThreadLive.Thread.load(local)
        session = if slug == local, do: ThreadLive.Remote.session(thread, nil)

        page = %{
          "thread" => ThreadLive.Remote.thread_json(thread, session),
          "status" => "idle",
          "entries" => if(slug == local, do: replies(), else: linked_log(1, 8))
        }

        # How full its context is, for a session that says so.
        page =
          if session && session.fill,
            do: Map.put(page, "health", ThreadLive.RemoteHealth.json(thread, session, :work)),
            else: page

        json = Jason.encode!(page)
        send(owner, {:remote_thread, ref, {:data, "event: page\ndata: #{json}\n\n"}})
        monitor = Process.monitor(owner)

        receive do
          {:DOWN, ^monitor, :process, ^owner, _} -> Plug.Conn.send_resp(conn, 200, "")
        end

      %{request_path: "/peer/v1/operator/tickets/one"} = conn ->
        board = %{
          "slug" => "harbour",
          "name" => "Harbour",
          "domain" => "work",
          "state" => "ready"
        }

        ticket = %{
          "id" => "ont-gh78",
          "title" => "Paint the pier",
          "status" => "open",
          "description" => "The north side first."
        }

        Req.Test.json(conn, %{"board" => board, "ticket" => ticket, "blockers" => []})

      %{request_path: "/peer/v1/operator/tickets"} = conn ->
        case Plug.Conn.fetch_query_params(conn).query_params do
          %{"board" => "quay", "limit" => limit} ->
            Req.Test.json(conn, limit |> String.to_integer() |> cedar_tickets())

          _other ->
            Req.Test.json(conn, %{"boards" => [], "rows" => [], "total" => 0, "closed" => 0})
        end

      %{path_info: ["peer", "v1", "operator", "threads", pm, "send"]} = conn
      when pm in ~w(cedar-pm harbor-pm) ->
        Req.Test.json(conn, %{"state" => "queued"})

      %{method: "GET", request_path: "/peer/v1/operator/projects/cedar/worktrees"} = conn ->
        Req.Test.json(conn, cedar_worktrees())

      %{method: "POST", request_path: "/peer/v1/operator/projects/cedar/worktrees"} = conn ->
        Req.Test.json(conn, %{
          "refused" => "quay-rope-order holds changes that no commit has."
        })

      %{method: "GET", request_path: "/peer/v1/operator/repos"} = conn ->
        Req.Test.json(conn, %{"repos" => sparebox_repos()})

      %{method: "GET", path_info: ["peer", "v1", "operator", "repos", id]} = conn ->
        fact = %{"ref" => "f-crane1", "statement" => "crane-logs is read by the night desk"}
        repo = Enum.find(sparebox_repos(), &(&1["id"] == id))
        Req.Test.json(conn, Map.merge(repo, %{"facts" => [fact], "more" => 0}))

      %{method: "POST", request_path: "/peer/v1/operator/repos"} = conn ->
        Req.Test.json(conn, %{"refused" => "sparebox could not track that repo."})

      %{method: "GET", request_path: "/peer/v1/operator/projects/cedar/backfill"} = conn ->
        if Plug.Conn.fetch_query_params(conn).query_params["scan"] do
          Req.Test.json(conn, cedar_scan())
        else
          cedar_import_ends()
          Req.Test.json(conn, cedar_backfill())
        end

      %{method: "POST", request_path: "/peer/v1/operator/projects/cedar/backfill"} = conn ->
        Req.Test.json(conn, conn |> Req.Test.raw_body() |> Jason.decode!() |> cedar_step())

      %{method: "GET", request_path: "/peer/v1/operator/projects/cedar/handover"} = conn ->
        Req.Test.json(conn, cedar_handover())

      %{request_path: "/peer/v1/projects/cedar"} = conn ->
        board = %{"slug" => "quay", "name" => "quay", "domain" => "work"}
        project = %{"slug" => "cedar", "name" => "Cedar", "domain" => "work", "workers" => []}
        handover? = match?(%{handover?: true}, :persistent_term.get(:cedar_inputs, nil))
        Req.Test.json(conn, Map.merge(project, %{"boards" => [board], "handover" => handover?}))

      %{path_info: ["peer", "v1", "artifacts", "n-cedar-" <> n]} = conn ->
        note = "## Crane inspection\n\nThe rail of crane 2 is worn on the north side."
        row = Enum.at(cedar_artifacts(), String.to_integer(n) - 1)
        preview = %{"kind" => "markdown", "source" => note}
        Req.Test.json(conn, %{"row" => row, "preview" => preview})

      %{request_path: "/peer/v1/operator/updates"} = conn ->
        Req.Test.json(conn, Store.get("sparebox").snapshot["updates"])

      %{request_path: "/peer/v1/messages"} = conn ->
        lantern? = URI.decode_query(conn.query_string)["q"] == "lantern"
        Req.Test.json(conn, %{"hits" => if(lantern?, do: lanterns(), else: []), "left" => 0})

      %{request_path: "/peer/v1/artifacts"} = conn ->
        # Only the probe that searches for them sees them.
        params = Plug.Conn.fetch_query_params(conn).query_params

        page =
          case params["q"] do
            "harbor " <> width ->
              %{"rows" => harbor(width), "next" => nil}

            "dock log" ->
              dock(params["cursor"])

            # Its second page is there on the first visit alone.
            "dock gone " <> _width = q ->
              dock_once(q, params["cursor"], gone)

            _other when :erlang.map_get("project", params) == "cedar" ->
              %{"rows" => cedar_artifacts(), "next" => nil}

            _other ->
              %{"rows" => [], "next" => nil}
          end

        Req.Test.json(conn, page)

      %{path_info: ["peer", "v1", "artifacts", "n-dock-" <> n]} = conn ->
        %{"rows" => [row | _]} = dock(n)
        Req.Test.json(conn, %{"row" => row, "failed" => "Nothing to show."})

      # Drawn by the third time it is asked for.
      %{path_info: ["peer", "v1", "artifacts", "n-harbor-" <> width, "thumb"]} = conn ->
        File.write!(requests, "thumb #{width} #{conn.query_string}\n", [:append])
        :counters.add(thumbs, 1, 1)

        if rem(:counters.get(thumbs, 1), 3) == 0 do
          conn
          |> Plug.Conn.put_resp_header("content-type", "image/png")
          |> Plug.Conn.send_resp(200, picture)
        else
          Plug.Conn.send_resp(conn, 404, "")
        end

      %{request_path: "/peer/v1/operator/threads/triage-pm/send"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        %{"text" => text} = sent = Jason.decode!(body)
        drawn = if sent["picture"], do: "picture", else: "words"
        File.write!(requests, "send #{drawn} #{inspect(text)}\n", [:append])
        Req.Test.json(conn, %{"outcome" => "ok"})

      %{request_path: "/peer/v1/operator/search"} = conn ->
        none = %{"agents" => [], "tickets" => [], "facts" => [], "sessions" => []}
        Req.Test.json(conn, none)

      # What this stand-in does not have, a raise here would end the page that asked.
      %{method: "GET"} = conn ->
        Plug.Conn.send_resp(conn, 404, "")

      conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decision = Jason.decode!(body)["decision"]
        File.write!(requests, "#{Path.basename(conn.request_path)} #{decision}\n", [:append])

        if String.ends_with?(conn.request_path, "/card-c1") do
          # It answers when the probe has seen the other card's answer.
          Process.register(self(), :card_c1)

          receive do
            :answer -> Process.unregister(:card_c1)
          end
        end

        conn
        |> Plug.Conn.put_status(409)
        |> Req.Test.json(%{"error" => "The request changed. Review it again."})
    end)
  end

  # It takes a moment, as a real machine does. The first answer to a message that names a lost
  # one is dropped after the thread is there.
  defp children(conn, rest, lost, requests) do
    alias OnticWeb.Peer.ChildController

    {:ok, body, conn} = Plug.Conn.read_body(conn)
    body = if body == "", do: %{}, else: Jason.decode!(body)
    Process.sleep(900)

    {action, params} =
      case rest do
        [] -> {:create, body}
        [mid] -> {:show, %{"message_id" => mid}}
      end

    params = Map.put(params, "slug", "triage-pm")

    answer =
      %{conn | params: params}
      |> Plug.Conn.assign(:peer_domains, [:work, :personal])
      |> ChildController.call(action)

    text = body["text"] || ""
    %{"slug" => child} = Jason.decode!(answer.resp_body)
    File.write!(requests, "child #{child}\n", [:append])

    first? =
      Agent.get_and_update(lost, &{not MapSet.member?(&1, text), MapSet.put(&1, text)})

    if first? and text =~ "lost answer",
      do: Req.Test.transport_error(conn, :timeout),
      else: answer
  end
end
