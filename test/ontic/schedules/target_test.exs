defmodule Ontic.Schedules.TargetTest do
  # Where a routine's message lands, for prompt and command routines alike
  # (ontic.schedules.req.tick).
  use Ontic.DataCase, async: true

  @moduletag :runtime

  alias Ontic.{CommandRoutines, Threads}
  alias Ontic.Schedules.Target

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    %{pm: pm} = Ontic.ToolsHelpers.seed!()

    {:ok, routine} =
      CommandRoutines.create(%{
        "name" => "Nightly tests",
        "script" => "true",
        "agent_id" => pm.id
      })

    {:ok, pm: pm, routine: routine}
  end

  @tag spec: "ontic.schedules.req.tick"
  @tag spec: "ontic.command_routines.req.saved_first"
  test "its own thread is made once, named after it, and again after it was archived", %{
    routine: routine
  } do
    assert {:ok, {:thread, id}} = Target.fetch(routine)
    assert %{title: "Nightly tests"} = thread = Threads.get(id)
    assert {thread.started_by, thread.owner_last_wrote_at} == {:routine, nil}
    routine = Repo.reload!(routine)
    assert Target.fetch(routine) == {:ok, {:thread, id}}

    {:ok, _archived} = Threads.archive(thread)
    assert {:ok, {:thread, other}} = Target.fetch(routine)
    assert other != id and Repo.reload!(routine).thread_id == other
  end

  @tag spec: "ontic.schedules.req.tick"
  test "the main chat needs no thread, and an agent that is gone has none", %{
    pm: pm,
    routine: routine
  } do
    assert Target.fetch(%{routine | delivery: :main_chat}) == {:ok, {:agent, pm.id}}
    assert Target.fetch(%{routine | agent_id: Ecto.UUID.generate()}) == {:error, :gone}
  end
end
