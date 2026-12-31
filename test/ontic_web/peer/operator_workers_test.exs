Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.Peer.OperatorWorkersTest do
  # The owner's worker actions sent from another of their machines (FC3b), on
  # the fake harness and the fake git: only the operator key may send one,
  # each runs through Ontic.Workers as the owner on the sending machine, and a
  # start goes through this machine's start_session/2 and domain rule.
  use Ontic.RuntimeCase, async: true

  @moduletag :workers

  import Ontic.WorkersHelpers
  import OnticWeb.ConnCase, only: [build_conn: 0]
  import Phoenix.ConnTest, only: [dispatch: 5, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias Ontic.{FakeHarness, FleetStub, Instances, Repo, Workers}
  alias Ontic.Ledger.Change
  alias Ontic.Repos.Catalog
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @actor %{kind: :owner, id: "peer:homebox"}

  setup do
    owner = self()
    on_exit(fn -> Catalog.reset_owner!(owner) end)
    FleetStub.use_stub!()
    FleetStub.write_key!("homebox", "operator-key")
    FleetStub.link!("homebox")
    FleetStub.write_key!("homebox", "work-key", :agent_work)
    FleetStub.write_key!("homebox", "personal-key", :agent_personal)
    t = boards!(%{"triage" => [project: "triage", tickets: ~w(bw-5t1 bw-ev4)]})
    {:ok, t: t}
  end

  defp post(key, action, params) do
    build_conn()
    |> put_req_header("x-ontic-peer", "homebox")
    |> put_req_header("authorization", "Bearer " <> key)
    |> dispatch(OnticWeb.AgentEndpoint, :post, "/peer/v1/operator/workers/" <> action, params)
  end

  defp actor_of(reason) do
    Repo.one!(
      from c in Change,
        where: c.reason == ^reason,
        select: %{kind: c.actor_kind, id: c.actor_id},
        limit: 1
    )
  end

  @tag spec: "ontic.workers.remote_operator"
  test "an agent's peer key gets 403 on every operator worker route and starts nothing" do
    for action <- ~w(start stop dismiss start_now retry), key <- ~w(work-key personal-key) do
      assert post(key, action, %{"ticket_ref" => "bw-5t1"}).status == 403
    end

    refute Workers.get("bw-5t1")
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.workers.admission"]
  test "a start that names no machine needs the switch here and never queues" do
    link = fn fields ->
      entry = %{"name" => "homebox", "ssh_target" => "me@homebox", "allowed_domains" => ["work"]}
      File.write!(Instances.peers_path(), Jason.encode!([Map.merge(entry, fields)]))
      File.chmod!(Instances.peers_path(), 0o600)
    end

    params = %{"ticket_ref" => "bw-5t1", "profile" => "work", "place" => "spread"}
    start = fn params -> post("operator-key", "start", params) end

    for fields <- [%{}, %{"spillover_here" => true, "may_start_here" => false}] do
      link.(fields)
      assert %{"admission" => "ineligible"} = start.(params) |> json_response(200)
    end

    link.(%{"spillover_here" => true})
    cap!(0)
    assert %{"admission" => "busy", "message" => _why} = start.(params) |> json_response(200)
    assert Workers.get("bw-5t1") == nil
    assert %{"error" => _why} = start.(%{params | "place" => "moon"}) |> json_response(422)

    cap!(4)
    params = Map.put(params, "start_id", Ecto.UUID.generate())
    assert %{"admission" => "accepted"} = start.(params) |> json_response(200)
    assert eventually(fn -> worker!("bw-5t1").status == :started end)
    assert %{"admission" => "existing"} = start.(params) |> json_response(200)

    # By name it needs no switch, and queues.
    link.(%{})
    cap!(0)

    assert %{"status" => "queued"} =
             start.(%{"ticket_ref" => "bw-ev4", "profile" => "work"}) |> json_response(200)
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.workers.effort"]
  test "a start of the owner on another machine takes an effort, checked here" do
    params = %{"ticket_ref" => "bw-5t1", "harness" => "claude", "profile" => "work"}
    start = &post("operator-key", "start", Map.put(params, "effort", &1))
    assert %{"error" => why} = start.("ultra") |> json_response(422)
    assert why =~ "has no effort level ultra. It takes low, "
    assert Workers.get("bw-5t1") == nil

    assert %{"session_id" => id, "effort" => "high"} = start.("high") |> json_response(200)
    assert Repo.get!(Session, id).effort == :high
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.ontology.req.runtime_impact"]
  test "a project's rules refuse a start from a linked machine as they refuse one here", %{
    seeded: s
  } do
    rule = &Ontic.Ontology.capture_agreement(:owner, s.triage, Ecto.UUID.generate(), &1, %{})
    {:ok, _} = rule.("deny model claude/sonnet")
    {:ok, _} = rule.("deny profile claude/work")
    {:ok, _} = rule.("protect:lib")

    for {pick, kind} <- [
          {%{"profile" => "k3", "model" => "sonnet"}, "model"},
          {%{"profile" => "work"}, "profile"}
        ] do
      why = "A project agreement prohibits this #{kind}."
      params = Map.merge(%{"ticket_ref" => "bw-5t1", "harness" => "claude"}, pick)
      assert post("operator-key", "start", params) |> json_response(422) == %{"error" => why}

      here = [harness: :claude, profile: pick["profile"], model: pick["model"]]
      assert Workers.start(Workers.owner(), "bw-5t1", here) == {:error, why}
    end

    assert Workers.get("bw-5t1") == nil

    # A protected path only warns, here and from there.
    params = %{"ticket_ref" => "bw-5t1", "harness" => "claude", "profile" => "k3"}
    params = Map.put(params, "start_id", Ecto.UUID.generate())
    assert %{"session_id" => id} = post("operator-key", "start", params) |> json_response(200)

    row = fn ->
      snapshot = OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, :all)
      workers = snapshot |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("workers")
      Enum.find(workers, &(&1["session_id"] == id))
    end

    assert eventually(fn -> row.()["state"] == "idle" end)
    refute Map.has_key?(row.(), "changed_protected")
    refute Map.has_key?(hd(Workers.status("bw-5t1")), :changed_protected)

    receipt = fn refs ->
      Repo.insert!(%Ontic.Workers.TruthCheck{
        session_id: id,
        agent_id: Repo.get!(Session, id).agent_id,
        worktree: "/tmp/x",
        base: "a",
        tree: "b",
        patch_digest: "c",
        rule_version: "d",
        refs: refs,
        mode: :warn,
        published_at: DateTime.utc_now()
      })
    end

    receipt.([])
    refute Map.has_key?(row.(), "changed_protected")
    receipt.(["f-1"])
    assert row.()["changed_protected"]
    assert hd(Workers.status("bw-5t1")).changed_protected
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.access.req.one_domain_link"]
  test "a link with one domain starts only a ticket of that domain's boards" do
    boards!(%{
      "triage" => [project: "triage", tickets: ~w(bw-5t1)],
      "garden" => [domain: :personal, tickets: ~w(bw-5t1 bw-quill)]
    })

    entry = %{"name" => "homebox", "ssh_target" => "me@homebox", "allowed_domains" => ["work"]}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
    cap!(0)

    answer = post("operator-key", "start", %{"ticket_ref" => "bw-quill", "profile" => "work"})
    assert %{"error" => why} = json_response(answer, 403)
    refute why =~ "quill"
    assert Workers.get("bw-quill") == nil

    # The other board has a ticket of the same name, and the answer does not say so.
    answer = post("operator-key", "start", %{"ticket_ref" => "bw-5t1", "profile" => "work"})
    assert %{"ticket" => "bw-5t1", "status" => "queued"} = json_response(answer, 200)
    assert Workers.get("bw-5t1").board =~ "triage"
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.workers.start_runs_worker"]
  test "the operator key starts a ticket's worker through start_session/2 as the owner on that machine, and stops it",
       %{log: log} do
    answer =
      post("operator-key", "start", %{"ticket_ref" => "bw-5t1", "profile" => "work"})
      |> json_response(200)

    assert %{"ticket" => "bw-5t1", "session_id" => id} = answer

    assert %Session{kind: :worker, ticket_ref: "bw-5t1", parent_session_id: nil} =
             Repo.get!(Session, id)

    assert eventually(fn -> FakeHarness.starts(log) != [] end)
    assert actor_of("Started a worker on bw-5t1") == @actor

    assert %{"status" => "ended"} =
             post("operator-key", "stop", %{"ticket_ref" => "bw-5t1"}) |> json_response(200)

    assert actor_of("Stopped the worker on bw-5t1") == @actor
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.workers.stop"]
  test "dismiss from another machine leaves a worker that runs or waits in the queue again, and clears an ended one" do
    start = %{"ticket_ref" => "bw-5t1", "profile" => "work"}
    %{"session_id" => id} = post("operator-key", "start", start) |> json_response(200)
    dismiss = fn ref -> post("operator-key", "dismiss", %{"ticket_ref" => ref}) end

    assert %{"error" => text} = dismiss.("bw-5t1") |> json_response(422)
    assert text =~ "running or queued again"
    assert Repo.get!(Session, id).status != :ended
    refute Workers.get("bw-5t1").stopped_at

    insert_worker!(%{
      ticket_ref: "bw-ev4",
      title: "Waits its turn",
      repo: "/tmp/triage",
      worktree: "/tmp/triage-bw-ev4",
      domain: :work,
      status: :queued
    })

    assert dismiss.("bw-ev4").status == 422
    assert Workers.get("bw-ev4").status == :queued

    :ok = Ontic.Runtime.end_session(id)
    assert eventually(fn -> Repo.get!(Session, id).status == :ended end)
    assert %{"status" => "dismissed"} = dismiss.("bw-5t1") |> json_response(200)
    assert Workers.get("bw-5t1").stopped_at
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.web.shell.req.row_triage"]
  test "a Retry runs a worker only while it is stuck on the session the button was drawn for",
       %{log: log} do
    start = %{"ticket_ref" => "bw-5t1", "profile" => "work"}
    %{"session_id" => first} = post("operator-key", "start", start) |> json_response(200)
    assert eventually(fn -> length(FakeHarness.starts(log)) == 1 end)
    crash!(first)

    retry = fn session ->
      post("operator-key", "retry", Map.merge(start, %{"session_id" => session}))
    end

    here = fn session -> OnticWeb.RailTriage.run(:retry, "bw-5t1", nil, session) end

    assert %{"session_id" => second} = retry.(first) |> json_response(200)
    assert second != first
    assert eventually(fn -> length(FakeHarness.starts(log)) == 2 end)

    # It runs again, then crashes again: the first crash's button is stale.
    assert retry.(first).status == 422
    crash!(second)
    assert retry.(first).status == 422
    assert {:error, "bw-5t1 is not stuck any more" <> _} = here.(first)

    # Dismissed on another page: no button runs it, named session or not.
    {:ok, _} = Workers.dismiss(Workers.owner(), "bw-5t1")
    assert %{"error" => text} = retry.(second) |> json_response(422)
    assert text =~ "not stuck any more"
    assert retry.(nil).status == 422
    assert {:error, _} = here.(second)
    assert {:error, _} = here.(nil)
    assert Workers.get("bw-5t1").stopped_at
    assert length(FakeHarness.starts(log)) == 2
  end

  defp crash!(id) do
    _ = Ontic.Runtime.end_session(id)
    assert eventually(fn -> Repo.get!(Session, id).status == :ended end)
    assert eventually(fn -> Ontic.Runtime.whereis(id) == nil end)
    Repo.update!(Ecto.Changeset.change(Repo.get!(Session, id), end_reason: :crashed))
  end

  @tag spec: [
         "ontic.workers.remote_operator",
         "ontic.workers.cross_host_duplicate",
         "ontic.access.req.peer_read_api"
       ]
  test "a same-history fork cannot use the previewed origin before catalog refresh", %{t: t} do
    cap!(0)
    board = t.boards["triage"]
    config = Path.join(board, ".git/config")

    File.write!(config, ~s([remote "origin"]\nurl = git@github.com:Team/Original.git\n), [:append])

    :ok = Catalog.put_for_test(%{repo_key: "team/original", path: board})
    key = Ontic.Bw.Identity.peer_key(board)
    assert is_binary(key)

    File.rename!(board, board <> "-original")
    File.cp_r!(board <> "-original", board)
    File.write!(config, String.replace(File.read!(config), "Team/Original", "Team/Fork"))
    assert %{repo_key: "team/original"} = Catalog.by_path(board)
    params = %{"ticket_ref" => "bw-5t1", "board" => board, "board_key" => key}

    assert %{"error" => "The selected board has changed" <> _} =
             post("operator-key", "start", params) |> json_response(422)

    refute Repo.exists?(Ontic.Bw.Identity)
    refute Repo.exists?(Ontic.Bw.TicketKey)
    refute Repo.exists?(Worker)

    fresh = Ontic.Bw.Identity.peer_key(board)

    assert %{"status" => "queued", "ticket" => handle} =
             post("operator-key", "start", %{params | "board_key" => fresh}) |> json_response(200)

    assert post("operator-key", "start", params).status == 422
    assert Repo.aggregate(Worker, :count) == 1
    snapshot = OnticWeb.Peer.ReadController.build_snapshot()
    assert %{"board_key" => ^fresh} = Enum.find(snapshot["workers"], &(&1["ref"] == handle))
    assert Workers.local_ticket_active?("bw-5t1", fresh)
    refute Workers.local_ticket_active?("bw-5t1", key)
    FleetStub.peer!("annex", %{status: :online, snapshot: snapshot})
    assert Ontic.Fleet.Remote.live_worker("bw-5t1", board_key: fresh)
    refute Ontic.Fleet.Remote.live_worker("bw-5t1", board_key: key)
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.workers.configured_boards_only"]
  test "unsafe Git metadata stops keyed and bare starts before any ticket or registry command", %{
    t: t
  } do
    board = t.boards["triage"]
    key = Ontic.Bw.Identity.peer_key(board)
    assert is_binary(key)
    dot = Path.join(board, ".git")
    File.rename!(dot, dot <> "-saved")
    File.ln_s!(dot <> "-saved", dot)
    assert_unsafe_starts(t, board, key)
  end

  defp assert_unsafe_starts(t, board, key) do
    clear!(t.log)

    for ref <- ~w(bw-5t1 bw-missing),
        selection <- [%{}, %{"board" => board, "board_key" => key}] do
      assert %{"error" => "Could not check every board" <> _} =
               post("operator-key", "start", Map.put(selection, "ticket_ref", ref))
               |> json_response(422)

      assert calls(t.log, "bw") == []
    end

    refute Repo.exists?(Ontic.Bw.Identity)
    refute Repo.exists?(Ontic.Bw.TicketKey)
    refute Repo.exists?(Worker)
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.worktrees.board_identity"]
  test "Start now rejects a queued worker whose commondir became a symlink without creating a worktree",
       %{t: t} do
    cap!(0)
    board = t.boards["triage"]

    assert %{"status" => "queued", "ticket" => handle} =
             post("operator-key", "start", %{"ticket_ref" => "bw-5t1", "profile" => "work"})
             |> json_response(200)

    target = Path.join(t.root, "commondir-target")
    File.write!(target, ".\n")
    File.ln_s!(target, Path.join(board, ".git/commondir"))
    clear!(t.log)

    assert %{"error" => "The configured board no longer matches" <> _} =
             post("operator-key", "start_now", %{"ticket_ref" => handle}) |> json_response(422)

    assert %{status: :failed, worktree: nil} = worker!(handle)
    assert calls(t.log, "git") == []
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.domains.req.remote_operator_launch"]
  test "on a work-only machine the owner starts a worker on a personal login too",
       %{log: log} do
    Ontic.TestEnv.put(Instances.Config,
      id: Ecto.UUID.generate(),
      domains: [:work],
      seed_set: :work
    )

    assert %{"profile" => "personal"} =
             post("operator-key", "start", %{"ticket_ref" => "bw-5t1", "profile" => "personal"})
             |> json_response(200)

    assert eventually(fn -> FakeHarness.starts(log) != [] end)
  end
end
