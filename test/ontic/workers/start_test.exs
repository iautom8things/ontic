Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.StartTest do
  # workers.start over /mcp from a PM session, on the fake harness with
  # temp boards and the fake bw, make and git (ontic.workers).
  # async: false -- contends on shared worker ticket_ref unique index
  use Ontic.RuntimeCase, async: false

  @moduletag :workers

  import ExUnit.CaptureLog, only: [with_log: 1]
  import Ontic.WorkersHelpers

  alias Ontic.{Agents, FakeHarness, Pending, Projects, Repo, Workers}
  alias Ontic.Agents.Version
  alias Ontic.Ontology.RuntimeBinding
  alias Ontic.Runtime.Launch
  alias Ontic.Sessions.{McpToken, Session}
  alias Ontic.Workers.Worker
  alias Ontic.Workers.Tickets

  setup %{seeded: s} do
    %{session: pm, bearer: bearer} = caller!(s.pm)
    {:ok, pm: pm, bearer: bearer}
  end

  defp worker_session(ref),
    do: Repo.one!(from x in Session, where: x.kind == :worker and x.ticket_ref == ^ref)

  @tag spec: "ontic.workers.follows_run_free"
  test "a worker runs free while the session that started it does, and the owner's pick wins", %{
    seeded: s
  } do
    refs = ~w(bw-rf1 bw-rf2 bw-rf3 bw-rf4)
    t = boards!(%{"triage" => [project: "triage", tickets: refs]})
    template!(%{permission: :ask})

    session = &Ontic.ToolsHelpers.session!(s.pm, %{mode: &1})
    start = &start_worker!(Ontic.ToolsHelpers.bearer!(&1), &2)
    mode = &Ontic.Helpers.permission(Repo.get!(Session, worker!(&1).session_id))

    old = %{
      board: t.boards["triage"],
      repo: t.boards["triage"],
      project_id: s.triage.id,
      status: :dequeued
    }

    # The owner picked before, on one Ask me and on the other Run free.
    insert_worker!(Map.merge(old, %{ticket_ref: "bw-rf2", permission: :ask}))
    insert_worker!(Map.merge(old, %{ticket_ref: "bw-rf3", permission: :run_free}))

    free = session.(:run_free)
    start.(free, "bw-rf1")
    start.(free, "bw-rf2")
    start.(session.(:ask), "bw-rf3")
    assert {:ok, _} = Workers.start(Workers.owner(), "bw-rf4")

    assert Enum.map(refs, mode) == [:run_free, :ask, :run_free, :ask]
    # What a worker took over never reads as a pick of the owner.
    assert Enum.map(refs, &worker!(&1).permission) == [nil, :ask, :run_free, nil]

    # The starter goes to Ask me, and so does the worker's next session.
    turn = &(free |> Repo.reload!() |> Ecto.Changeset.change(mode: &1) |> Repo.update!())
    turn.(:ask)
    assert Workers.permission("bw-rf1") == nil
    turn.(:run_free)
    assert Workers.permission("bw-rf1") == :run_free

    # A later start of the same ticket by a session in Ask me begins without it.
    assert {:ok, _} = Workers.stop(Workers.owner(), "bw-rf1")
    start.(session.(:ask), "bw-rf1")
    assert mode.("bw-rf1") == :ask
  end

  @tag spec: "ontic.workers.keeps_ask"
  test "what an agent that asks starts has Ask saved, on a ticket and a brief, also in the queue",
       %{seeded: s} do
    t = boards!(%{"triage" => [project: "triage", tickets: ~w(bw-ka1 bw-ka2 bw-ka3)]})
    assert Agents.current_version(Agents.get("worker")).permission == :run_free
    session = &(s.pm |> Ontic.ToolsHelpers.session!(%{mode: &1}) |> Ontic.ToolsHelpers.ctx())
    caller = &Ontic.Tools.Context.caller(session.(&1))
    asks = caller.(:ask)
    saved = &{worker!(&1).permission, Workers.permission(&1)}

    # Started while it may still run free, and starting again after.
    assert {:ok, _} = Workers.start(asks, "bw-ka1")
    assert saved.("bw-ka1") == {nil, nil}

    :ok = Ontic.Safety.Switches.switch(:owner, :ask_first, false)
    assert saved.("bw-ka1") == {nil, :ask}
    assert {:ok, _} = Workers.start(asks, "bw-ka2")
    assert saved.("bw-ka2") == {:ask, :ask}
    assert Repo.get!(Session, worker!("bw-ka2").session_id).mode == :ask

    brief = [project: "triage", repo: t.boards["triage"]]

    with {:ok, %{ticket: ref}} <- Workers.start_brief(asks, "Count the seeds.", brief),
         do: assert(saved.(ref) == {:ask, :ask})

    cap!(0)
    assert {:ok, %{status: "queued"}} = Workers.start(asks, "bw-ka3")
    :ok = Ontic.Safety.Switches.switch(:owner, :ask_first, true)
    assert saved.("bw-ka3") == {:ask, :ask}
  end

  @tag spec: "ontic.workers.follows_run_free"
  test "Ask me on a worker holds after Retry and a resume, though its starter and template run free",
       %{seeded: s} do
    boards!(%{"triage" => [project: "triage", tickets: ["bw-am1"]]})
    assert Agents.current_version(Agents.get("worker")).permission == :run_free
    free = Ontic.ToolsHelpers.session!(s.pm, %{mode: :run_free})
    first = start_worker!(Ontic.ToolsHelpers.bearer!(free), "bw-am1")["session_id"]
    follow_idle!(first)
    assert {:ok, :ask} = Workers.set_permission(:owner, "bw-am1", :ask)

    mode = &Repo.get!(Session, &1).mode
    launched = &:sys.get_state(Ontic.Runtime.whereis(&1)).launch.permission
    finish = &(:ok = Ontic.Runtime.end_session(&1))

    finish.(first)
    assert eventually(fn -> Ontic.Runtime.whereis(first) == nil end)
    assert {:ok, resumed} = Ontic.Runtime.resume_for_message(Repo.get!(Session, first))
    assert {mode.(resumed), launched.(resumed)} == {:ask, :ask}

    finish.(resumed)
    assert eventually(fn -> Ontic.Runtime.whereis(resumed) == nil end)
    assert {:ok, _} = Workers.retry(Workers.owner(), "bw-am1")
    again = worker!("bw-am1").session_id
    assert again not in [first, resumed]
    assert {mode.(again), launched.(again)} == {:ask, :ask}
  end

  @tag spec: "ontic.workers.remote_operator"
  test "a start from a linked machine leaves the queue under the project's rules here", %{
    seeded: s
  } do
    Ontic.FleetStub.use_stub!()
    boards!(%{"triage" => [project: "triage", tickets: ["bw-94a", "bw-94b"]]})
    cap!(0)
    caller = %{Workers.owner() | actor: {:owner, "peer:remote"}}
    rule = &Ontic.Ontology.capture_agreement(:owner, s.triage, Ecto.UUID.generate(), &1, %{})

    start = fn ref ->
      {:ok, %{status: "queued", ticket: ref}} =
        Workers.start(caller, ref, harness: :claude, profile: "work")

      ref
    end

    {:ok, _} = rule.("protect:lib")
    free = start.("bw-94a")
    cap!(1)
    Workers.promote()
    assert %{status: :started, session_id: "" <> _} = worker!(free)

    cap!(0)
    refused = start.("bw-94b")
    {:ok, _} = rule.("deny profile claude/work")
    cap!(2)
    Workers.promote()
    assert %{status: :failed, session_id: nil, error: why} = worker!(refused)
    assert why =~ "A project agreement prohibits this"
  end

  @tag spec: "ontic.ontology.req.runtime_impact"
  test "promotion checks new project restrictions before creating a worktree", %{seeded: s} do
    t = boards!(%{"triage" => [project: "triage", tickets: ["bw-92a"]]})
    cap!(0)

    assert {:ok, %{status: "queued", ticket: ref}} =
             Workers.start(Workers.owner(), "bw-92a", harness: :claude, profile: "work")

    queued = worker!(ref)

    assert {:ok, _} =
             Ontic.Ontology.capture_agreement(
               :owner,
               s.triage,
               "Worker account",
               "deny profile claude/work",
               %{}
             )

    assert Repo.get_by!(RuntimeBinding,
             operation: "queue",
             operation_id: queued.id
           ).blocked

    clear!(t.log)
    cap!(1)
    Workers.promote()
    assert %{status: :failed, session_id: nil, error: error} = worker!(ref)
    assert error =~ "agreement"
    assert calls(t.log, "git") == []
  end

  @tag spec: "ontic.workers.work_profile_default"
  @tag spec: "ontic.workers.domain_rule_before_side_effects"
  @tag spec: "ontic.agents.runs_on_domain_rule"
  test "disabled work profiles block explicit starts and template changes but allow fallback", %{
    bearer: bearer
  } do
    boards!(%{"triage" => [project: "triage", tickets: ["bw-7q2"]]})
    template = template!(%{harness: :claude, profile: "k3"})
    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, "k3"}, true)
    reason = "Claude k3 is disabled. Enable it in Settings → Profiles and models."

    assert {:tool_error, ^reason} =
             call!(bearer, "workers.start", %{
               "ticket_ref" => "bw-7q2",
               "harness" => "claude",
               "profile" => "k3"
             })

    start_worker!(bearer, "bw-7q2")
    assert worker_session("bw-7q2").profile == "work"
    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, "personal"}, true)

    assert {:error, {:domain_rule, message}} =
             Agents.update(:owner, template, %{profile: "personal"}, template.version)

    assert message =~ "Claude personal is disabled"
  end

  @tag spec: "ontic.workers.configured_boards_only"
  test "a saved board with symlinked packed-refs fails bare lookup closed with zero Beadwork calls",
       %{bearer: bearer} do
    t =
      boards!(%{
        "good" => [tickets: ["look-1"]],
        "saved" => [tickets: ["look-1"], listed: false]
      })

    saved = t.boards["saved"]
    assert {:ok, ^saved} = Ontic.Bw.add_board_path(:owner, saved, :work)
    loose = Path.join(saved, ".git/refs/heads/beadwork")
    sha = loose |> File.read!() |> String.trim()

    target = Path.join(t.root, "packed-target")
    File.write!(target, "#{sha} refs/heads/beadwork\n")
    packed = Path.join(saved, ".git/packed-refs")
    File.ln_s!(target, packed)
    assert {:error, {^packed, :symlink}} = Ontic.Git.Refs.checkout_has_beadwork?(saved)
    clear!(t.log)

    assert {:error, "Could not check every board" <> _} = Tickets.find(:owner, "look-1")

    assert {:tool_error, "Could not check every board" <> _} =
             call!(bearer, "workers.start", %{"ticket_ref" => "look-1"})

    assert calls(t.log) == []
    refute Workers.get("look-1")

    # Symlinked loose beadwork ref and refs/heads directory also fail closed before Beadwork.
    File.rm!(packed)
    loose_target = Path.join(t.root, "loose-target")
    File.rename!(loose, loose_target)
    File.ln_s!(loose_target, loose)
    assert {:error, "Could not check every board" <> _} = Tickets.find(:owner, "look-1")
    assert calls(t.log) == []
    File.rm!(loose)

    heads = Path.join(saved, ".git/refs/heads")
    real_heads = Path.join(t.root, "real-heads")
    File.rename!(heads, real_heads)
    File.ln_s!(real_heads, heads)
    assert {:error, "Could not check every board" <> _} = Tickets.find(:owner, "look-1")
    assert calls(t.log) == []
  end

  @tag spec: "ontic.worktrees.board_identity"
  test "a fresh repository at the same path cannot take a queued ticket or citation" do
    t = boards!(%{"repo" => [tickets: ["swap-1"]]})
    board = t.boards["repo"]
    cap!(0)
    assert {:ok, %{status: "queued", ticket: handle}} = Workers.start(Workers.owner(), "swap-1")
    worker = worker!(handle)
    original = Ontic.Bw.Identity.ensure!(board)
    locator = Ontic.Bw.Identity.locator(original, board, "swap-1")
    assert Ontic.Bw.TicketKey.current?(worker)
    File.rename!(board, board <> "-old")
    Ontic.TestTmp.board!(board)
    assert Ontic.Bw.board?(board)
    refute Ontic.Bw.TicketKey.current?(worker)
    refute Ontic.Bw.Identity.matches?(locator, board)
    refute Ontic.Bw.TicketKey.worker(board, "swap-1")

    assert {:error, "The configured board no longer matches" <> _} =
             Workers.start_now(:owner, handle)

    assert {:error, "The configured board no longer matches" <> _} =
             Workers.retry(Workers.owner(), handle)

    replacement = Ontic.Bw.TicketKey.claim!(board, "swap-1", false)
    refute replacement.board_uuid == original.id
    refute replacement.worker_ref == handle
    assert calls(t.log, "git") == []
  end

  @tag spec: "ontic.worktrees.board_identity"
  test "a duplicate without registry entries requires a board before setup and keeps separate queue slots",
       %{bearer: bearer} do
    t = boards!(%{"left" => [tickets: ["bw-11"]], "right" => [tickets: ["bw-11"]]})
    registry = Path.join(t.root, "missing.bw")
    refute File.exists?(registry)

    Ontic.ToolsHelpers.put_env(Ontic.Bw.CLI,
      env: List.keydelete(t.env, "FAKE_BW_REGISTRY", 0),
      registry_path: registry
    )

    assert Tickets.registry_boards("bw-11") == []
    cap!(1)
    assert {:tool_error, message} = call!(bearer, "workers.start", %{"ticket_ref" => "bw-11"})
    assert message =~ "Ambiguous"
    assert calls(t.log, "git") == []
    refute Workers.get("bw-11")

    left = start_worker!(bearer, "bw-11", %{"board" => t.boards["left"] <> "/"})
    keep_busy!(left["session_id"])
    right = start_worker!(bearer, "bw-11", %{"board" => t.boards["right"]})
    assert right["status"] == "queued"
    assert left["ticket"] != right["ticket"]
    assert worker!(left["ticket"]).board == t.boards["left"]
    assert worker!(right["ticket"]).board == t.boards["right"]

    assert {:ok, %{state: "queued", ticket: ref}} =
             Workers.retry(Workers.owner(), right["ticket"])

    assert ref == right["ticket"]

    assert OnticWeb.TicketComponents.live_worker("bw-11", %{path: t.boards["left"]}).ticket_ref ==
             left["ticket"]

    assert OnticWeb.TicketComponents.live_worker("bw-11", %{path: t.boards["right"]}).ticket_ref ==
             right["ticket"]

    assert {:error, "Ambiguous" <> _} = Workers.start(Workers.owner(), "bw-11")
  end

  @tag spec: "ontic.platform.repo_board_project"
  test "birch and cedar route to their repo projects unless a board names an override" do
    root = Ontic.TestTmp.dir!("board-projects")
    birch = Path.join(root, "birch")
    cedar = Path.join(root, "cedar")

    {:ok, birch_project} =
      Projects.create(:owner, %{name: "Birch", domain: :work, workdir: birch <> "/"})

    {:ok, cedar_project} =
      Projects.create(:owner, %{name: "Cedar", domain: :work, workdir: cedar})

    assert birch_project.workdir == birch
    assert Tickets.board_project(birch <> "/").id == birch_project.id
    assert Tickets.board_project(cedar).id == cedar_project.id

    Ontic.ToolsHelpers.put_env(Workers, boards: %{birch => [project: "triage"]})
    assert Tickets.board_project(birch).slug == "triage"
    assert Tickets.board_project(cedar).id == cedar_project.id
  end

  @tag spec: "ontic.workers.start_runs_worker"
  @tag spec: "ontic.workers.scenario.pm_starts_worker"
  test "the PM starts a worker through start_session/2 with its session as parent", %{
    seeded: s,
    pm: pm,
    bearer: bearer,
    log: harness_log
  } do
    t = boards!(%{"triage" => [project: "triage", tickets: ["bw-9k1"]]})
    template = template!(%{model: "sonnet"})

    before_versions =
      Repo.aggregate(from(v in Version, where: v.agent_id == ^template.id), :count)

    assert "workers.start" in Ontic.ToolsHelpers.tool_names(bearer)

    answer =
      start_worker!(bearer, "bw-9k1", %{
        "harness" => "codex",
        "model" => "gpt-5.5-codex",
        "profile" => "work"
      })

    path = Path.join(t.root, "triage-bw-9k1")
    row = worker_session("bw-9k1")

    assert {row.kind, row.ticket_ref, row.project_id} == {:worker, "bw-9k1", s.triage.id}
    assert {row.harness, row.model, row.profile} == {:codex, "gpt-5.5-codex", "work"}
    assert row.agent_version_id == Agents.current_version(template).id
    assert {row.cwd, row.parent_session_id} == {path, pm.id}

    assert eventually(fn -> FakeHarness.starts(harness_log) != [] end)
    assert [start] = FakeHarness.starts(harness_log)
    assert start["cwd"] == path

    assert Repo.aggregate(from(v in Version, where: v.agent_id == ^template.id), :count) ==
             before_versions

    assert Enum.map(calls(t.log), & &1.tool) -- ["bw", "git"] == []

    assert %{
             "ticket" => "bw-9k1",
             "harness" => "Codex",
             "model" => "gpt-5.5-codex",
             "profile" => "work",
             "worktree" => ^path,
             "stage" => "started"
           } = answer

    assert answer["session_id"] == row.id
  end

  @tag spec: "ontic.workers.start_runs_worker"
  @tag spec: "ontic.workers.work_profile_default"
  @tag spec: "ontic.workers.scenario.defaults_from_template"
  @tag spec: "ontic.runtime.session.req.token_never_exposed"
  test "a start that names nothing runs the template's definition on the work profile for a work ticket and keeps its MCP config out of the worktree",
       %{bearer: bearer} do
    t = boards!(%{"triage" => [project: "triage", tickets: ["bw-7q2"]]})
    template = template!(%{model: "sonnet"})

    before_versions =
      Repo.aggregate(from(v in Version, where: v.agent_id == ^template.id), :count)

    start_worker!(bearer, "bw-7q2")
    row = worker_session("bw-7q2")

    # The template runs on personal; a work ticket takes this host's work profile.
    assert {row.harness, row.model, row.profile, row.domain} ==
             {:claude, "sonnet", "work", :work}

    assert Repo.get_by!(Worker, ticket_ref: "bw-7q2").profile == "work"

    assert Repo.aggregate(from(v in Version, where: v.agent_id == ^template.id), :count) ==
             before_versions

    # Claude's MCP config sits under the state root, so the
    # worker's git worktree never shows it as untracked.
    assert File.exists?(Launch.mcp_config_path(row.id))
    assert File.ls!(Path.join(t.root, "triage-bw-7q2")) |> Enum.filter(&(&1 =~ "mcp")) == []
  end

  @tag spec: "ontic.workers.configured_boards_only"
  @tag spec: "ontic.workers.scenario.ticket_off_the_list"
  test "a ticket on a board off the list is refused with Add this board, and runs once the owner adds it",
       %{bearer: bearer} do
    t =
      boards!(%{
        "triage" => [project: "triage", tickets: ["bw-9k1"]],
        "ontic" => [tickets: ["app-1"]],
        "scratch" => [tickets: ["zz-1"], prefix: "zz", listed: false]
      })

    scratch = t.boards["scratch"]
    assert Ontic.Workers.Tickets.find(:owner, "zz-1") == :none

    assert {:tool_error, message} = call!(bearer, "workers.start", %{"ticket_ref" => "zz-1"})
    assert message =~ "zz-1"
    assert calls(t.log, "git") == []
    refute Enum.any?(calls(t.log, "bw"), &(&1.args =~ scratch))
    refute Repo.exists?(from w in Worker, where: w.ticket_ref == "zz-1")
    refute Repo.exists?(from x in Session, where: x.ticket_ref == "zz-1")

    assert [item] = Pending.list_open(DateTime.utc_now(), kind: :proposal)
    assert item.refs["board"] == scratch
    assert item.refs["requested_domain"] == "work"
    assert {:ok, ^scratch} = Ontic.Bw.add_board(:owner, item.id, :work)

    assert %{"ticket" => "zz-1", "session_id" => _} = start_worker!(bearer, "zz-1")
    assert worker_session("zz-1").cwd == scratch <> "-zz-1"
  end

  @tag spec: "ontic.domains.req.scoped_reads"
  test "a work profile gets the same refusal before and after a personal board's workers start",
       %{bearer: bearer, seeded: seeded} do
    t =
      boards!(%{
        "private" => [
          tickets: [
            {"priv-1", "Private live ticket", "!hang"},
            {"priv-2", "Private queued ticket"}
          ],
          prefix: "priv",
          domain: :personal,
          project: "triage"
        ]
      })

    cap!(1)
    start = fn ref -> call!(bearer, "workers.start", %{"ticket_ref" => ref}) end
    assert {:tool_error, live_refusal} = start.("priv-1")
    assert {:tool_error, queued_refusal} = start.("priv-2")

    owner = Workers.owner()
    assert {:ok, %{session_id: priv1_sid}} = Workers.start(owner, "priv-1")
    assert eventually(fn -> Repo.get!(Session, priv1_sid).status == :running end)

    assert {:ok, %{status: "queued", ticket: handle}} =
             Workers.start(owner, "priv-2", board: t.boards["private"])

    refute handle == "priv-2"
    assert worker!("priv-1").project_id == seeded.triage.id
    assert worker!(handle).project_id == seeded.triage.id
    clear!(t.log)

    for ref <- ["priv-1", handle] do
      assert {:tool_error, "#{ref} has no worker."} ==
               call!(bearer, "workers.stop", %{"ticket_ref" => ref})
    end

    assert Workers.live_session("priv-1")
    assert worker!(handle).status == :queued
    assert start.("priv-1") == {:tool_error, live_refusal}
    assert start.("priv-2") == {:tool_error, queued_refusal}
    assert calls(t.log) == []
  end

  @tag spec: "ontic.domains.req.board_domain_no_project"
  test "a work-board ticket on no project starts on a work profile and work-only reads list it" do
    boards!(%{"birch" => [tickets: ["ar-1"], prefix: "ar"]})

    assert {:ok, %{session_id: _}} =
             Workers.start(Workers.owner(), "ar-1", harness: "claude", profile: "work")

    worker = worker!("ar-1")
    assert {worker.project_id, worker.domain, worker.profile} == {nil, :work, "work"}
    assert worker_session("ar-1").profile == "work"
    assert [%{ticket: "ar-1"}] = Workers.status("ar-1", DateTime.utc_now(), work_only: true)
  end

  @tag spec: "ontic.workers.one_worker_per_ticket"
  @tag spec: "ontic.workers.scenario.second_start_same_ticket"
  test "a second start of a ticket answers with its live or queued worker and starts nothing", %{
    bearer: bearer,
    log: harness_log
  } do
    t = boards!(%{"triage" => [project: "triage", tickets: ["bw-9k1", "bw-5t1"]]})
    cap!(1)
    %{"session_id" => s_w1} = start_worker!(bearer, "bw-9k1")
    keep_busy!(s_w1)
    assert %{"status" => "queued", "position" => 1} = start_worker!(bearer, "bw-5t1")

    sessions = count(Session)
    workers = count(Worker)
    starts = length(FakeHarness.starts(harness_log))
    clear!(t.log)

    assert %{"ticket" => "bw-9k1", "state" => state, "message" => message} =
             start_worker!(bearer, "bw-9k1", %{"harness" => "grok"})

    assert state in ["starting", "running", "idle"]
    assert message =~ "already has a worker"

    assert %{"ticket" => "bw-5t1", "state" => "queued", "position" => 1} =
             start_worker!(bearer, "bw-5t1", %{"harness" => "claude"})

    assert {count(Session), count(Worker)} == {sessions, workers}
    assert calls(t.log, "git") == []
    assert length(FakeHarness.starts(harness_log)) == starts
    assert worker_session("bw-9k1").id == s_w1
  end

  @tag spec: "ontic.workers.worktree_made_by_wt_or_git"
  @tag spec: "ontic.workers.scenario.reuse_after_stop"
  test "a stopped worker's registered worktree is reused and no command runs", %{bearer: bearer} do
    t = boards!(%{"triage" => [project: "triage", tickets: ["bw-9k1"]]})
    path = Path.join(t.root, "triage-bw-9k1")

    %{"session_id" => first} = start_worker!(bearer, "bw-9k1")
    assert [%{args: "worktree add -b bw-9k1 " <> ^path}] = calls(t.log, "git")
    {pid, ref} = monitor!(first)
    assert {:ok, _} = call!(bearer, "workers.stop", %{"ticket_ref" => "bw-9k1"})
    assert_receive {:DOWN, ^ref, :process, ^pid, _}

    clear!(t.log)
    %{"session_id" => second} = start_worker!(bearer, "bw-9k1")

    assert second != first
    assert calls(t.log, "git") == []
    assert Repo.get!(Session, second).cwd == path
  end

  @tag spec: "ontic.workers.worktree_made_by_wt_or_git"
  @tag spec: "ontic.workers.scenario.worktree_command_fails"
  test "a worktree command that fails says so in words, logs the command and its status, and writes nothing",
       %{
         bearer: bearer
       } do
    boards!(%{
      "triage" => [project: "triage", tickets: ~w(bw-7q2 bw-9k1 bw-3m8 bw-2x8)]
    })

    for ref <- ~w(bw-7q2 bw-9k1 bw-3m8), do: start_worker!(bearer, ref)
    fake_env!([{"FAKE_GIT_EXIT", "128"}])

    {result, log} =
      with_log(fn -> call!(bearer, "workers.start", %{"ticket_ref" => "bw-2x8"}) end)

    assert {:tool_error, "Ontic could not make the worktree."} = result
    assert log =~ "git worktree add ended with exit status 128"
    refute Repo.exists?(from x in Session, where: x.ticket_ref == "bw-2x8")
    assert worker!("bw-2x8").status == :failed
    assert worker!("bw-2x8").error == "Ontic could not make the worktree."
    assert live_workers() == 3
  end

  @tag spec: "ontic.workers.domain_rule_before_side_effects"
  @tag spec: "ontic.workers.scenario.personal_project_refuses_work_profile"
  @tag spec: "ontic.workers.scenario.personal_profile_starts"
  test "a work login an agent picks for a personal project is a caution before any worktree, queue row or bearer, even at a full cap",
       %{bearer: bearer} do
    %{project: env, agent: env_pm} = env_pm!()
    {:ok, _} = Agents.update(:owner, env_pm, %{tools: ["workers.start"]}, env_pm.version)
    %{bearer: env_bearer} = caller!(env_pm)

    t =
      boards!(%{
        "triage" => [project: "triage"],
        "agent-env" => [project: env.slug, tickets: ["ae-4k2"]]
      })

    cap!(0)

    counts = fn ->
      {count(Worker), count(Session), count(McpToken), count(Ontic.Bw.Identity),
       count(Ontic.Bw.TicketKey)}
    end

    before = counts.()

    target = %{
      "ticket_ref" => "ae-4k2",
      "board" => t.boards["agent-env"],
      "harness" => "claude"
    }

    assert {:tool_error, refusal} =
             call!(env_bearer, "workers.start", Map.put(target, "profile", "k3"))

    assert refusal =~ "#{env.name} is personal and Claude k3 is a work login"

    assert {:tool_error, _reason} =
             call!(bearer, "workers.start", Map.put(target, "profile", "personal"))

    assert calls(t.log, "git") == []
    refute File.exists?(Path.join(t.root, "agent-env-ae-4k2"))
    assert counts.() == before

    cap!(4)
    start_worker!(env_bearer, "ae-4k2", %{"harness" => "claude", "profile" => "personal"})
    row = worker_session("ae-4k2")
    assert {row.harness, row.profile} == {:claude, "personal"}
    assert row.cwd == Path.join(t.root, "agent-env-ae-4k2")
  end

  test "Tickets.lookup succeeds with a warning when ticket is uniquely found on a healthy board while an unrelated board fails",
       %{bearer: bearer} do
    t =
      boards!(%{
        "triage" => [project: "triage", tickets: ["bw-ok1"]],
        "broken" => [tickets: ["zz-9"], prefix: "zz"]
      })

    # Make the unrelated board's `bw show` return a real CLI failure (not "no issue found")
    # so Tickets.lookup must log a warning and still succeed from the healthy board.
    broken = t.boards["broken"]
    File.write!(Path.join([broken, ".fake-bw", "bw-ok1.error"]), "fatal: broken board index\n")

    {result, log} =
      with_log(fn -> Tickets.find(:owner, "bw-ok1") end)

    assert {:ok, %{ref: "bw-ok1", board: triage_board}} = result
    assert triage_board == t.boards["triage"]
    assert log =~ "ignoring 1 unhealthy board"
    assert log =~ "fatal: broken board index"

    # Starting the ticket via workers.start also succeeds despite the unrelated broken board.
    assert %{"ticket" => "bw-ok1", "session_id" => _} = start_worker!(bearer, "bw-ok1")
  end

  describe "a board in a repo of no project" do
    setup do
      u = System.unique_integer([:positive])
      t = boards!(%{"notes" => [tickets: ["nt-1", "nt-2"], prefix: "nt"]})
      {:ok, Map.merge(t, %{u: u, board: t.boards["notes"]})}
    end

    defp project!(t, name, attrs \\ %{}) do
      dir = Ontic.TestTmp.board!(Path.join(t.root, name), beadwork: false)

      {:ok, project} =
        Projects.create(
          :owner,
          Map.merge(
            %{name: name, slug: "#{name}-#{t.u}", domain: :work, workdir: dir},
            attrs
          )
        )

      project
    end

    defp link!(project, board),
      do: {:ok, _} = Projects.BoardLinks.link(project, board, by: :owner)

    @tag spec: "ontic.workers.linked_board_repo"
    test "a worker works in the repo of the project it is linked to", t do
      project = project!(t, "app")
      link!(project, t.board)

      assert {:ok, %{session_id: id}} = Workers.start(Workers.owner(), "nt-1")
      path = Path.join(t.root, "app-nt-1")

      assert Repo.get!(Session, id).cwd == path
      assert %{repo: repo, board: board, project_id: project_id} = worker!("nt-1")
      assert {repo, board, project_id} == {project.workdir, t.board, project.id}
      assert Enum.all?(calls(t.log, "git"), &(&1.cwd == project.workdir))
    end

    @tag spec: "ontic.workers.linked_board_repo"
    test "a board no project is linked to keeps its own repo", t do
      # A personal project can show a work board, which makes its repo no place for the work.
      link!(project!(t, "home", %{domain: :personal}), t.board)
      gone = project!(t, "gone")
      link!(gone, t.board)
      {:ok, _} = Projects.BoardLinks.unlink(gone, t.board, by: :owner)

      assert {:ok, _} = Workers.start(Workers.owner(), "nt-1")
      assert %{repo: repo, project_id: nil} = worker!("nt-1")
      assert repo == t.board
    end

    @tag spec: "ontic.workers.linked_board_repo"
    test "a project's own repo stays the repo of its board when another project shows it", t do
      own = project!(t, "notes")
      link!(project!(t, "app"), t.board)

      assert {:ok, _} = Workers.start(Workers.owner(), "nt-1")
      assert %{repo: repo, project_id: id} = worker!("nt-1")
      assert {repo, id} == {t.board, own.id}
    end

    @tag spec: "ontic.workers.linked_board_repo"
    test "with several repos the caller's project decides, and else the answer names them", t do
      app = project!(t, "app")
      site = project!(t, "site")
      Enum.each([app, site], &link!(&1, t.board))

      assert {:error, why} = Workers.start(Workers.owner(), "nt-1")

      for project <- [app, site],
          do: assert(why =~ "#{project.name} (#{project.slug}) in #{project.workdir}")

      assert calls(t.log, "git") == []
      refute Repo.get_by(Worker, ticket_ref: "nt-1")

      assert {:ok, _} = Workers.start(Workers.owner(site), "nt-1")
      assert worker!("nt-1").repo == site.workdir
    end

    @tag spec: "ontic.workers.linked_board_repo"
    test "a retry stays in the repo that has the worktree", t do
      assert {:ok, %{session_id: first}} = Workers.start(Workers.owner(), "nt-1")
      {pid, ref} = monitor!(first)
      assert {:ok, _} = Workers.stop(Workers.owner(), "nt-1")
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      Enum.each(["app", "site"], &link!(project!(t, &1), t.board))

      assert {:ok, %{session_id: id}} = Workers.retry(Workers.owner(), "nt-1")
      assert worker!("nt-1").repo == t.board
      assert Repo.get!(Session, id).cwd == Path.join(t.root, "notes-nt-1")
    end
  end
end
