defmodule Ontic.CommandRoutines.RunsTest do
  # How a try ends in the database: a next try or the end, once each, whatever the
  # text looks like and whatever breaks, and which old runs stay.
  use Ontic.DataCase, async: true

  @moduletag :runtime

  import ExUnit.CaptureLog

  alias Ontic.CommandRoutines
  alias Ontic.CommandRoutines.{Exec, Routine, Run, Runs}

  @now ~U[2026-12-24 05:20:00.000000Z]
  @nothing %{result: nil, last_line: nil}

  defp put_env(key, value), do: Ontic.TestEnv.put(key, value)

  defp routine!(fields \\ []) do
    %Routine{
      name: "Nightly tests",
      script: "make test",
      environment: "TOKEN=abc\nCI=1",
      domain: :work,
      retries: 2,
      cron: "47 4 * * *",
      next_run_at: DateTime.add(@now, 1, :day)
    }
    |> struct!(fields)
    |> Repo.insert!()
  end

  defp run!(routine, fields \\ %{trigger: "scheduled"}) do
    assert {:ok, run} = Runs.begin(routine, fields)
    assert {:ok, run} = Runs.claim(run, "a")
    assert {:ok, run} = Runs.follow(run, 4711, 4700)
    run
  end

  defp ending(fields \\ []) do
    Map.merge(
      %{
        outcome: "failed",
        exit_code: 7,
        reason: "Exit code 7.",
        finished_at: @now,
        retry?: true
      },
      Map.new(fields)
    )
  end

  @tag spec: "ontic.command_routines.req.retry"
  test "a failure waits for its next try inside the same run until its tries are used up" do
    routine = routine!()
    run = run!(routine)

    assert {:retry, waiting} = Runs.settle(run, ending(), @nothing)
    assert Run.state(waiting) == :waiting
    assert %{id: id, attempt: 2, pid: nil, group_id: nil, boot_id: nil, exit_code: 7} = waiting
    assert id == run.id and waiting.environment == "TOKEN=abc\nCI=1"
    assert waiting.retry_at == DateTime.add(@now, 5, :minute)

    # The answer to the first settle was lost, so it is made again.
    assert Runs.settle(run, ending(), @nothing) == :taken
    assert Repo.reload!(run).attempt == 2

    {:ok, second} = Runs.claim(waiting, "a")
    {:ok, second} = Runs.follow(second, 4712, 4701)
    assert %{retry_at: nil, started_at: started_at} = second
    assert started_at == run.started_at

    assert {:retry, third} = Runs.settle(second, ending(), @nothing)
    assert {:ended, last} = Runs.settle(third, ending(), @nothing)
    assert %{attempt: 3, outcome: "failed", retry_at: nil, finished_at: @now} = last
    # What ran stays, the values it ran with do not.
    assert last.environment == "TOKEN\nCI"
    assert Runs.settle(third, ending(), @nothing) == :taken

    # Three tries are one run, and the test of a draft is none.
    run!(routine, %{trigger: "test"})
    assert Repo.reload!(routine).runs_count == 1
  end

  @tag spec: "ontic.command_routines.req.retry"
  test "only a failure is tried again, before the next slot and while the routine is on" do
    soon = DateTime.add(@now, 5, :minute)

    for {name, fields, trigger, ending, tag} <- [
          {"no next slot", [cron: nil, next_run_at: nil], "manual", [], :retry},
          {"the slot comes later", [next_run_at: DateTime.add(soon, 1)], "scheduled", [], :retry},
          {"the slot comes first", [next_run_at: soon], "scheduled", [], :ended},
          {"paused", [enabled: false, next_run_at: nil], "manual", [], :ended},
          {"deleted", [deleted_at: @now, next_run_at: nil], "manual", [], :ended},
          {"no tries", [retries: 0], "scheduled", [], :ended},
          {"a test", [], "test", [], :ended},
          {"too late", [], "scheduled", [retry?: false], :ended},
          {"ok", [], "scheduled", [outcome: "ok", retry?: false], :ended},
          {"the limit", [], "scheduled", [outcome: "timed_out", retry?: false], :ended},
          {"a stop", [], "scheduled", [outcome: "stopped", retry?: false], :ended},
          {"a restart", [], "scheduled", [outcome: "interrupted", retry?: false], :ended}
        ] do
      run = fields |> routine!() |> run!(%{trigger: trigger})
      assert {^tag, _run} = Runs.settle(run, ending(ending), @nothing), name
    end

    # Somebody asked for a stop, and the command failed by itself right before.
    run = run!(routine!())
    {:ok, _asked} = CommandRoutines.stop(run.id, :owner)

    assert {:ended, %{outcome: "failed", reason: "Exit code 7."}} =
             Runs.settle(run, ending(), @nothing)
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "an end is announced and saves what the run said" do
    routine = routine!()
    run = run!(routine)
    Phoenix.PubSub.subscribe(Ontic.PubSub, CommandRoutines.topic())
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Attention.topic())

    ok = ending(outcome: "ok", exit_code: 0, reason: nil, retry?: false)
    said = %{result: "3 suites failed", last_line: "done"}
    assert {:ended, %{result: "3 suites failed", last_line: "done"}} = Runs.settle(run, ok, said)

    {routine_id, run_id} = {routine.id, run.id}
    assert_receive {:command_routine, ^routine_id, ^run_id}
    assert_receive {:attention, :changed}
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a text the database refuses ends the run with a sentence in its place, and the next one can start" do
    routine = routine!(retries: 0)
    run = run!(routine)

    log =
      capture_log(fn ->
        # No driver takes a map for a text, on either database.
        said = %{result: %{not: "a text"}, last_line: "secret line"}
        assert {:ended, ended} = Runs.settle(run, ending(), said)
        assert %{outcome: "failed", exit_code: 7, reason: "Exit code 7.", last_line: nil} = ended

        assert ended.result ==
                 "Ontic could not save what it said. It is in #{Exec.dir(run.id, 1)}."
      end)

    assert log =~ "its end was not saved"
    refute log =~ "secret line"

    # A text only Postgres refuses, and only when it gets there.
    other = run!(routine!())

    capture_log(fn ->
      said = %{result: "3 failed\0", last_line: nil}
      assert {:ended, _run} = Runs.settle(other, ending(retry?: false), said)
    end)

    assert {:ok, _next} = Runs.begin(routine, %{trigger: "manual"})
  end

  @tag spec: "ontic.command_routines.req.prune"
  test "pruning keeps the newest runs, the last ones that said something and the last good one" do
    test = self()
    put_env(Exec.Stub, remove: fn id -> send(test, {:removed, id}) && :ok end)
    routine = routine!()

    old = fn hours, fields ->
      at = DateTime.add(@now, -hours, :hour)

      row = %{trigger: "manual", finished_at: at, inserted_at: at, outcome: "ok"}
      assert {:ok, run} = Runs.begin(routine, Map.merge(row, Map.new(fields)))
      run.id
    end

    lost = old.(103, outcome: "failed")
    failures = for hours <- 102..85//-1, do: old.(hours, outcome: "failed")
    timed_out = old.(84, outcome: "timed_out")
    said = old.(83, result: "3 suites failed")
    good = old.(82, outcome: "ok")
    stopped = for hours <- 81..11//-1, do: old.(hours, outcome: "stopped")

    {:ok, open} =
      Runs.begin(routine, %{trigger: "manual", inserted_at: DateTime.add(@now, -200, :hour)})

    another = run!(routine!(name: "Another"))

    assert Runs.prune(routine.id) == :ok

    kept = Enum.map(CommandRoutines.runs(routine.id, 500), & &1.id)
    {pruned, newest} = Enum.split(stopped, -50)

    assert Enum.sort(kept) ==
             Enum.sort(newest ++ failures ++ [timed_out, said, good, open.id])

    for id <- [lost | pruned], do: assert_received({:removed, ^id})
    refute_received {:removed, _}
    assert Repo.reload(another)
  end

  @tag spec: "ontic.command_routines.req.prune"
  test "the nightly step drops old drafts and folders without a run, and a failure is only logged" do
    test = self()
    now = DateTime.utc_now()
    draft = %Routine{name: "Draft", script: "true", domain: :work}
    day_ago = DateTime.add(now, -86_401)

    draft! = fn fields ->
      {:ok, run} = Runs.begin(draft, Map.merge(%{trigger: "test"}, fields))
      run
    end

    old = draft!.(%{finished_at: day_ago, outcome: "ok"})
    recent = draft!.(%{finished_at: now, outcome: "ok"})
    open = draft!.(%{})
    orphan = Ecto.UUID.generate()

    put_env(Exec.Stub,
      remove: fn id -> send(test, {:removed, id}) && :ok end,
      orphans: fn ^now -> [orphan, recent.id] end
    )

    # A stage or a lane shares nothing it may delete.
    assert Runs.tidy(now) == :ok
    refute_received {:removed, _}

    put_env(:start_background, true)
    assert Runs.tidy(now) == :ok
    {old_id, ^orphan} = {old.id, orphan}
    assert_received {:removed, ^old_id}
    assert_received {:removed, ^orphan}
    refute_received {:removed, _}
    assert Repo.reload(old) == nil and Repo.reload(recent) != nil and Repo.reload(open) != nil

    put_env(Exec.Stub, orphans: fn _now -> raise "the disk is away" end)
    assert capture_log(fn -> assert Runs.tidy(now) == :ok end) =~ "were not deleted"
  end
end
