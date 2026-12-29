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

  @tag spec: "ontic.runtime.session.req.leftovers_dry_run"
  test "idle skips the port processes of an Erlang tool server, and cleanup still finds them" do
    procs = %{
      10 => %{ppid: 1, pgid: 10, command: "agy"},
      11 => %{ppid: 10, pgid: 10, command: "beam.smp"},
      12 => %{ppid: 11, pgid: 12, command: "erl_child_setup"},
      13 => %{ppid: 12, pgid: 13, command: "/opt/erts/bin/inet_gethost"},
      14 => %{ppid: 13, pgid: 13, command: "/opt/erts/bin/inet_gethost"},
      15 => %{ppid: 12, pgid: 15, command: "npm"}
    }

    scan = %{group: 10, self_pid: 3, session_id: "s", envs: %{10 => "s"}, by_cwd: MapSet.new()}

    assert Reaper.select(procs, scan) == [15]
    assert Reaper.select(procs, %{scan | group: nil}) == [10, 11, 12, 13, 14, 15]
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

  # A fake /proc of {pid, parent, group, cgroup, cwd, environment, name}, with
  # Ontic itself in the cgroup /ontic.service.
  defp proc!(processes) do
    root = Ontic.TestTmp.dir!("proc")
    File.mkdir!(Path.join(root, "self"))
    File.write!(Path.join(root, "self/cgroup"), "0::/ontic.service\n")

    for {pid, parent, group, cgroup, dir, env, name} <- processes do
      base = Path.join(root, to_string(pid))
      File.mkdir!(base)
      zeros = String.duplicate("0 ", 14)
      File.write!(Path.join(base, "stat"), "#{pid} (#{name}) S #{parent} #{group} 0 0 #{zeros}42")

      File.write!(Path.join(base, "environ"), env)

      File.write!(Path.join(base, "cgroup"), "0::#{cgroup}\n")
      File.ln_s!(dir, Path.join(base, "cwd"))
    end

    root
  end

  defp pids(found), do: Enum.map(found, & &1.pid)

  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "an orphan the user's systemd took over matches by folder, and a service or a child does not" do
    managed = Ontic.Paths.workdir("adopted")

    root =
      proc!([
        {820_001, 1, 820_001, "/init.scope", "/", "", "systemd"},
        {820_002, 820_001, 820_002, "/ontic.service", managed, "", "sleep"},
        {820_003, 820_002, 820_002, "/ontic.service", "/", "", "sleep"},
        # A service of its own in the same folder, and Ontic itself with a child there.
        {820_004, 820_001, 820_004, "/other.service", managed, "", "sleep"},
        {820_005, 820_001, 820_005, "/ontic.service", "/", "", "beam.smp"},
        {820_006, 820_005, 820_006, "/ontic.service", managed, "", "sleep"},
        {820_007, 820_001, 820_007, "/ontic.service", managed <> "-other", "", "sleep"},
        # From a login of the owner, and from a routine's command.
        {820_008, 1, 820_008, "/session-4.scope", managed, "", "sleep"},
        {820_009, 820_001, 820_009, "/ontic.service", managed, "ONTIC_RUN_ID=r", "sleep"}
      ])

    assert pids(Reaper.linux_leftovers(root, "s", managed, nil)) == [820_002, 820_003]
  end

  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "an orphan stays when another session works in the folder or its group holds a stranger" do
    shared = Ontic.Paths.workdir("shared-folder")
    mine = Ontic.Paths.workdir("own-folder")

    root =
      proc!([
        {830_001, 1, 830_001, "/ontic.service", shared, "", "sleep"},
        {830_002, 1, 830_002, "/ontic.service", Path.join(shared, "deep"), "ONTIC_SESSION=other",
         "claude"},
        {830_003, 1, 830_003, "/ontic.service", shared, "ONTIC_SESSION=s", "python3"},
        # What a routine's command left in the background, beside its runner.
        {830_004, 1, 830_005, "/ontic.service", mine, "", "sleep"},
        {830_005, 1, 830_005, "/ontic.service", "/", "", "bash"},
        {830_006, 1, 830_006, "/ontic.service", mine, "", "sleep"}
      ])

    assert pids(Reaper.linux_leftovers(root, "s", shared, nil)) == [830_003]
    assert pids(Reaper.linux_leftovers(root, "s", mine, nil)) == [830_003, 830_006]
  end

  @tag spec: "ontic.runtime.session.req.hang_timer"
  test "a session works on what it started in this turn, on Linux and on macOS" do
    # Up for 10,000 s. The turn began 100 s ago.
    since = DateTime.add(DateTime.utc_now(), -100)

    # {pid, parent, state, age in seconds, environment, name}
    all = [
      {840_001, 1, "S", 900, "ONTIC_SESSION=s", "claude"},
      {840_002, 840_001, "S", 899, "", "mcp-server"},
      {840_003, 840_001, "S", 50, "", "zsh"},
      {840_004, 840_003, "R", 49, "", "mix"},
      {840_005, 840_001, "Z", 40, "", "git"},
      {840_006, 840_001, "S", 30, "ONTIC_SESSION=other", "codex"},
      {840_007, 1, "S", 20, "ONTIC_SESSION=s", "k6"},
      {840_008, 1, "S", 20, "", "stranger"}
    ]

    root = Ontic.TestTmp.dir!("proc")
    File.mkdir!(Path.join(root, "self"))
    File.write!(Path.join(root, "uptime"), "10000.50 9000.00\n")

    for {pid, parent, state, age, env, name} <- all do
      base = Path.join(root, to_string(pid))
      File.mkdir!(base)
      start = (10_000 - age) * 100
      zeros = String.duplicate("0 ", 14)

      File.write!(
        Path.join(base, "stat"),
        "#{pid} (#{name}) #{state} #{parent} #{pid} 0 0 #{zeros}#{start}"
      )

      File.write!(Path.join(base, "environ"), env)
    end

    Ontic.TestEnv.put(Reaper, proc_root: root)
    assert Reaper.working("s", 840_001, since) == {:ok, ["k6", "mix", "zsh"]}
    assert Reaper.working("s", 840_001, DateTime.add(since, 90)) == {:ok, []}
    File.rm!(Path.join(root, "uptime"))
    assert Reaper.working("s", 840_001, since) == :error

    assert Enum.map(["00:49", "15:00", "01:00:01", "2-03:04:05"], &Reaper.elapsed/1) ==
             [49, 900, 3601, 183_845]
  end

  # Recorded on macOS 27.3: the seconds each program had run, and its line of ps.
  @recorded [
    {1.146, "511   501 S    00:01 /bin/sleep"},
    {2.382, "512   501 S    00:03 /bin/sleep"},
    {3.617, "513   501 S    00:03 /bin/sleep"},
    {1.480, "514   501 S    00:02 /bin/sleep"},
    {2.713, "515   501 S    00:03 /bin/sleep"},
    {3.958, "516   501 S    00:04 /bin/sleep"},
    {1.816, "517   501 S    00:01 /bin/sleep"},
    {3.041, "518   501 S    00:03 /bin/sleep"}
  ]

  @tag spec: "ontic.runtime.session.req.hang_timer"
  test "on macOS a command counts from the moment its turn began, whatever second ps shows" do
    dir = Ontic.TestTmp.dir!("ps")
    ps = Path.join(dir, "ps")
    Ontic.TestEnv.put(Reaper, ps_bin: ps)

    for {ran, line} <- @recorded do
      File.write!(ps, """
      #!/bin/sh
      case "$*" in *etime*) cat <<'END'
        501     1 S    15:00 claude
        502   501 S    14:58 mcp-server
        #{line}
      END
      esac
      """)

      File.chmod!(ps, 0o755)
      since = DateTime.add(DateTime.utc_now(), -round(ran * 1000), :millisecond)
      assert {line, Reaper.working("s", 501, since)} == {line, {:ok, ["sleep"]}}
    end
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
  test "a harness that runs from an app has its children found, and no other app below it or program of the owner" do
    state = Ontic.Paths.workdir("harness-in-app")
    File.mkdir_p!(state)
    tool = "/Applications/Tool.app/Contents/MacOS/tool"

    # {pid, parent, group, command}
    procs =
      Map.new(
        [
          {600, 1, 600, tool},
          {601, 600, 601, "/bin/zsh"},
          {602, 601, 601, "/bin/sleep"},
          # A desktop app the session opened.
          {610, 600, 610, "/Applications/Docker.app/Contents/MacOS/Docker"},
          {611, 610, 611, "/usr/local/bin/vpnkit-bridge"},
          # What the owner started: a program detached in the session's folder, and the same app.
          {620, 1, 620, "/usr/bin/python3"},
          {630, 1, 630, tool},
          {631, 630, 631, "/bin/sleep"}
        ],
        fn {pid, ppid, pgid, command} ->
          {pid, %{ppid: ppid, pgid: pgid, uid: 501, command: command}}
        end
      )

    envs = Map.new([600, 610, 611], &{&1, "s"})
    scan = &pids(Reaper.scan_snapshot({&1, envs, [{620, state}]}, "s", state, &2, :claude))
    assert scan.(procs, 600) == [601, 602]

    # The harness ended, and its children have no parent. 601 was noted before.
    ended =
      procs |> Map.delete(600) |> put_in([601, :ppid], 1) |> put_in([610, :ppid], 1)

    assert Reaper.select(ended, %{
             session_id: "s",
             envs: Map.delete(envs, 600),
             by_cwd: MapSet.new([601]),
             group: nil,
             self_pid: 10
           }) == [601, 602]
  end

  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "in a checkout only the session's own programs match, and on Linux its orphans in Ontic's folders too" do
    checkout = Ontic.TestTmp.dir!("checkout-cwd")
    state = Ontic.Paths.workdir("managed-mac")
    File.mkdir_p!(state)

    procs =
      Map.new(500..502, &{&1, %{ppid: 1, pgid: &1, uid: 501, command: "/usr/bin/python3"}})

    # 500 and 501 name no session, and 502 names this one.
    dirs = [{500, checkout}, {501, state}]
    pids = &pids(Reaper.scan_snapshot({&1, %{502 => "s"}, dirs}, "s", &2, nil, :claude))

    linux = Map.new(procs, fn {pid, proc} -> {pid, Map.put(proc, :start, 42)} end)
    assert pids.(linux, checkout) == [502]
    assert pids.(linux, state) == [501, 502]

    # On macOS 501 may be a program the owner started there and detached.
    assert pids.(procs, checkout) == [502]
    assert pids.(procs, state) == [502]
  end

  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "a hidden child noted under the harness ends in a checkout, and a stranger there lives" do
    checkout = Ontic.TestTmp.dir!("hidden-child")
    [harness, child, stranger] = hidden_child!(checkout)

    below = Reaper.below("s", harness)
    assert Map.keys(below) == [child]
    kill!([harness])

    # Its parent is gone, so without the note nothing finds it.
    assert Reaper.reap("s", checkout) == []

    # The same pid of another process.
    reused =
      Map.new(below, fn {pid, p} -> {pid, %{p | command: "x"} |> Map.replace(:start, 0)} end)

    assert Reaper.reap("s", checkout, reused) == []
    assert alive?(child)

    ExUnit.CaptureLog.capture_log(fn ->
      assert [%{pid: ^child}] = Reaper.reap("s", checkout, below)
    end)

    assert gone?(child)
    assert alive?(stranger)
  end

  # A harness, a child in a session of its own that names no session, and a program
  # that somebody else runs in the same folder.
  defp hidden_child!(dir) do
    start = """
    import subprocess, sys, time
    child = subprocess.Popen(["/bin/sleep", "300"], env={}, start_new_session=True)
    print(child.pid, flush=True)
    time.sleep(300)
    """

    python = System.find_executable("python3")
    options = [:binary, line: 100, args: ["-c", start], cd: dir]
    port = Port.open({:spawn_executable, python}, options)
    {:os_pid, harness} = Port.info(port, :os_pid)
    assert_receive {^port, {:data, {:eol, child}}}, 10_000

    other = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["300"], cd: dir])
    {:os_pid, stranger} = Port.info(other, :os_pid)

    pids = [harness, String.to_integer(child), stranger]
    on_exit(fn -> kill!(pids) end)
    pids
  end

  defp kill!(pids),
    do: System.cmd("kill", ["-9" | Enum.map(pids, &to_string/1)], stderr_to_stdout: true)

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))

  defp gone?(pid), do: Ontic.RuntimeCase.eventually(fn -> not alive?(pid) end)
end
