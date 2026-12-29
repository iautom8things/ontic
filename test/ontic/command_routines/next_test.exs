defmodule Ontic.CommandRoutines.NextTest do
  # Every way a run can go has a row here, and a model of the runner shows that no
  # order of crashes, restarts and stops starts a command twice or leaves a run open.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.CommandRoutines.{Next, Run}

  @now ~U[2026-12-24 05:00:00.000000Z]
  @started ~U[2026-12-24 04:47:00.000000Z]

  defp run(fields \\ []) do
    struct!(
      %Run{
        inserted_at: @started,
        scheduled_for: @started,
        time_limit_minutes: 240,
        attempt: 1,
        retries: 0
      },
      fields
    )
  end

  defp taken(fields \\ []),
    do: run([pid: 4711, group_id: 4700, boot_id: "a", started_at: @started] ++ fields)

  defp look(fields \\ []) do
    Map.merge(
      %{
        file: :none,
        process: :none,
        now: @now,
        draining?: false,
        boot_id: "a",
        launches: 0,
        since_launch_ms: nil,
        launch_error: nil,
        missing: 0,
        since_stop_ms: nil
      },
      Map.new(fields)
    )
  end

  defp ago(seconds), do: DateTime.add(@now, -seconds)

  defp ends(run, look) do
    assert {:end, ending} = Next.next(run, look)
    {ending.outcome, ending.reason}
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "the first row of the table that matches wins" do
    alive = [file: {:running, 4711}, process: :alive]
    gone = [file: {:running, 4711}, process: :gone]
    asked = [stop_requested_at: @now, stopped_by: "owner"]
    late = [scheduled_for: ago(7201), inserted_at: ago(7201)]
    launched = [launches: 3, since_launch_ms: 10_000]

    for {name, run, look, action} <- [
          {"2 waits for its next try", run(attempt: 2, retry_at: ago(-60)), [], :wait},
          {"3 files gone, runner alive", taken(), [process: :alive], :wait},
          {"3 the same, and ps is silent", taken(), [process: :unknown], :wait},
          {"4 files gone, runner missed twice", taken(), [process: :gone, missing: 2], :wait},
          {"5 stop before the start", run(asked), [file: :new], :give_up},
          {"5 stop wins over a wait for the next try", run([retry_at: ago(-60)] ++ asked),
           [file: :new], :give_up},
          {"5 stop wins over an update", run(asked), [file: :new, draining?: true], :give_up},
          {"6 an update is under way", run(), [draining?: true], :wait},
          {"7 too late", run(late), [file: :new], :give_up},
          {"7 two hours are not too late", run(scheduled_for: ago(7200)), [], :launch},
          {"7 too late counts from the next try", run([retry_at: ago(60)] ++ late), [], :launch},
          {"8 nothing there", run(), [], :launch},
          {"8 prepared", run(), [file: :new], :launch},
          {"8 just launched", run(), [file: :new, launches: 1, since_launch_ms: 9_999], :wait},
          {"8 launched a while ago", run(), [file: :new, launches: 2, since_launch_ms: 10_000],
           :launch},
          {"8 the start was refused", run(),
           [launches: 1, since_launch_ms: 1_000, launch_error: "The folder ~/x does not exist."],
           :launch},
          {"9 the third launch gets its time", run(),
           [file: :new, launches: 3, since_launch_ms: 9_999], :wait},
          {"9 three launches", run(), [file: :new] ++ launched, :give_up},
          {"10 a runner took it", run(), alive, {:follow, 4711}},
          {"10 a stop waits until the pid is saved", run(asked), alive, {:follow, 4711}},
          {"11 a stop", taken(asked), alive, :ask_stop},
          {"11 a stop goes on", taken(asked), alive ++ [since_stop_ms: 59_999], :ask_stop},
          {"11 a stop nobody answers", taken(asked), alive ++ [since_stop_ms: 60_000], :kill},
          {"11 a stop without files", taken(asked), [process: :alive], :ask_stop},
          {"12 it runs", taken(), alive, :wait},
          {"12 ps is silent", taken(), [file: {:running, 4711}, process: :unknown], :wait},
          {"13 missed twice", taken(), gone ++ [missing: 2], :wait}
        ] do
      assert {name, Next.next(run, look(look))} == {name, action}
    end
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a run no runner took ends in words, with a next try only when it failed to start" do
    lost = "Ontic lost this run's files."
    assert ends(taken(), look(process: :gone, missing: 3)) == {"failed", lost}

    stopped = run(stop_requested_at: @now, stopped_by: "owner")
    late = [scheduled_for: ago(7201), inserted_at: ago(7201)]

    # With no folder there is nothing to give up, and a dropped one was given up.
    for file <- [:none, :dropped] do
      assert ends(stopped, look(file: file)) == {"stopped", "Stopped by the owner."}

      assert ends(run(late), look(file: file)) ==
               {"missed", "It could not start within two hours."}

      assert {:end, %{outcome: "failed", retry?: false, reason: "Its next try came too late."}} =
               Next.next(run(attempt: 2, retry_at: ago(7201)), look(file: file))

      failed = look(file: file, launches: 3, since_launch_ms: 10_000)

      assert {:end, %{outcome: "failed", retry?: true, reason: "It did not start."}} =
               Next.next(run(), failed)

      assert ends(run(), %{failed | launch_error: "The disk is full, so it could not start."}) ==
               {"failed", "The disk is full, so it could not start."}
    end

    by_agent = %{stopped | stopped_by: "triage-pm", reason: "Stopped by Triage PM."}
    assert ends(by_agent, look()) == {"stopped", "Stopped by Triage PM."}
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "each end of a runner has its outcome, its exit code and its sentence" do
    at = ~U[2026-12-24 04:58:00Z]
    ended = fn how, code, boot -> look(file: {:ended, how, code, at}, boot_id: boot) end

    for {how, code, boot, outcome, exit_code, reason} <- [
          {:exit, 0, "a", "ok", 0, nil},
          {:exit, 0, "b", "ok", 0, nil},
          {:exit, 7, "a", "failed", 7, "Exit code 7."},
          {:exit, 7, "b", "interrupted", 7, "This machine restarted while it ran."},
          {:exit, 126, "a", "failed", 126,
           "Its folder or a program could not be used (exit code 126)."},
          {:exit, 127, "a", "failed", 127, "A program was not found (exit code 127)."},
          {:exit, 137, "a", "failed", 137,
           "Something killed it (exit code 137). The machine may have run out of memory."},
          {:exit, 143, "a", "failed", 143, "Something ended it from outside (exit code 143)."},
          {:exit, 139, "a", "failed", 139, "Ended by signal 11 (exit code 139)."},
          {:limit, 143, "a", "timed_out", nil, "Stopped at its limit of 4 h."},
          {:stopped, 0, "a", "stopped", nil, "Stopped by the owner."}
        ] do
      assert {:end, ending} = Next.next(taken(), ended.(how, code, boot))

      assert {ending.outcome, ending.exit_code, ending.reason} == {outcome, exit_code, reason}
      assert ending.retry? == (outcome == "failed")
      assert ending.finished_at == ~U[2026-12-24 04:58:00.000000Z]
    end

    for {minutes, words} <- [{30, "30 min"}, {60, "1 h"}, {90, "1 h 30 min"}, {1440, "24 h"}] do
      run = taken(time_limit_minutes: minutes)

      assert ends(run, ended.(:limit, 1, "a")) ==
               {"timed_out", "Stopped at its limit of #{words}."}
    end

    # The runner's clock has seconds, so a short run can seem to end too early.
    early = look(file: {:ended, :exit, 0, ~U[2026-12-24 04:46:59Z]})
    assert {:end, %{finished_at: @started}} = Next.next(taken(), early)
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a runner that vanished failed, unless the machine restarted or somebody wanted it to stop" do
    gone = fn boot -> look(file: {:running, 4711}, process: :gone, missing: 3, boot_id: boot) end

    assert {:end, %{outcome: "failed", retry?: true, reason: reason}} =
             Next.next(taken(), gone.("a"))

    assert reason == "It disappeared without an exit code."

    assert {:end, %{outcome: "interrupted", retry?: false}} = Next.next(taken(), gone.("b"))
    assert {:end, %{outcome: "interrupted"}} = Next.next(run(boot_id: "a"), gone.("b"))

    # A machine that names no boot is never taken for one that restarted.
    assert {:end, %{outcome: "failed"}} = Next.next(taken(boot_id: ""), gone.("b"))
    assert {:end, %{outcome: "failed"}} = Next.next(taken(), gone.(nil))

    asked = taken(stop_requested_at: @now, stopped_by: "owner")
    assert ends(asked, gone.("a")) == {"stopped", "Stopped by the owner."}
  end

  ## A model of the runner, the files and Ontic's restarts. A look and what follows
  ## from it are two steps, so anything can happen in between.

  @events ~w(look look act act act runner runner finish vanish restart reboot stop wait sleep)a

  @tag spec: "ontic.command_routines.req.ends"
  test "whatever happens in between, a try starts once at most and the run ends once" do
    for seed <- 1..2_000 do
      {events, _rand} =
        Enum.map_reduce(1..40, :rand.seed_s(:exsss, seed), fn _nth, rand ->
          {nth, rand} = :rand.uniform_s(length(@events), rand)
          {Enum.at(@events, nth - 1), rand}
        end)

      world = Enum.reduce(events, world(), &happen/2)
      # From here on nothing goes wrong, so it has to end.
      calm = List.duplicate([:runner, :look, :act, :finish, :wait], 60) |> List.flatten()
      world = Enum.reduce(calm, world, &happen/2)

      story = "seed #{seed}: #{inspect(events)}"
      assert world.ends == 1, story
      assert Enum.all?(world.starts, fn {_attempt, starts} -> starts == 1 end), story
      assert map_size(world.starts) <= 3, story
    end
  end

  defp world do
    %{
      run: run(retries: 2, retry_minutes: 5, scheduled_for: @now, inserted_at: @now),
      file: :none,
      alive?: false,
      # Launches whose runner has not looked at the file yet.
      queued: 0,
      starts: %{},
      ends: 0,
      now: @now,
      boot: 1,
      keeper: keeper(),
      next: :wait
    }
  end

  defp keeper, do: %{launches: 0, launched: nil, missing: 0, asked: nil}

  defp happen(_event, %{ends: 1} = world), do: world

  defp happen(:look, world) do
    world = miss(world)
    %{keeper: keeper} = world

    look =
      look(
        file: world.file,
        process: process(world),
        now: world.now,
        boot_id: "boot-#{world.boot}",
        launches: keeper.launches,
        since_launch_ms: since(keeper.launched, world.now),
        missing: keeper.missing,
        since_stop_ms: since(keeper.asked, world.now)
      )

    tick(%{world | next: Next.next(world.run, look)}, 1)
  end

  defp happen(:act, world), do: act(%{world | next: :wait}, world.next)

  # One launched runner gets to the file. Only a new one can be taken.
  defp happen(:runner, %{queued: 0} = world), do: world

  defp happen(:runner, %{file: :new} = world) do
    pid = 100 + world.run.attempt
    starts = Map.update(world.starts, world.run.attempt, 1, &(&1 + 1))
    %{world | queued: world.queued - 1, file: {:running, pid}, alive?: true, starts: starts}
  end

  defp happen(:runner, world), do: %{world | queued: world.queued - 1}

  defp happen(:finish, %{alive?: true} = world) do
    how = if world.run.stop_requested_at, do: :stopped, else: :exit
    %{world | alive?: false, file: {:ended, how, 1, world.now}}
  end

  defp happen(:finish, world), do: world
  defp happen(:vanish, world), do: %{world | alive?: false}
  defp happen(:restart, world), do: %{world | keeper: keeper(), next: :wait}

  defp happen(:reboot, world),
    do: %{world | alive?: false, queued: 0, boot: world.boot + 1} |> then(&happen(:restart, &1))

  defp happen(:stop, world) do
    run = %{world.run | stop_requested_at: world.now, stopped_by: "owner"}
    if run.boot_id, do: %{world | run: run}, else: %{world | run: run, ends: 1}
  end

  defp happen(:wait, world), do: tick(world, 100)
  defp happen(:sleep, world), do: tick(world, 3 * 3600)

  defp act(world, :wait), do: world

  # A launch is claimed in the row first, and a stop refuses the claim.
  defp act(%{run: %{stop_requested_at: %DateTime{}}} = world, :launch), do: world

  defp act(world, :launch) do
    file = if world.file == :none, do: :new, else: world.file

    run = %{
      world.run
      | boot_id: "boot-#{world.boot}",
        started_at: world.run.started_at || world.now
    }

    keeper = %{world.keeper | launches: world.keeper.launches + 1, launched: world.now}
    %{world | file: file, run: run, queued: world.queued + 1, keeper: keeper}
  end

  defp act(world, {:follow, pid}), do: %{world | run: %{world.run | pid: pid, retry_at: nil}}

  defp act(world, :ask_stop),
    do: put_in(world.keeper.asked, world.keeper.asked || world.now)

  defp act(world, :kill), do: %{world | alive?: false}
  defp act(%{file: :new} = world, :give_up), do: %{world | file: :dropped}
  # A slow runner has it after all.
  defp act(world, :give_up), do: world

  defp act(world, {:end, ending}) do
    %{run: run} = world
    refute world.alive? and world.file == {:running, run.pid}

    if ending.retry? and run.attempt <= run.retries do
      retry_at = DateTime.add(ending.finished_at, 5, :minute)
      run = %{run | attempt: run.attempt + 1, pid: nil, boot_id: nil, retry_at: retry_at}
      # A runner of the try before looks at that try's folder.
      %{world | run: run, file: :none, queued: 0, keeper: keeper()}
    else
      %{world | ends: world.ends + 1}
    end
  end

  defp process(%{alive?: true}), do: :alive
  defp process(%{file: {:running, _pid}}), do: :gone
  defp process(_world), do: :none

  defp miss(%{alive?: false, file: {:running, _pid}} = world),
    do: update_in(world.keeper.missing, &min(&1 + 1, 3))

  defp miss(world), do: put_in(world.keeper.missing, 0)

  defp tick(world, seconds), do: %{world | now: DateTime.add(world.now, seconds)}
  defp since(nil, _now), do: nil
  defp since(at, now), do: DateTime.diff(now, at, :millisecond)
end
