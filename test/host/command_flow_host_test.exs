defmodule Ontic.Host.CommandFlowHostTest do
  # A command routine the whole way with a real process: a save, its slot, the run, what
  # it wrote and one message in the inbox of the agent that hears it.
  use Ontic.RuntimeCase, async: true

  alias Ontic.{CommandRoutines, CommandWorld, Repo, ToolsHelpers}
  alias Ontic.CommandRoutines.{Exec, Run}
  alias Ontic.Jobs.CommandTick
  alias Ontic.Runtime.Inbox

  @moduletag :host
  @moduletag timeout: 60_000

  setup do
    put_env(Ontic.Watches, ready: true)
    put_env(:start_background, true)

    put_env(Ontic.CommandRoutines, exec: Exec, runner: [tick: 1, grace: 3, last: 1])
  end

  # The routine's slot has come. Its tick runs as Oban would run it.
  defp slot!(routine) do
    due = %{DateTime.add(DateTime.utc_now(), -5) | microsecond: {0, 6}}
    routine |> Repo.reload!() |> Ecto.Changeset.change(next_run_at: due) |> Repo.update!()
    %{changes: %{args: args}} = CommandTick.job(routine.id, due)
    assert CommandTick.perform(%Oban.Job{args: args}) == :ok

    [%{trigger: "scheduled", scheduled_for: ^due} = run | _older] =
      CommandRoutines.runs(routine.id)

    on_exit(fn -> CommandWorld.stop(run.id) end)
    assert eventually(fn -> not Run.open?(Repo.reload!(run)) end, 20_000)
    Repo.reload!(run)
  end

  @tag spec: "ontic.command_routines.req.runner"
  @tag spec: "ontic.command_routines.req.quiet"
  @tag spec: "ontic.command_routines.req.told_once"
  test "a slot runs the saved script, and its agent gets one message with what it wrote", %{
    seeded: s
  } do
    pm = ToolsHelpers.session!(s.pm)
    dir = Ontic.TestTmp.dir!("command-flow")

    {:ok, routine} =
      CommandRoutines.create(%{
        "name" => "Nightly tests",
        "script" => """
        echo "checking for $WHO"
        [ ! -e failed ] || echo "3 suites failed" >> "${ONTIC_RESULT:-/dev/null}"
        """,
        "folder" => dir,
        "environment" => "WHO=the team",
        "cron" => "47 4 * * *",
        "agent_id" => s.pm.id,
        "delivery" => "main_chat",
        "instruction" => "Fix it if it is ours."
      })

    # A quiet night is recorded and starts nothing.
    quiet = slot!(routine)
    assert %{outcome: "ok", exit_code: 0, last_line: "checking for the team"} = quiet
    assert %{result: nil, tell: nil} = quiet
    assert %{success: 0, failure: 0} = Oban.drain_queue(queue: :delivery)

    File.touch!(Path.join(dir, "failed"))
    loud = slot!(routine)
    assert %{outcome: "ok", tell: "pending", tell_kind: "result"} = loud
    assert %{success: 1} = Oban.drain_queue(queue: :delivery)

    assert [%{text: text, message_id: message_id}] = Inbox.waiting(pm.id)
    assert message_id == Run.message_id(loud)
    assert text =~ ~r/\A\[Ontic: command routine "Nightly tests"\. Not from /
    assert text =~ "asked you to: Fix it if it is ours."
    assert text =~ "\n~~~~\n3 suites failed\n~~~~\n"
    assert text =~ "routines_read with run_id #{loud.id}"
    assert %{tell: "sent"} = Repo.reload!(loud)

    # The same words again are no news.
    assert %{tell: "same"} = slot!(routine)
    assert %{success: 0, failure: 0} = Oban.drain_queue(queue: :delivery)
    assert [_one] = Inbox.waiting(pm.id)
    assert length(CommandRoutines.runs(routine.id)) == 3
  end
end
