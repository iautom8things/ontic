defmodule Ontic.CommandRoutines.ExecTest do
  # What the files of a try say about a run (ontic.command_routines.req.ends). No test
  # here starts a process. The runner itself is in test/host/command_runner_host_test.exs.
  use ExUnit.Case, async: true

  alias Ontic.CommandRoutines.{Exec, Run, Runner}

  @moduletag :runtime

  @started ~U[2026-12-24 04:47:00.000000Z]

  setup do
    run = %Run{
      id: Ecto.UUID.generate(),
      attempt: 1,
      script: "echo secret",
      folder: "~/dev",
      time_limit_minutes: 240,
      started_at: @started
    }

    dir = Exec.dir(run.id, 1)
    on_exit(fn -> Exec.remove(run.id) end)
    %{run: run, dir: dir}
  end

  defp state!(dir, name) do
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, name), "")
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "the state of a try is the name of one file", %{run: run, dir: dir} do
    assert Exec.look(run) == %{file: :none, process: :none}
    at = DateTime.add(@started, 33, :minute)
    unix = DateTime.to_unix(at)

    for {name, file} <- [
          {"state.new", :new},
          {"state.dropped", :dropped},
          {"state.exit.0.#{unix}", {:ended, :exit, 0, at}},
          {"state.exit.127.#{unix}", {:ended, :exit, 127, at}},
          {"state.stopped.143.#{unix}", {:ended, :stopped, 143, at}},
          {"state.limit.143.#{unix}", {:ended, :limit, 143, at}},
          # A clock that was set back can't end a run before its start.
          {"state.exit.0.#{unix - 86_400}", {:ended, :exit, 0, @started}},
          {"output.log", :none}
        ] do
      state!(dir, name)
      assert Exec.look(run) == %{file: file, process: :none}, name
    end
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "an end time nobody can read counts as now", %{run: run, dir: dir} do
    for name <- ["state.exit.3", "state.exit.3.", "state.exit.3.soon"] do
      state!(dir, name)
      assert %{file: {:ended, :exit, 3, at}} = Exec.look(run)
      assert DateTime.diff(DateTime.utc_now(), at) in 0..60
    end
  end

  @tag spec: "ontic.command_routines.req.runner"
  test "nothing starts where Ontic starts no commands", %{run: run, dir: dir} do
    assert Exec.launch(run, []) == {:error, "This Ontic starts no commands."}
    refute File.exists?(dir)
  end

  @tag spec: "ontic.command_routines.req.runner"
  test "the process list shows a script's path and never its text", %{run: run} do
    argv = Runner.argv(run, "/runs/1")
    refute Enum.any?(argv, &(&1 =~ "secret"))
    assert Enum.take(argv, -3) == ["/bin/bash", "-e", "/runs/1/script"]
    assert Path.join(Ontic.Paths.home(), "dev") in argv

    assert %{run | script: "#!/usr/bin/env python3\n"} |> Runner.argv("/runs/1") |> List.last() ==
             "/runs/1/script"
  end

  @tag spec: "ontic.command_routines.req.runner"
  test "every variable of the runner has a name the form refuses", %{run: run} do
    ["/bin/sh", "-c", launch, "/bin/sh", text | _rest] = Runner.argv(run, "/runs/1")
    # The variables of awk and the columns of ps are none of the shell's.
    text = Regex.replace(~r/ps -A .*?'\n/s, text, "")

    names =
      ~r/(?:^|[\s;(])([A-Za-z_]\w*)=/m |> Regex.scan(launch <> text) |> Enum.map(&List.last/1)

    assert "ontic_run" in names and "ontic_dir" in names
    assert names |> Enum.reject(&String.starts_with?(&1, "ontic_")) |> Enum.uniq() == ["PATH"]
  end

  @tag spec: "ontic.command_routines.req.prune"
  test "remove/1 takes only the id of a run" do
    assert_raise Ecto.CastError, fn -> Exec.remove("") end
    assert_raise Ecto.CastError, fn -> Exec.remove("..") end
    assert Exec.remove(Ecto.UUID.generate()) == :ok
  end
end
