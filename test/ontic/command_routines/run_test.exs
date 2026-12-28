defmodule Ontic.CommandRoutines.RunTest do
  # A run's state is read from its columns, and the database keeps one run per
  # slot and one open run per routine (ontic.command_routines).
  use Ontic.DataCase, async: true

  @moduletag :runtime

  alias Ontic.CommandRoutines.{Routine, Run}

  @now ~U[2026-12-24 04:47:00.000000Z]

  defp routine!,
    do: Repo.insert!(%Routine{name: "Nightly tests", script: "make test", domain: :work})

  defp run!(routine_id, fields \\ []) do
    %Run{
      routine_id: routine_id,
      trigger: "manual",
      name: "Nightly tests",
      script: "make test",
      folder: "~",
      time_limit_minutes: 240
    }
    |> struct!(fields)
    |> Repo.insert!(on_conflict: :nothing)
  end

  defp count(routine_id),
    do: Repo.aggregate(from(r in Run, where: r.routine_id == ^routine_id), :count)

  @tag spec: "ontic.command_routines.req.ends"
  test "state/1 reads every state from the columns" do
    for {fields, state} <- [
          {[], :starting},
          {[pid: 4711], :running},
          {[pid: 4711, stop_requested_at: @now], :stopping},
          {[retry_at: @now], :waiting},
          {[finished_at: @now, outcome: "ok"], :ok},
          {[finished_at: @now, outcome: "failed", pid: 4711], :failed},
          {[finished_at: @now, outcome: "timed_out"], :timed_out},
          {[finished_at: @now, outcome: "stopped", stop_requested_at: @now], :stopped},
          {[finished_at: @now, outcome: "interrupted"], :interrupted},
          {[finished_at: @now, outcome: "missed"], :missed},
          {[finished_at: @now, outcome: "a word of a later release"], :ended}
        ] do
      run = struct!(Run, fields)
      assert Run.state(run) == state
      assert Run.open?(run) == is_nil(run.finished_at)
    end
  end

  @tag spec: "ontic.command_routines.req.saved_first"
  test "Send again gets a new message id that still names the run" do
    run = %Run{id: Ecto.UUID.generate()}
    again = Run.message_id(run, @now)

    refute again == Run.message_id(run)
    assert Run.from_message_id(again) == run.id
    assert Run.from_message_id(Run.message_id(run)) == run.id
    assert Run.from_message_id("sched-" <> run.id) == nil
  end

  @tag spec: "ontic.command_routines.req.page"
  test "a routine and its run have paths, and a routine without a cron says so" do
    assert Routine.path(%Routine{id: "r"}) == "/schedules/commands/r"
    assert Run.path(%Run{id: "x", routine_id: "r"}) == "/schedules/commands/r?run=x"
    assert Run.path(%Run{id: "x"}) == "/schedules"
    assert Routine.cadence(%Routine{cron: "47 4 * * *"}) == "Daily at 4:47\u00A0AM"
    assert Routine.cadence(%Routine{}) == "Only when started"
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "the database keeps one open run per routine" do
    %{id: id} = routine!()

    run!(id)
    run!(id, trigger: "test")
    assert count(id) == 1

    run!(id, finished_at: @now, outcome: "ok")
    assert count(id) == 2
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "the database keeps one run per slot, ended or not" do
    %{id: id} = routine!()
    slot = [trigger: "scheduled", scheduled_for: @now, finished_at: @now, outcome: "ok"]

    run!(id, slot)
    run!(id, slot)
    run!(id, Keyword.merge(slot, finished_at: nil, outcome: nil))
    assert count(id) == 1
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "two tests of unsaved drafts run side by side" do
    ids = for _ <- 1..2, do: run!(nil, trigger: "test").id
    assert Repo.aggregate(from(r in Run, where: r.id in ^ids), :count) == 2
  end
end
