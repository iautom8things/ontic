defmodule Ontic.Workers.LivePmE2ETest do
  # The PM starts two workers end to end (make e2e on homebox): a real
  # haiku PM through Runtime.start_session/2 and the installed claude behind
  # its agent shim, the owner's personal profile with warden's hooks, Ontic's
  # /mcp and /gate on a free loopback port, the real bw on a scratch board
  # in a temp repo with no remote, and the real git for the worktrees.
  # HOME is the tier's tmp HOME; the claude profile reads the real one.
  use Ontic.DataCase, async: false

  import Ontic.ToolsHelpers, only: [seed!: 0, put_env: 2, use_secrets: 1]

  alias Ontic.{Agents, Pending, Repo, Runtime, Workers}
  alias Ontic.Sessions.Session

  @moduletag e2e: true
  @moduletag timeout: 900_000

  @pm """
  You are a PM in a test. When the owner asks you to start workers, call
  workers.start once for each ticket they name, then call workers.status, then
  call ontology.report with one sentence per ticket that gives its ticket id,
  its state and its stage exactly as workers.status gave them. Then reply in a
  few words.
  """

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    seeded = seed!()
    home = Ontic.TestTripwire.real_home()
    {root, 0} = System.cmd("pwd", ["-P"], cd: Ontic.TestTmp.dir!("workers-e2e"))
    root = String.trim(root)
    tmpdir = Path.join(root, "tmp")
    File.mkdir_p!(tmpdir)

    scratch = Path.join(root, "scratch")
    File.mkdir_p!(scratch)

    run! = fn cmd, args ->
      {out, 0} = System.cmd(cmd, args, cd: scratch, stderr_to_stdout: true)
      String.trim(out)
    end

    run!.("git", ["init", "-q", "-b", "main"])
    run!.("git", ["config", "user.name", "Ontic e2e"])
    run!.("git", ["config", "user.email", "ontic-e2e@example.invalid"])
    File.write!(Path.join(scratch, "README.md"), "scratch\n")
    run!.("git", ["add", "-A"])
    run!.("git", ["commit", "-q", "-m", "one commit"])
    run!.("bw", ["init", "--prefix", "se"])
    one = run!.("bw", ["create", "Write hello.txt", "--silent"])
    two = run!.("bw", ["create", "Write bye.txt", "--silent"])

    registry = Ontic.TestTmp.dir!("e2e-registry")
    config = Path.join([registry, "claude-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(config))

    File.write!(
      config,
      Jason.encode!(%{
        "profiles" => %{
          "personal" => %{
            "config_dir" => Path.join(home, ".claude-personal"),
            "env" => %{"HOME" => home, "TMPDIR" => tmpdir}
          }
        }
      })
    )

    agent_server =
      start_supervised!(
        {Bandit, plug: OnticWeb.AgentEndpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: :agent
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(agent_server)

    put_env(Ontic.Runtime.Profiles, root: registry)
    put_env(Ontic.Harness, modules: %{})

    put_env(Ontic.Runtime.Launch,
      shim_dir: Ontic.TestHost.shim_dir(),
      agent_url: "http://127.0.0.1:#{port}"
    )

    put_env(Ontic.Bw, boards: [scratch])
    put_env(Ontic.Workers, boards: %{scratch => [project: "triage"]})

    worker = Agents.get("worker")
    {:ok, _} = Agents.update(:owner, worker, %{model: "haiku"}, worker.version)

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "workers-e2e-pm",
        name: "Workers E2E PM",
        kind: :chat,
        project_id: seeded.triage.id,
        harness: :claude,
        model: "haiku",
        profile: "personal",
        permission: :run_free,
        tools: ["workers.*", "ontology.report"],
        instructions: @pm
      })

    start_supervised!(Ontic.Workers.Supervisor)

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor) do
        DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
      end
    end)

    {:ok, pm: pm, scratch: scratch, tickets: [one, two]}
  end

  defp turn_end(id) do
    receive do
      {:session, ^id, {:event, %{event: {kind, _}}}} when kind in [:turn_done, :turn_failed] ->
        :ok

      {:session, ^id, {:status, :ended}} ->
        flunk("the PM's session ended mid-turn")

      {:session, ^id, _other} ->
        turn_end(id)
    after
      600_000 -> flunk("no turn end within 600 s")
    end
  end

  @tag spec: "ontic.workers.live_pm_starts_two"
  @tag spec: "ontic.workers.scenario.live_two_workers"
  test "a Claude PM starts workers on two tickets and reports their state", ctx do
    [one, two] = ctx.tickets
    {:ok, pm} = Runtime.start_session(ctx.pm, kind: :chat)
    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(pm))

    :ok =
      Runtime.send_message(
        pm,
        "e2e-1",
        "Start workers on #{one} and #{two}, then tell me their state."
      )

    turn_end(pm)

    workers =
      Repo.all(
        from s in Session,
          where: s.kind == :worker and s.ticket_ref in [^one, ^two],
          select: {s.ticket_ref, s.parent_session_id, s.cwd}
      )

    assert Enum.sort(workers) ==
             Enum.sort([
               {one, pm, ctx.scratch <> "-" <> one},
               {two, pm, ctx.scratch <> "-" <> two}
             ])

    {listed, 0} = System.cmd("git", ["worktree", "list", "--porcelain"], cd: ctx.scratch)
    assert listed =~ "worktree #{ctx.scratch}-#{one}"
    assert listed =~ "worktree #{ctx.scratch}-#{two}"

    assert [report] =
             Pending.list_open(DateTime.utc_now(), kind: :report)
             |> Enum.filter(&(&1.refs["session_id"] == pm))

    for ticket <- [one, two], do: assert(report.summary =~ ticket)
    assert report.summary =~ ~r/running|idle|starting|waiting/
    assert report.summary =~ ~r/started|working|checks/i

    # Claude emits no turn_started: each worker's track still moves on from
    # Started once its kickoff turn runs.
    for ticket <- [one, two] do
      assert Ontic.RuntimeCase.eventually(
               fn -> Workers.get(ticket).stage in [:working, :checks, :pr_open, :merged] end,
               60_000
             )
    end

    for ticket <- [one, two], do: Workers.stop(Workers.owner(), ticket)
  end
end
