defmodule Ontic.CommandRoutinesTest do
  # The door to command routines: what a save checks and refuses, one run per slot
  # and one open run per routine whoever starts it, pause, delete and Undo, and what
  # Home puts away.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  import ExUnit.CaptureLog

  alias Ontic.{CommandRoutines, Repo, Schedules, ToolsHelpers}
  alias Ontic.CommandRoutines.{Routine, Run, Runs, Slots}
  alias Ontic.Jobs.{CommandTell, CommandTick}

  @day 86_400

  setup do
    put_env(Ontic.Watches, ready: true)
    :ok
  end

  defp attrs(extra \\ %{}) do
    Map.merge(
      %{
        "name" => "Nightly tests",
        "script" => "make test",
        "cron" => "47 4 * * *",
        "domain" => "work"
      },
      extra
    )
  end

  defp create!(extra \\ %{}, opts \\ []) do
    assert {:ok, routine} = CommandRoutines.create(attrs(extra), opts)
    routine
  end

  defp ticks(%Routine{id: id}) do
    Repo.all(
      from j in Oban.Job,
        where:
          j.worker == ^inspect(CommandTick) and j.state in ["available", "scheduled"] and
            fragment("?->>'routine_id'", j.args) == ^id
    )
  end

  defp errors(extra) do
    assert {:error, %Ecto.Changeset{} = changeset} = CommandRoutines.create(attrs(extra))
    for {field, {message, _opts}} <- changeset.errors, do: {field, message}
  end

  defp end!(run, fields \\ []) do
    now = DateTime.utc_now()

    ending =
      Map.merge(
        %{outcome: "ok", exit_code: 0, reason: nil, finished_at: now, retry?: false},
        Map.new(fields)
      )

    assert {:ended, run} = Runs.settle(run, ending, %{result: nil, last_line: nil})
    run
  end

  defp put!(row, fields), do: row |> Ecto.Changeset.change(fields) |> Repo.update!()

  @tag spec: "ontic.command_routines.req.save"
  test "a save cleans its texts, takes the defaults and leaves one waiting tick" do
    now = ~U[2026-12-24 12:00:00.000000Z]

    routine =
      create!(
        %{
          "name" => "  Nightly \n tests ",
          "script" => "#!/bin/sh\r\nmake test\r\n",
          "environment" => "CI=1\r\n# a note\r\nPATH=$HOME/bin:$PATH",
          "folder" => "",
          "cron" => " 47  4 * * * ",
          "instruction" => " "
        },
        now: now
      )

    assert routine.name == "Nightly tests"
    assert routine.script == "#!/bin/sh\nmake test\n"
    assert routine.environment == "CI=1\n# a note\nPATH=$HOME/bin:$PATH"
    assert %{folder: "~", instruction: nil, agent_id: nil, domain: :work} = routine
    assert %{time_limit_minutes: 240, retries: 0, retry_minutes: 5} = routine
    assert routine.cron == "47 4 * * *"
    assert DateTime.compare(routine.next_run_at, Schedules.Cadence.next(routine.cron, now)) == :eq

    assert [%{scheduled_at: at, args: args}] = ticks(routine)
    assert at == routine.next_run_at
    assert args == %{"routine_id" => routine.id, "slot" => DateTime.to_iso8601(at)}

    # A new time moves the tick. A new name leaves it.
    assert {:ok, moved} = CommandRoutines.update(routine, %{"cron" => "0 6 * * *"}, now: now)
    assert [%{scheduled_at: later} = tick] = ticks(moved)
    assert later == moved.next_run_at and DateTime.after?(later, at)
    assert {:ok, renamed} = CommandRoutines.update(moved, %{"name" => "Tests"}, now: now)
    assert Enum.map(ticks(renamed), & &1.id) == [tick.id]

    # Without a time there is none, and no switch that a pause could be stuck behind.
    assert {:ok, paused} = CommandRoutines.set_enabled(renamed, false)
    assert {:ok, started_by_hand} = CommandRoutines.update(paused, %{"cron" => ""})
    assert %{cron: nil, next_run_at: nil, enabled: true, paused_by: nil} = started_by_hand
    assert ticks(started_by_hand) == []
    assert Enum.map(CommandRoutines.list(), & &1.id) == [routine.id]
  end

  @tag spec: "ontic.command_routines.req.save"
  test "a save names what is wrong on its field" do
    for {extra, field, message} <- [
          {%{"name" => " "}, :name, "Name the routine."},
          {%{"name" => String.duplicate("n", 121)}, :name, "Use a shorter name."},
          {%{"script" => ""}, :script, "Write the command to run."},
          {%{"script" => String.duplicate("x", 64 * 1024 + 1)}, :script,
           "The command is over 64 KB. Put it in a file and run that."},
          {%{"script" => "echo \0"}, :script, "It holds a character Ontic can't save."},
          {%{"script" => <<"echo ", 255>>}, :script, "It holds a character Ontic can't save."},
          {%{"folder" => "dev/app"}, :folder, "Start the folder with / or ~."},
          {%{"environment" => "CI=1\n\nnope"}, :environment, "Line 3 is not NAME=value."},
          {%{"environment" => "ONTIC_RESULT=x"}, :environment,
           "Names that start with ONTIC_ are taken."},
          {%{"cron" => "0 0 30 2 *"}, :cron,
           "That schedule never comes, since none of its months has that day. Pick another day or month."},
          {%{"cron" => "tomorrow"}, :cron,
           "That schedule does not read as minute, hour, day, month and weekday."},
          {%{"time_limit_minutes" => "0"}, :time_limit_minutes,
           "Give it whole minutes, 1 or more."},
          {%{"time_limit_minutes" => "long"}, :time_limit_minutes,
           "Give it whole minutes, 1 or more."},
          {%{"retries" => -1}, :retries, "Give it a whole number, 0 or more."},
          {%{"retry_minutes" => 3_000_000_000}, :retry_minutes, "Wait whole minutes, 1 or more."},
          {%{"agent_id" => Ecto.UUID.generate()}, :agent_id, "Pick one of your chat agents."}
        ] do
      assert errors(extra) == [{field, message}]
    end

    assert CommandRoutines.list() == []

    # The numbers are the owner's to choose.
    often = %{"cron" => "* * * * *", "time_limit_minutes" => 20_160}
    routine = create!(Map.merge(often, %{"retries" => 40, "retry_minutes" => 600}))
    assert %{time_limit_minutes: 20_160, retries: 40, retry_minutes: 600} = routine
    assert length(ticks(routine)) == 1
  end

  @tag spec: "ontic.command_routines.req.save"
  test "a secret is named with its field, and a scanner that is down blocks nothing" do
    ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)

    for {field, extra} <- [
          script: %{"script" => "curl -H ghp_abc"},
          name: %{"name" => "é ghp_abc"},
          instruction: %{"instruction" => "Use ghp_abc"},
          environment: %{"environment" => "A=1\nTOKEN=ghp_abc"}
        ] do
      assert {:error, {:secret, ^field, text}} = CommandRoutines.create(attrs(extra))
      assert text =~ "This looks like a password."
    end

    # Save anyway, and an approval, whose text was screened when it was proposed.
    routine = create!(%{"script" => "curl -H ghp_abc"}, allow_secret: true)

    # A text that did not change is not asked about again.
    assert {:ok, _renamed} = CommandRoutines.update(routine, %{"name" => "Fetch"})

    ToolsHelpers.unfinished_secrets()

    assert {:error, :unscreened} = CommandRoutines.create(attrs(), verdict: :required)

    log =
      capture_log(fn -> assert {:ok, _saved} = CommandRoutines.create(attrs(%{"cron" => ""})) end)

    assert log =~ "saved unscreened"
    refute log =~ "make test"
  end

  @tag spec: "ontic.command_routines.req.save"
  test "a variable's name tells that its value is a password, and inspect shows neither text" do
    ToolsHelpers.use_secrets(impl: Ontic.Secrets.Builtin)
    extra = %{"environment" => "COLOR=teal\nDB_PASSWORD=#{"fake-value-1"}"}

    assert {:error, {:secret, :environment, _text}} = CommandRoutines.create(attrs(extra))
    routine = create!(extra, allow_secret: true)
    refute inspect(routine) =~ "fake-value-1"
    refute inspect(routine) =~ "make test"
  end

  @tag spec: "ontic.command_routines.req.save"
  test "no scan runs inside a transaction" do
    test = self()

    defmodule Watching do
      @behaviour Ontic.Secrets
      @impl true
      def screen(_text, _opts) do
        send(Ontic.Env.get(__MODULE__), {:scanned, Ontic.Repo.in_transaction?()})
        :clean
      end
    end

    put_env(Watching, test)
    ToolsHelpers.use_secrets(impl: Watching)

    create!(%{"instruction" => "Tell me", "environment" => "A=1"})
    assert_received {:scanned, false}
    refute_received {:scanned, _}

    assert {:ok, {:ok, _routine}} =
             Repo.transaction(fn -> CommandRoutines.create(attrs(), allow_secret: true) end)

    refute_received {:scanned, _}
  end

  @tag spec: "ontic.command_routines.req.save"
  test "the agent decides the domain, and a new agent has heard nothing", %{seeded: s} do
    assert {:error, :pick_domain} = CommandRoutines.create(attrs(%{"domain" => nil}))
    assert %{domain: :personal} = create!(%{"domain" => "personal"})

    routine = create!(%{"agent_id" => s.pm.id, "domain" => "personal"}, proposed_by: s.pm.id)
    assert routine.domain == :work and routine.project_id == s.triage.id
    assert routine.proposed_by_agent_id == s.pm.id

    now = DateTime.utc_now()
    heard = put!(routine, told_digest: "d", told_at: now, failure_told_at: now, failed_runs: 2)

    # The page still holds the routine from before those runs.
    assert {:ok, same} = CommandRoutines.update(routine, %{"name" => "Tests"})
    assert %{told_digest: "d", failed_runs: 2} = same

    assert {:ok, other} = CommandRoutines.update(heard, %{"agent_id" => s.chief.id})
    assert %{told_digest: nil, told_at: nil, failure_told_at: nil, thread_id: nil} = other
    assert other.failed_runs == 2
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "a slot starts one run, and one that comes due while it is open only counts" do
    routine = create!()
    slot = routine.next_run_at

    assert {:started, run} = Slots.claim(routine.id, slot, slot)
    assert %{trigger: "scheduled", scheduled_for: ^slot, script: "make test", attempt: 1} = run
    assert Run.state(run) == :starting

    # The same tick again finds the routine at its next slot.
    assert Slots.claim(routine.id, slot, slot) == :not_due
    moved = Repo.reload!(routine)
    assert DateTime.after?(moved.next_run_at, slot)
    assert moved.next_run_at in Enum.map(ticks(moved), & &1.scheduled_at)

    next = moved.next_run_at
    assert {:passed, %{slots_passed: 1}} = Slots.claim(routine.id, next, next)
    assert [%{id: id, slots_passed: 1}] = CommandRoutines.runs(routine.id)
    assert id == run.id

    # A slot that had its run gets no second one, also when an edit goes back to it.
    end!(run)
    put!(moved, next_run_at: slot)
    assert Slots.claim(routine.id, slot, slot) == :not_due
    assert [_run] = CommandRoutines.runs(routine.id)
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "whoever starts a run, the open one is the only one, and Run now moves no slot",
       %{seeded: s} do
    routine = create!()
    asker = {:agent, s.pm.id, Ecto.UUID.generate()}

    assert {:ok, run} = CommandRoutines.run_now(routine, asker)
    assert %{trigger: "agent", scheduled_for: nil} = run
    assert {:agent, run.asked_by_agent_id, run.asked_by_session_id} == asker
    assert Repo.reload!(routine).next_run_at == routine.next_run_at

    assert {:error, {:running, %{id: id}}} = CommandRoutines.run_now(routine, :owner)
    assert id == run.id
    draft = %{"script" => "make fast"}
    assert {:error, {:running, _run}} = CommandRoutines.test(draft, routine_id: routine.id)

    # The index says so too, for a writer that did not look.
    assert Runs.begin(routine, %{trigger: "manual"}) == {:running, Repo.reload!(run)}
    end!(run)

    assert {:ok, test} = CommandRoutines.test(draft, routine_id: routine.id)
    assert %{trigger: "test", script: "make fast", name: "Nightly tests"} = test
    assert Repo.reload!(routine).script == "make test"
    end!(test)

    # A paused routine can still be started by hand.
    assert {:ok, paused} = CommandRoutines.set_enabled(routine, false)
    assert {:ok, %{trigger: "manual"} = by_hand} = CommandRoutines.run_now(paused, :owner)
    end!(by_hand)

    # Two drafts that nobody saved do not stand in each other's way.
    assert {:ok, one} = CommandRoutines.test(attrs())
    assert {:ok, _two} = CommandRoutines.test(attrs())
    assert {:error, %Ecto.Changeset{}} = CommandRoutines.test(attrs(%{"script" => ""}))

    # A finished test of a draft becomes the first run of the routine it was saved as.
    end!(one)
    saved = create!(%{}, tests: [one.id])
    assert [%{id: first}] = CommandRoutines.runs(saved.id)
    assert first == one.id
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "a due slot and Run now from several places at once make one run" do
    routine = create!()
    slot = routine.next_run_at

    answers =
      [:slot, :slot, :hand, :hand, :hand, :test]
      |> Task.async_stream(
        fn
          :slot -> Slots.claim(routine.id, slot, slot)
          :hand -> CommandRoutines.run_now(routine, :owner)
          :test -> CommandRoutines.test(%{}, routine_id: routine.id)
        end,
        max_concurrency: 6
      )
      |> Enum.map(fn {:ok, answer} -> answer end)

    assert [%{id: id, finished_at: nil} = run] = CommandRoutines.runs(routine.id)

    assert Enum.count(answers, &match?({started, %{id: ^id}} when started in [:ok, :started], &1)) ==
             1

    # The slot is spent once, as a run of its own or as one that came due meanwhile.
    assert run.slots_passed == if(run.trigger == "scheduled", do: 0, else: 1)
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "a tick waits for Recovery, claims its slot and leaves a moved or paused routine alone" do
    routine = create!()
    slot = DateTime.add(DateTime.utc_now(), -60)
    due = put!(routine, next_run_at: slot)
    %{args: args} = Ecto.Changeset.apply_changes(CommandTick.job(due.id, slot))

    put_env(Ontic.Watches, ready: false)
    assert CommandTick.perform(%Oban.Job{args: args}) == {:snooze, 5}
    assert CommandRoutines.runs(routine.id) == []

    put_env(Ontic.Watches, ready: true)
    assert CommandTick.perform(%Oban.Job{args: args}) == :ok
    assert [%{trigger: "scheduled", scheduled_for: ^slot} = run] = CommandRoutines.runs(due.id)
    end!(run)

    {:ok, paused} = CommandRoutines.set_enabled(due, false)
    assert CommandTick.perform(%Oban.Job{args: args}) == :ok
    assert {paused.next_run_at, ticks(paused)} == {nil, []}
    assert [_run] = CommandRoutines.runs(due.id)
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "a stage and a quiet boot start nothing" do
    routine = create!()

    for mode <- [:stage, :quiet] do
      put_env(:start_background, mode)
      refute CommandRoutines.startable?()
      assert {:error, {:refused, _why}} = CommandRoutines.run_now(routine, :owner)
      assert {:error, {:refused, _why}} = CommandRoutines.test(attrs())
    end

    assert CommandRoutines.runs(routine.id) == []
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a stop ends a run nobody launched, and asks the runner of one that was", %{seeded: s} do
    routine = create!()
    {:ok, waiting} = CommandRoutines.run_now(routine, :owner)
    assert {:ok, stopped} = CommandRoutines.stop(waiting.id, :owner)
    assert %{outcome: "stopped", reason: "Stopped by the owner.", stopped_by: "owner"} = stopped
    assert CommandRoutines.stop(waiting.id, :owner) == {:error, :ended}
    assert CommandRoutines.stop(Ecto.UUID.generate(), :owner) == {:error, :ended}

    {:ok, run} = CommandRoutines.run_now(routine, :owner)
    {:ok, run} = Runs.claim(run, "a")
    asker = {:agent, s.pm.id, Ecto.UUID.generate()}
    assert {:ok, asked} = CommandRoutines.stop(run.id, asker)
    assert Run.state(asked) == :stopping
    assert %{stopped_by: "triage-pm", finished_at: nil} = asked
    assert asked.reason == "Stopped by #{s.pm.name}."

    # The first one who asked stays the one who did.
    assert {:ok, %{stopped_by: "triage-pm"}} = CommandRoutines.stop(run.id, :owner)
    assert Runs.claim(asked, "a") == :taken
  end

  @tag spec: "ontic.command_routines.req.retry"
  test "a pause ends a run that waits for its next try and lets one that runs finish" do
    now = DateTime.utc_now()
    # A slot before the next try takes its place, so at 04:45 the routine's own would.
    tomorrow = DateTime.add(now, 1, :day)

    routine =
      %{"retries" => 2}
      |> create!()
      |> Ecto.Changeset.change(next_run_at: tomorrow)
      |> Repo.update!()

    {:ok, run} = CommandRoutines.run_now(routine, :owner)
    {:ok, run} = Runs.claim(run, "a")

    ending = %{
      outcome: "failed",
      exit_code: 7,
      reason: "Exit code 7.",
      finished_at: now,
      retry?: true
    }

    assert {:retry, waiting} = Runs.settle(run, ending, %{result: nil, last_line: nil})
    assert Run.state(waiting) == :waiting

    assert {:ok, paused} =
             CommandRoutines.set_enabled(routine, false, by: "triage-pm", note: "Too noisy")

    assert %{enabled: false, paused_by: "triage-pm", pause_note: "Too noisy"} = paused
    assert {paused.next_run_at, ticks(paused)} == {nil, []}
    ended = Repo.reload!(run)
    assert %{outcome: "failed", exit_code: 7, retry_at: nil} = ended
    assert ended.reason == "Paused before its next try."

    # Who paused it first stays on the row, since only that decides who may resume it.
    assert {:ok, %{paused_by: "triage-pm"}} = CommandRoutines.set_enabled(paused, false)

    {:ok, running} = CommandRoutines.run_now(paused, :owner)
    {:ok, running} = Runs.claim(running, "a")
    {:ok, resumed} = CommandRoutines.set_enabled(paused, true)
    assert %{enabled: true, paused_by: nil, pause_note: nil} = resumed
    assert [_tick] = ticks(resumed)
    {:ok, _paused} = CommandRoutines.set_enabled(resumed, false)
    assert Repo.reload!(running).finished_at == nil

    by_hand = create!(%{"cron" => nil})

    assert CommandRoutines.set_enabled(by_hand, false) ==
             {:error, {:refused, "It has no schedule, so there is nothing to pause."}}
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "a delete stops the run and Undo brings the routine back with its slot" do
    routine = create!()
    {:ok, run} = CommandRoutines.run_now(routine, :owner)
    {:ok, _claimed} = Runs.claim(run, "a")

    assert {:ok, deleted} = CommandRoutines.delete(routine)
    assert %{next_run_at: nil} = deleted
    assert deleted.deleted_at != nil and ticks(deleted) == [] and CommandRoutines.list() == []
    assert Repo.reload!(run).stopped_by == "owner"
    assert {:error, {:refused, _gone}} = CommandRoutines.run_now(deleted, :owner)

    assert {:ok, restored} = CommandRoutines.restore(routine.id)
    assert restored.deleted_at == nil
    assert [_tick] = ticks(restored)
    assert CommandRoutines.restore(Ecto.UUID.generate()) == {:error, :gone}
    assert CommandRoutines.get("nonsense") == nil
  end

  @tag spec: "ontic.command_routines.req.page"
  test "the reads give the newest first, light for the strip, and the usual length" do
    [one, two] = for name <- ["One", "Two"], do: create!(%{"name" => name})
    now = DateTime.utc_now()

    for {routine, minutes} <- [{one, 10}, {one, 30}, {one, 20}, {two, 5}] do
      {:ok, run} = CommandRoutines.run_now(routine, :owner)
      put!(run, started_at: DateTime.add(now, -minutes, :minute)) |> end!(finished_at: now)
    end

    [last, middle, _first] = CommandRoutines.runs(one.id)
    assert CommandRoutines.latest_runs([one.id, two.id])[one.id] == last
    assert CommandRoutines.latest_runs([]) == %{} and CommandRoutines.recent_runs([], 2) == %{}

    assert %{} = strips = CommandRoutines.recent_runs([one.id, two.id], 2)
    assert Enum.map(strips[one.id], & &1.id) == [last.id, middle.id]
    assert [%{script: nil, outcome: "ok"}] = strips[two.id]

    assert CommandRoutines.usual_ms(one.id) == to_timeout(minute: 20)
    assert CommandRoutines.usual_ms(two.id) == nil
  end

  @tag spec: "ontic.command_routines.req.saved_first"
  test "Send again uses a new message id, and only for what was not sent", %{seeded: s} do
    routine = create!(%{"agent_id" => s.pm.id})
    {:ok, run} = CommandRoutines.run_now(routine, :owner)
    run = end!(run) |> put!(tell: "failed", tell_kind: "result", tell_error: "It is archived.")

    Repo.delete_all(from j in Oban.Job, where: j.worker == ^inspect(CommandTell))
    assert {:ok, %{tell: "pending", tell_error: nil}} = CommandRoutines.send_again(run.id)

    assert [%{args: %{"message_id" => id}}] =
             Repo.all(from j in Oban.Job, where: j.worker == ^inspect(CommandTell))

    assert id != Run.message_id(run) and Run.from_message_id(id) == run.id

    assert {:error, {:refused, _on_its_way}} = CommandRoutines.send_again(run.id)

    # The inbox took it and then dropped it.
    Repo.reload!(run) |> put!(tell: "sent")
    assert CommandRoutines.not_read(id, "Its domain is off.") == :ok
    assert %{tell: "failed", tell_error: "Its domain is off."} = Repo.reload!(run)
    assert CommandRoutines.not_read("cmd-nonsense", "gone") == :ok

    mine = create!()
    {:ok, quiet} = CommandRoutines.run_now(mine, :owner)
    quiet = end!(quiet) |> put!(tell: "failed")
    assert {:error, {:refused, _nobody}} = CommandRoutines.send_again(quiet.id)
  end

  @tag spec: "ontic.command_routines.req.home"
  test "putting a failure or a result away is saved, and Home hears of it" do
    routine = create!() |> put!(failing_since: DateTime.utc_now(), failed_runs: 1)
    {:ok, run} = CommandRoutines.run_now(routine, :owner)
    end!(run)

    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Attention.topic())
    Phoenix.PubSub.subscribe(Ontic.PubSub, CommandRoutines.topic())
    {routine_id, run_id} = {routine.id, run.id}

    assert CommandRoutines.dismiss_failure(routine_id) == :ok
    assert_receive {:command_routine, ^routine_id, nil}
    assert_receive {:attention, :changed}
    assert Repo.reload!(routine).failure_seen_at != nil

    assert CommandRoutines.dismiss_result(run_id) == :ok
    assert_receive {:command_routine, ^routine_id, ^run_id}
    assert_receive {:attention, :changed}
    assert Repo.reload!(run).seen_at != nil
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "a slot over two hours late becomes one closed run that says so" do
    routine = create!()
    now = DateTime.utc_now()
    late = put!(routine, next_run_at: DateTime.add(now, -3 * @day))

    assert {:missed, run} = Slots.claim(late.id, late.next_run_at, now)

    assert %{outcome: "missed", reason: "Missed while this machine was off", started_at: nil} =
             run

    assert run.scheduled_for == late.next_run_at
    assert DateTime.after?(Repo.reload!(late).next_run_at, now)
    assert [_run] = CommandRoutines.runs(late.id)
  end

  @tag spec: "ontic.command_routines.req.told_once"
  test "the third slot in a row that was missed is a failure an agent hears of", %{seeded: s} do
    routine = create!(%{"agent_id" => s.pm.id})
    now = DateTime.utc_now()

    miss = fn days ->
      late = routine |> Repo.reload!() |> put!(next_run_at: DateTime.add(now, -days * @day))
      assert {:missed, run} = Slots.claim(late.id, late.next_run_at, now)
      run
    end

    assert %{tell: nil} = miss.(3)
    assert %{tell: nil} = miss.(2)
    assert Repo.reload!(routine).failing_since == nil
    assert %{tell: "pending", tell_kind: "failure"} = miss.(1)
    assert %{failed_runs: 1, failing_since: %DateTime{}} = Repo.reload!(routine)
  end
end
