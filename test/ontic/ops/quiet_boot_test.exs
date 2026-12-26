Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Ops.QuietBootTest do
  # What a page could still start in a quiet boot (Ontic.Application.quiet?/0).
  use Ontic.DataCase, async: true

  @moduletag :ops
  @moduletag spec: "ontic.platform.quiet_boot"

  import Ontic.WorkersHelpers

  alias Ontic.Ops.Cmd
  alias Ontic.Sessions.Session
  alias Ontic.{Workers, Worktrees}

  setup do: Ontic.TestEnv.put(:start_background, :quiet)

  test "no session, model run or tunnel starts" do
    before = Repo.aggregate(Session, :count)
    agent = Repo.get_by!(Ontic.Agents.Agent, slug: "triage-pm")
    assert {:error, :quiet} = Ontic.Runtime.start_session(agent)
    assert Repo.aggregate(Session, :count) == before

    assert {:error, "Ontic runs quiet" <> _} =
             Ontic.House.Runner.exec(["/usr/bin/true"], "", "/", [])

    assert {:error, :offline, "Ontic runs quiet" <> _} =
             Ontic.Fleet.Transport.SshTunnel.open(%{name: "annex"}, 1)
  end

  test "only commands that read this machine run" do
    dir = Ontic.TestTmp.dir!("quiet-cmd")
    ran = Path.join(dir, "ran")

    for name <- ["git", "sqlite3"] do
      path = Path.join(dir, name)
      File.write!(path, "#!/bin/sh\necho #{name} >> #{ran}\n")
      File.chmod!(path, 0o755)
    end

    git = Path.join(dir, "git")
    deadline = System.monotonic_time(:millisecond) + 5_000
    assert {:error, :quiet} = Cmd.run_leaf(git, [], [])
    assert {:error, :quiet} = Cmd.run_group(git, [], [])
    assert {:error, :quiet} = Cmd.run_guarded(git, [], deadline, [])
    refute File.exists?(ran)

    assert {:ok, {"", 0}} = Cmd.run_leaf(Path.join(dir, "sqlite3"), [], [])
    assert File.read!(ran) == "sqlite3\n"
  end

  test "a worker start changes no row and runs no git, and a queued worker keeps its place" do
    %{boards: %{"app" => repo}, log: log, root: root} =
      boards!(%{"app" => [project: "triage", tickets: ["bw-1", "bw-2", "bw-3"]]})

    at = DateTime.utc_now()

    for {ref, status, queued_at} <- [{"bw-1", :queued, at}, {"bw-2", :failed, nil}] do
      insert_worker!(%{
        ticket_ref: ref,
        title: ref,
        status: status,
        queued_at: queued_at,
        mode: :prompt,
        domain: :work,
        repo: repo
      })
    end

    before = [worker!("bw-1"), worker!("bw-2")]
    owner = Workers.owner()

    for refused <- [
          Workers.start_now(:owner, "bw-1"),
          Workers.start_now(:owner, "bw-2"),
          Workers.retry(owner, "bw-2", stuck: true),
          Workers.start(owner, "bw-3"),
          Workers.start_brief(owner, "Read the logs", repo: repo)
        ] do
      assert {:error, "Ontic runs quiet" <> _} = refused
    end

    assert Workers.promote() == :ok
    assert [worker!("bw-1"), worker!("bw-2")] == before
    assert Repo.aggregate(Workers.Worker, :count) == 2

    # What the pages of a worktree call.
    assert {:error, message, _} = Worktrees.create(repo, "bw-1", root)
    assert message =~ "Ontic runs quiet"
    assert Worktrees.Status.read(repo) == :unknown
    assert calls(log) == []
  end

  test "an approved draft is refused before it is claimed, so a later boot can still send it" do
    hold = %Ontic.Holds.Hold{kind: :draft, backend: "slack", payload: %{}}
    assert {:error, "Ontic runs quiet" <> _} = Ontic.Holds.Delivery.approve(hold, :owner)
  end
end
