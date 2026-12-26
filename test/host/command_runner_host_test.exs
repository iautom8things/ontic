defmodule Ontic.Host.CommandRunnerHostTest do
  # The runner of command routines with real processes (ontic.command_routines):
  # exit codes, the stop, the limit, the log, the environment, and a BEAM killed in
  # the middle of a run. Small numbers for the clock and the log keep each test at a
  # few seconds. Every rule of the shell text runs under sh and under dash.
  use ExUnit.Case, async: true

  alias Ontic.CommandRoutines.{Environment, Exec, Log, Run, Runner}
  alias Ontic.Runtime.Reaper

  @moduletag :host
  @moduletag timeout: 120_000

  @shells Enum.filter(~w(/bin/sh /bin/dash), &File.exists?/1)
  @quick [tick: 1, grace: 3, last: 1]

  setup do
    Ontic.TestEnv.mark_async()
    Ontic.TestEnv.put(:start_background, true)
    runner!([])
  end

  defp runner!(opts),
    do:
      Ontic.TestEnv.put(Ontic.CommandRoutines,
        exec: Exec,
        runner: Keyword.merge(@quick, opts)
      )

  defp run!(script, fields \\ []) do
    run =
      struct!(
        %Run{
          id: Ecto.UUID.generate(),
          name: "Nightly tests",
          trigger: "manual",
          script: script,
          folder: "/",
          time_limit_minutes: 240,
          started_at: DateTime.utc_now(),
          boot_id: Exec.boot_id()
        },
        fields
      )

    on_exit(fn ->
      with %{file: {:running, pid}} <- Exec.look(run),
           group when is_integer(group) and group > 1 <- Exec.group(pid),
           do: signal("KILL", "-#{group}")

      Exec.remove(run.id)
    end)

    run
  end

  defp launch(run), do: Exec.launch(run, Environment.build(run, dir(run), nil))

  defp launch!(script, fields \\ []) do
    run = run!(script, fields)
    {:ok, _group} = launch(run)
    run
  end

  # The folder is there and no runner is: a start that was refused at the last moment.
  defp prepared!(script) do
    run = run!(script)
    {:error, "Its environment is too large."} = Exec.launch(run, too_large())
    run
  end

  defp too_large, do: [{"LARGE", String.duplicate("x", 70_000)}]

  defp dir(run), do: Exec.dir(run.id, run.attempt)

  defp states(run),
    do: run |> dir() |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "state."))

  defp printed(run), do: Log.tail(run, 200).text

  # The run as the Keeper would save it once a runner has it.
  defp follow!(run) do
    pid =
      await(fn ->
        case Exec.look(run) do
          %{file: {:running, pid}, process: :alive} -> pid
          _not_yet -> nil
        end
      end)

    %{run | pid: pid, group_id: Exec.group(pid)}
  end

  defp ended!(run, look \\ &Exec.look/1) do
    await(fn ->
      case look.(run).file do
        {:ended, how, code, _at} -> {how, code}
        _open -> nil
      end
    end)
  end

  defp stop!(run) do
    :ok = Exec.ask_stop(follow!(run).pid)
    ended!(run)
  end

  # The pid a script printed as "child PID".
  defp child!(run) do
    await(fn ->
      with [_line, pid] <- Regex.run(~r/^child (\d+)$/m, printed(run)), do: String.to_integer(pid)
    end)
  end

  defp await(fun, tries \\ 600) do
    cond do
      found = fun.() ->
        found

      tries == 0 ->
        flunk("nothing came in 30 seconds")

      true ->
        Process.sleep(50)
        await(fun, tries - 1)
    end
  end

  defp alive?(pid), do: match?({_line, 0}, System.cmd("ps", ["-p", to_string(pid)]))

  defp members(group) do
    {out, 0} = System.cmd("ps", ["-A", "-o", "pid=,pgid="])
    group = to_string(group)
    for line <- String.split(out, "\n"), [pid, ^group] <- [String.split(line)], do: pid
  end

  defp signal(name, target),
    do: System.cmd("/bin/kill", ["-#{name}", "--", to_string(target)], stderr_to_stdout: true)

  # Runs a shell text in a session of its own, as agent CLIs do.
  defp own_session(text),
    do: ~s(/usr/bin/perl -MPOSIX -e 'POSIX::setsid\(\); exec "/bin/sh", "-c", shift' '#{text}')

  for shell <- @shells do
    describe "under #{shell}" do
      setup do
        runner!(shell: unquote(shell))
        %{shell: unquote(shell)}
      end

      @tag spec: "ontic.command_routines.req.runner"
      test "the exit code reaches the run, and the first line that fails ends it" do
        runs =
          for {script, code} <- [
                {"exit 0", 0},
                {"exit 5", 5},
                {"false\necho never", 1},
                {"no-such-program", 127},
                {"#!/usr/bin/env no-such-program\n", 127},
                {"kill -KILL $$; sleep 5", 137},
                {"kill -TERM $$; sleep 5", 143},
                # A script that signals its own group must not take the runner along.
                {"trap 'exit 9' TERM; kill 0; sleep 5", 9},
                {"trap '' TERM; kill 0; exit 5", 5}
              ],
              do: {launch!(script), script, code}

        for {run, script, code} <- runs do
          assert ended!(run) == {:exit, code}, script
          # What the runner's shell says about a command that was killed is no output.
          refute printed(run) =~ ~r/never|ontic-run|Killed|Terminated/, script
        end
      end

      @tag spec: "ontic.command_routines.req.runner"
      test "it runs in its folder, and one it can't enter ends with 126" do
        folder = Ontic.TestTmp.physical_dir!("commands é")
        run = launch!("pwd", folder: folder)
        assert ended!(run) == {:exit, 0}
        assert printed(run) == folder

        File.chmod!(folder, 0o000)
        assert "echo never" |> launch!(folder: folder) |> ended!() == {:exit, 126}
      end

      @tag spec: "ontic.command_routines.req.runner"
      test "stdin is empty, there is no terminal, and the umask is the system's" do
        run = launch!("wc -c | tr -d ' '; [ -t 0 ] || [ -t 1 ] || echo no terminal; umask")
        assert ended!(run) == {:exit, 0}
        {umask, 0} = System.shell("umask")
        assert printed(run) == "0\nno terminal\n#{String.trim(umask)}"

        for {file, mode} <- [{"", 0o700}, {"script", 0o700}, {"output.log", 0o600}] do
          assert Bitwise.band(File.stat!(Path.join(dir(run), file)).mode, 0o777) == mode
        end
      end

      @tag spec: "ontic.command_routines.req.runner"
      test "no variable of a routine is replaced by one of the runner's" do
        names = ~w(run dir g cwd limit path log why all n p x s c tick tree mark)
        run = launch!("/usr/bin/env", environment: Enum.map_join(names, "\n", &"#{&1}=mine"))
        assert ended!(run) == {:exit, 0}
        lines = String.split(printed(run), "\n")
        for name <- names, do: assert("#{name}=mine" in lines)
        refute Enum.any?(lines, &String.starts_with?(&1, "ontic_"))
      end

      @tag spec: "ontic.command_routines.req.runner"
      test "a second launch of a try, also with a stale look, starts no second copy" do
        run = run!("echo started; sleep 2; exit 4")
        # Nobody has taken the run yet when these start, so their runners race.
        for _again <- 1..4, do: assert({:ok, _group} = launch(run))
        followed = follow!(run)
        assert {:ok, _group} = launch(run)
        assert Exec.look(run).file == {:running, followed.pid}

        assert ended!(run) == {:exit, 4}
        assert {:ok, late} = launch(run)
        await(fn -> members(followed.group_id) ++ members(late) == [] end)
        assert printed(run) == "started"
        assert [_one] = states(run)
        refute File.exists?(Path.join(dir(run), "spare"))
        assert ended!(run) == {:exit, 4}
      end

      @tag spec: "ontic.command_routines.req.runner"
      test "what a command leaves in its group ends after it" do
        run = launch!("sleep 60 & echo child $!; sleep 1")
        child = child!(run)
        run = follow!(run)
        assert ended!(run) == {:exit, 0}
        await(fn -> not alive?(child) and members(run.group_id) == [] end)
      end

      @tag spec: "ontic.command_routines.req.stop"
      test "a stop ends a command that ignores TERM, and its child in a session of its own" do
        run =
          launch!("""
          trap '' TERM
          #{own_session(~S(trap "" TERM; echo child $$; while :; do sleep 1; done))} &
          while :; do sleep 1; done
          """)

        child = child!(run)
        run = follow!(run)
        assert child not in Enum.map(members(run.group_id), &String.to_integer/1)
        assert {:stopped, _code} = stop!(run)
        refute alive?(child)
        await(fn -> members(run.group_id) == [] end)
      end

      @tag spec: "ontic.command_routines.req.stop"
      test "a child gets time to clean up, and a stop wins over exit code 0" do
        clean_up = ~S(trap "sleep 2; echo cleaned; exit 0" TERM; echo child $$)

        run =
          launch!("""
          trap 'exit 0' TERM
          #{own_session(clean_up <> "; while :; do sleep 0.1; done")} &
          while :; do sleep 0.1; done
          """)

        child!(run)
        assert {:stopped, _code} = stop!(run)
        assert printed(run) =~ ~r/^cleaned$/m
      end

      @tag spec: "ontic.command_routines.req.stop"
      test "the limit ends a command", %{shell: shell} do
        runner!(shell: shell, limit: 2)
        assert {:limit, _code} = "sleep 60" |> launch!() |> ended!()
      end

      @tag spec: "ontic.command_routines.req.stop"
      test "an empty list of processes matches nothing", %{shell: shell} do
        [_shell, "-c", _launch, _name, text | _rest] = Runner.argv(run!("true"), "/")
        [tree] = Regex.run(~r/^tree\(\) \{.*?^\}/ms, text)
        me = System.pid()
        assert System.cmd(shell, ["-c", tree <> "\ntree ''"]) == {"", 0}
        assert {mine, 0} = System.cmd(shell, ["-c", tree <> "\ntree " <> me])
        assert mine =~ ~r/^#{me} /m
      end

      @tag spec: "ontic.command_routines.req.log"
      test "a flood never blocks a command and keeps its start and its end", %{shell: shell} do
        runner!(shell: shell, log_bytes: 200_000, kept_bytes: 10_000)

        run =
          launch!("""
          echo the start
          for round in 1 2 3; do
            /usr/bin/awk 'BEGIN { for (n = 0; n < 60000; n++) print "filler " n }'
            sleep 3
          done
          echo almost
          echo the end
          """)

        assert ended!(run) == {:exit, 0}
        path = Path.join(dir(run), "output.log")
        start = File.read!(path <> ".start")
        assert String.starts_with?(start, "the start\nfiller 0\n")
        assert byte_size(start) == 10_000
        assert File.stat!(path <> ".before").size == 10_000
        assert File.stat!(path).size < 200_000

        assert %{text: text, more?: true, cut?: true} = Log.tail(run, 3)
        assert text =~ ~r/\Afiller \d+\nalmost\nthe end\z/
      end
    end
  end

  @tag spec: "ontic.command_routines.req.runner"
  test "a start that can't work says why in words" do
    assert launch(run!("true", folder: "/no/such/folder")) ==
             {:error, "The folder /no/such/folder does not exist."}

    file = Path.join(Ontic.TestTmp.dir!("commands"), "file")
    File.write!(file, "")
    assert launch(run!("true", folder: file)) == {:error, "#{file} is not a folder."}

    # A start of this size would crash erlexec, and every agent session with it.
    erlexec = Process.whereis(:exec)

    assert Exec.launch(run!("true"), too_large()) == {:error, "Its environment is too large."}
    assert Process.whereis(:exec) == erlexec
    large = run!("true")
    assert {:ok, _group} = Exec.launch(large, [{"LARGE", String.duplicate("x", 55_000)}])
    assert ended!(large) == {:exit, 0}

    Ontic.TestEnv.put(:start_background, false)
    run = run!("true")
    assert launch(run) == {:error, "This Ontic starts no commands."}
    assert Exec.look(run) == %{file: :none, process: :none}
  end

  @tag spec: "ontic.command_routines.req.runner"
  test "what the script writes to ONTIC_RESULT is its result" do
    run = launch!(~S(echo "3 suites failed" >> "${ONTIC_RESULT:-/dev/null}"))
    assert ended!(run) == {:exit, 0}
    assert Log.result(run) == "3 suites failed"
    assert Log.last_line(run) == nil
  end

  @tag spec: "ontic.command_routines.req.environment"
  test "a test and a scheduled run get the same variables, and nothing else" do
    environment = "CI=1\nEMPTY=\nQUOTED='as \"written\"'\nPATH=$HOME/bin:$PATH"
    slot = ~U[2026-12-24 04:47:00.000000Z]

    [{test, given}, {scheduled, _given}] =
      for {trigger, slot} <- [{"test", nil}, {"scheduled", slot}] do
        fields = [trigger: trigger, scheduled_for: slot, environment: environment]
        run = launch!("/usr/bin/env", [name: "Nächtliche Tests"] ++ fields)
        assert ended!(run) == {:exit, 0}
        {variables(run), Map.new(Environment.build(run, dir(run), nil))}
      end

    assert test == given
    assert Map.keys(test) == Map.keys(scheduled)
    # This BEAM's own variables stay here.
    assert System.get_env("ONTIC_TEST_LOCK") == "held"
    refute Map.has_key?(test, "ONTIC_TEST_LOCK")

    refute Enum.any?(Map.keys(test), fn name ->
             name in ~w(PHX_SERVER PGPORT ONTIC_SESSION) or String.starts_with?(name, "RELEASE_")
           end)

    changing = ~w(ONTIC_RESULT ONTIC_RUN_ID ONTIC_TRIGGER ONTIC_SCHEDULED_FOR)
    assert Map.drop(test, changing) == Map.drop(scheduled, changing)
    assert %{"EMPTY" => "", "ONTIC_ROUTINE" => "Nächtliche Tests"} = test
    assert test["QUOTED"] == ~s('as "written"')
    assert test["PATH"] =~ ~r{^#{Ontic.Paths.home()}/bin:.*/usr/bin:/bin}
    assert scheduled["ONTIC_SCHEDULED_FOR"] == DateTime.to_iso8601(slot)
  end

  # What a run's env printed, but for what a shell or macOS sets by itself.
  defp variables(run) do
    printed(run)
    |> String.split("\n")
    |> Map.new(&(&1 |> String.split("=", parts: 2) |> List.to_tuple()))
    |> Map.drop(~w(PWD OLDPWD SHLVL _ __CF_USER_TEXT_ENCODING))
  end

  @tag spec: "ontic.command_routines.req.reaper"
  test "ending an agent's session leaves a command in the same folder alone" do
    folder = Ontic.Paths.workdir("commands-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)
    run = launch!("echo child $$; sleep 60", folder: folder)
    child = child!(run)

    # An orphan in the same folder shows that the reaper looks there.
    {out, 0} = System.shell("cd '#{folder}' && (sleep 60 >/dev/null 2>&1 & echo $!)")
    orphan = out |> String.trim() |> String.to_integer()
    on_exit(fn -> signal("KILL", orphan) end)

    ExUnit.CaptureLog.capture_log(fn ->
      assert Enum.map(Reaper.reap(Ecto.UUID.generate(), folder), & &1.pid) == [orphan]
    end)

    assert %{file: {:running, _pid}, process: :alive} = Exec.look(run)
    assert alive?(child)
    assert {:stopped, _code} = stop!(run)
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a runner that was killed is seen as gone, and what it left ends" do
    run = launch!("echo child $$; sleep 60")
    child = child!(run)
    run = follow!(run)
    signal("KILL", run.pid)
    await(fn -> Exec.look(run) == %{file: {:running, run.pid}, process: :gone} end)
    assert alive?(child)

    assert Exec.kill_leftovers(run) == :ok
    await(fn -> members(run.group_id) == [] end)
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a group whose number belongs to somebody else by now is left alone" do
    # The first shell of a run led the group and has ended, so no leader is ours.
    {:ok, _pid, leader} = :exec.run(["/bin/sleep", "60"], [{:group, 0}])
    await(fn -> members(leader) == [to_string(leader)] end)
    assert Exec.kill_leftovers(run!("true", group_id: leader)) == :ok
    assert alive?(leader)
    :exec.stop(leader)
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a try that was given up can't start any more, and one that runs can't be given up" do
    assert Exec.drop(run!("true")) == :dropped

    run = prepared!("echo never")
    assert Exec.look(run) == %{file: :new, process: :none}
    for _again <- 1..2, do: assert(Exec.drop(run) == :dropped)
    assert {:ok, group} = launch(run)
    await(fn -> members(group) == [] end)
    assert Exec.look(run) == %{file: :dropped, process: :none}
    assert printed(run) == ""

    taken = follow!(launch!("sleep 60"))
    assert Exec.drop(taken) == :taken
    assert {:stopped, _code} = stop!(taken)
  end

  @tag spec: "ontic.command_routines.req.prune"
  test "an old folder is an orphan unless a runner lives in it, and goes whole" do
    [ended, live] = [launch!("true"), launch!("sleep 60")]
    assert ended!(ended) == {:exit, 0}
    follow!(live)
    now = DateTime.utc_now()
    assert ended.id not in Exec.orphans(now)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # The last look at its log may still run a moment after the end.
        orphans = await(fn -> orphans_with(ended.id, DateTime.add(now, 2, :day)) end)
        assert live.id not in orphans
      end)

    assert log =~ live.id
    assert {:stopped, _code} = stop!(live)
    assert Exec.remove(ended.id) == :ok
    assert Exec.look(ended) == %{file: :none, process: :none}
    refute File.exists?(Path.dirname(dir(ended)))
  end

  defp orphans_with(id, now) do
    orphans = Exec.orphans(now)
    if id in orphans, do: orphans
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "the boot of the machine has an id that stays" do
    assert is_binary(Exec.boot_id())
    assert Exec.boot_id() == Exec.boot_id()
  end

  describe "a BEAM that is killed" do
    # A BEAM with erlexec and Ontic's code and configuration. A command needs no more.
    defp peer!(opts \\ []) do
      paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      {:ok, peer, _node} = :peer.start(%{connection: :standard_io, args: paths})

      for app <- [:elixir, :erlexec],
          do: {:ok, _apps} = :peer.call(peer, :application, :ensure_all_started, [app])

      env = [
        {Ontic.Paths, Application.fetch_env!(:ontic, Ontic.Paths)},
        {Ontic.CommandRoutines, [exec: Exec, runner: Keyword.merge(@quick, opts)]},
        {:start_background, true}
      ]

      :ok = :peer.call(peer, Application, :put_all_env, [[ontic: env]])
      peer
    end

    defp exec(peer, function, args), do: :peer.call(peer, Exec, function, args, 30_000)

    defp kill_beam!(peer) do
      beam = peer |> :peer.call(:os, :getpid, []) |> to_string()
      {_out, 0} = signal("KILL", beam)
      await(fn -> not alive?(beam) end)
    end

    @tag spec: "ontic.command_routines.req.survives"
    test "leaves its command running, and the next one follows the same pid to its one end" do
      run =
        run!("echo child $$; for n in 1 2 3 4 5 6 7 8; do echo step $n; sleep 1; done; exit 6")

      env = Environment.build(run, dir(run), nil)

      first = peer!()
      assert {:ok, _group} = exec(first, :launch, [run, env])
      child = child!(run)
      assert %{file: {:running, pid}, process: :alive} = exec(first, :look, [run])
      kill_beam!(first)

      second = peer!()
      assert %{file: {:running, ^pid}, process: :alive} = exec(second, :look, [run])
      assert alive?(child)
      # A look from before the kill can make the next Ontic launch once more.
      assert {:ok, _group} = exec(second, :launch, [run, env])

      assert ended!(run, &exec(second, :look, [&1])) == {:exit, 6}
      :peer.stop(second)
      assert printed(run) =~ ~r/\Achild #{child}\n(step \d\n){7}step 8\z/
      assert [_one] = states(run)
    end

    @tag spec: "ontic.command_routines.req.stop"
    test "takes neither the limit nor the clean-up along" do
      run = run!("sleep 60 & echo child $!; wait")
      first = peer!(limit: 4)
      assert {:ok, _group} = exec(first, :launch, [run, Environment.build(run, dir(run), nil)])
      child = child!(run)
      kill_beam!(first)
      assert {:limit, _code} = ended!(run)
      refute alive?(child)
    end
  end
end
