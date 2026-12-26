defmodule Ontic.Holds.CommandProposalTest do
  # The owner's one tap for a command an agent proposed
  # (ontic.command_routines.req.approval): what it creates, that it waits for no
  # scanner, and what the proposer hears.
  use Ontic.RuntimeCase, async: true

  @moduletag :holds

  alias Ontic.{CommandRoutines, FakeHarness, Holds, Projects, Repo, Tools}
  alias Ontic.CommandRoutines.Run
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context

  defmodule NoScan do
    @moduledoc false
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(_text, _opts), do: raise("an approval waited for the scanner")
  end

  setup do
    slug = "cedar-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: slug, slug: slug, domain: :work})
    {:ok, pm} = Projects.Lead.ensure(:owner, project)
    session = Repo.get!(Session, start!(pm))
    %{pm: pm, session: session, ctx: Context.for_session(session)}
  end

  defp propose!(ctx, args \\ %{}) do
    args = Map.merge(%{"name" => "Nightly tests", "command" => "make test"}, args)
    {:ok, %{hold_id: id}} = Tools.call(ctx, "routines.propose_command", args)
    id
  end

  defp told?(log, words) do
    eventually(fn ->
      Enum.any?(FakeHarness.prompts(log), fn prompt ->
        text = prompt["text"] || ""
        text =~ "[Ontic: routine approved]" and Enum.all?(words, &(text =~ &1))
      end)
    end)
  end

  @tag spec: "ontic.command_routines.req.approval"
  test "Approve saves the command as proposed, scans nothing and says how to try it", %{
    pm: pm,
    ctx: ctx,
    log: log
  } do
    hold_id = propose!(ctx, %{"cron" => "47 4 * * *", "retries" => 2, "tell" => "owner"})
    put_env(Ontic.Secrets, impl: NoScan)

    assert {:ok, approved} = Holds.approve(:owner, hold_id)
    assert approved.result == ~s(Approved. Created routine "Nightly tests".)

    assert %{
             script: "make test",
             cron: "47 4 * * *",
             retries: 2,
             agent_id: nil,
             domain: :work,
             enabled: true
           } = routine = CommandRoutines.get(approved.payload["routine_id"])

    assert routine.proposed_by_agent_id == pm.id
    assert approved.payload["next_run_at"] == DateTime.to_iso8601(routine.next_run_at)
    assert CommandRoutines.runs(routine.id) == []
    assert told?(log, [routine.id, "Next run at", "Start it once with routines_control"])
  end

  @tag spec: "ontic.command_routines.req.approval"
  test "Approve and run now starts it in the proposer's name", %{
    pm: pm,
    session: session,
    ctx: ctx,
    log: log
  } do
    hold_id = propose!(ctx)
    assert {:ok, approved} = Holds.approve(:owner, hold_id, run_now: true)

    assert [%Run{trigger: "agent"} = run] =
             CommandRoutines.runs(approved.payload["routine_id"])

    assert run.asked_by_agent_id == pm.id
    assert run.asked_by_session_id == session.id
    assert told?(log, ["It is running now, and you get one message when it ends."])
  end

  @tag spec: "ontic.command_routines.req.approval"
  test "a proposal that can't be saved any more keeps its hold and says why", %{
    pm: pm,
    ctx: ctx
  } do
    hold_id = propose!(ctx, %{"cron" => "47 4 * * *"})
    hold = Holds.get(hold_id)

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Broke the proposal", fn _change ->
        {:ok,
         hold
         |> Ecto.Changeset.change(payload: %{hold.payload | "cron" => "soon"})
         |> Repo.update!()}
      end)

    assert {:error, %Ecto.Changeset{errors: [cron: {message, _}]}} =
             Holds.approve(:owner, hold_id)

    assert message =~ "does not read as minute, hour, day, month and weekday"
    assert Holds.get(hold_id).status == :pending
    refute Enum.any?(CommandRoutines.list(), &(&1.proposed_by_agent_id == pm.id))
  end

  @tag spec: "ontic.command_routines.req.approval"
  test "Dismiss creates nothing and tells the proposer", %{pm: pm, ctx: ctx, log: log} do
    hold_id = propose!(ctx)
    assert {:ok, %{status: :denied}} = Holds.deny(:owner, hold_id, "Use the board")
    refute Enum.any?(CommandRoutines.list(), &(&1.proposed_by_agent_id == pm.id))

    assert eventually(fn ->
             Enum.any?(FakeHarness.prompts(log), fn prompt ->
               text = prompt["text"] || ""
               text =~ "[Ontic: routine denied]" and text =~ "Use the board"
             end)
           end)
  end
end
