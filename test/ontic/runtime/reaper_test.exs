defmodule Ontic.Runtime.ReaperTest do
  # The reaper's parsing of lsof and its walk of the cwd's symlinks, on
  # input that does not need a live process.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.Runtime.Reaper

  setup do: Ontic.TestEnv.mark_async()

  @tag spec: "ontic.runtime.session.req.leftovers_dry_run"
  test "idle excludes only the direct code mode host and cleanup still finds it" do
    procs = %{
      10 => %{ppid: 1, pgid: 10, command: "codex"},
      11 => %{ppid: 10, pgid: 11, command: "codex-code-mode-host"},
      12 => %{ppid: 11, pgid: 12, command: "codex-code-mode-host"},
      13 => %{ppid: 10, pgid: 13, command: "codex-code-mode-host-worker"}
    }

    scan = %{
      harness: :codex,
      group: 10,
      self_pid: 3,
      session_id: "s",
      envs: %{10 => "s"},
      by_cwd: MapSet.new()
    }

    assert Reaper.select(procs, scan) == [12, 13]
    assert Reaper.select(procs, %{scan | harness: :claude}) == [11, 12, 13]
    assert Reaper.select(procs, %{scan | group: nil}) == [10, 11, 12, 13]
  end

  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "lsof output with noise keeps only the pid and cwd pairs it can read" do
    # macOS lsof puts an fcwd line between each p line and its n line.
    out = """
    p123
    fcwd
    n/tmp/work
    lsof: WARNING: can't stat() nfs file system /Volumes/x
    pnot-a-pid
    fcwd
    n/tmp/ignored
    p456
    fcwd
    n/tmp/other
    p789
    n/tmp/bare
    """

    assert Enum.sort(Reaper.parse_lsof(out)) == [
             {123, "/tmp/work"},
             {456, "/tmp/other"},
             {789, "/tmp/bare"}
           ]

    assert Reaper.parse_lsof("") == []
  end

  @tag spec: "ontic.platform.linux_host"
  test "proc matches exact session entries and managed orphans, leaving terminals and foreign trees alone" do
    root = Ontic.TestTmp.dir!("proc")
    File.mkdir!(Path.join(root, "self"))
    managed = Ontic.Paths.workdir("managed")
    checkout = Path.join(root, "checkout")
    chief = Path.join(Ontic.Paths.state_dir(), "chief")

    for {pid, parent, group, tty, dir, env} <- [
          {810_001, 1, 810_001, 0, checkout, "OTHER=x\0ONTIC_SESSION=s\0"},
          {810_002, 810_001, 810_002, 0, checkout, ""},
          {810_003, 810_002, 810_002, 0, checkout, "ONTIC_SESSION=other"},
          {810_004, 1, 810_004, 0, managed, ""},
          {810_005, 1, 810_005, 1, managed, ""},
          {810_006, 1, 810_006, 0, checkout, "OTHER=ONTIC_SESSION=s"},
          {810_007, 1, 810_007, 0, managed, nil},
          {810_008, 1, 810_008, 0, managed <> "-other", ""},
          {810_009, 1, 810_009, 0, chief, ""}
        ] do
      base = Path.join(root, to_string(pid))
      File.mkdir!(base)

      File.write!(
        Path.join(base, "stat"),
        "#{pid} (a ) name) S #{parent} #{group} 0 #{tty} " <> String.duplicate("0 ", 14) <> "42"
      )

      if env, do: File.write!(Path.join(base, "environ"), env)
      File.ln_s!(dir, Path.join(base, "cwd"))
    end

    {processes, sessions, _} = Reaper.Proc.snapshot(root, true)
    assert [%{pid: 810_009}] = Reaper.linux_leftovers(root, "other-id", chief, nil)
    assert processes[810_001].command == "a ) name"
    assert processes[810_001].start == 42
    assert sessions[810_001] == "s"

    assert Enum.map(Reaper.linux_leftovers(root, "s", managed, 810_001), & &1.pid) == [
             810_002,
             810_004
           ]

    assert Enum.map(Reaper.linux_leftovers(root, "s", checkout, nil), & &1.pid) == [
             810_001,
             810_002
           ]
  end

  test "F5 never selects macOS .app bundles or their descendants even with leaked ONTIC_SESSION" do
    procs = %{
      5 => %{
        ppid: 1,
        pgid: 5,
        uid: 501,
        command: "/Applications/OnticServer.app/Contents/MacOS/ontic-server"
      },
      10 => %{ppid: 5, pgid: 10, uid: 501, command: "/usr/bin/beam.smp"},
      100 => %{
        ppid: 1,
        pgid: 100,
        uid: 501,
        command: "/Applications/Docker.app/Contents/MacOS/Docker"
      },
      101 => %{
        ppid: 100,
        pgid: 100,
        uid: 501,
        command: "/Applications/Docker.app/Contents/MacOS/com.docker.backend"
      },
      102 => %{
        ppid: 101,
        pgid: 102,
        uid: 501,
        command: "/usr/local/bin/vpnkit-bridge"
      },
      200 => %{ppid: 10, pgid: 200, uid: 501, command: "/bin/sleep"},
      201 => %{
        ppid: 1,
        pgid: 201,
        uid: 501,
        command:
          "/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
      }
    }

    envs = %{100 => "sess-1", 101 => "sess-1", 102 => "sess-1", 200 => "sess-1", 201 => "sess-1"}

    assert Reaper.select(procs, %{
             session_id: "sess-1",
             envs: envs,
             by_cwd: MapSet.new([100, 101, 102, 200, 201]),
             group: nil,
             harness: :claude,
             self_pid: 10
           }) == [200, 201]
  end

  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "macOS enforces managed_cwd and registered Ontic worktrees, sparing unrelated orphans in user repo cwds" do
    user_repo = Ontic.TestTmp.dir!("user-repo-cwd")
    managed_wt = Ontic.TestTmp.dir!("ontic-registered-wt")
    managed_state = Ontic.Paths.workdir("managed-mac")
    File.mkdir_p!(managed_state)

    Ontic.TestEnv.put(Reaper, managed_worktrees: [managed_wt])

    refute Reaper.managed_cwd?(user_repo)
    assert Reaper.managed_cwd?(managed_wt)
    assert Reaper.managed_cwd?(managed_state)

    procs = %{
      500 => %{ppid: 1, pgid: 500, uid: 501, command: "/usr/local/bin/elixir-ls"},
      501 => %{ppid: 1, pgid: 501, uid: 501, command: "/bin/sleep"},
      502 => %{ppid: 1, pgid: 502, uid: 501, command: "/usr/bin/python3"}
    }

    # 500 is an unrelated ppid==1 orphan in user_repo; 502 carries ONTIC_SESSION.
    snapshot = {procs, %{502 => "ext-sess"}, [{500, user_repo}, {501, managed_wt}]}

    # On macOS (:darwin), unmanaged user_repo ONLY matches by ONTIC_SESSION env (502),
    # NEVER reaping unrelated ppid==1 orphan 500 in the user's repo!
    assert Enum.map(
             Reaper.scan_snapshot(snapshot, "ext-sess", user_repo, nil, :claude, :darwin),
             & &1.pid
           ) ==
             [502]

    # Inside a registered Ontic worktree, macOS still reaps cwd orphans (501) plus env matches (502).
    assert Enum.map(
             Reaper.scan_snapshot(snapshot, "ext-sess", managed_wt, nil, :claude, :darwin),
             & &1.pid
           ) ==
             [501, 502]
  end
end
