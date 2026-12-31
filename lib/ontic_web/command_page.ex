defmodule OnticWeb.CommandPage do
  @moduledoc """
  What the page of a command routine shows (ontic.web.shell.req.command_routine_page), read for
  `OnticWeb.CommandRoutineLive` here and, through `OnticWeb.LinkedSchedules`, on a linked machine.
  """
  alias Ontic.{Agents, CommandRoutines}
  alias Ontic.Agents.Icon
  alias Ontic.CommandRoutines.{Log, Routine, Run}
  alias Ontic.Ops.Quiet

  @shown_runs 50
  @live_lines 200
  @ended_lines 500
  @most_lines 2_000

  @type page :: %{
          routine: Routine.t(),
          runs: [Run.t()],
          run: Run.t() | nil,
          gone?: boolean(),
          usual_ms: non_neg_integer() | nil,
          people: %{String.t() => %{name: String.t(), mark: term()}},
          paused_by: String.t() | nil,
          updating?: boolean()
        }

  @doc """
  The routine `id` with its newest runs, the picked run or else the newest, and the end of that
  run's log, with `earlier?` a longer one. nil when the routine is gone.
  """
  @spec read(String.t(), String.t() | nil, boolean()) :: {page(), Log.tail() | nil} | nil
  def read(id, run_id, earlier?) do
    with %Routine{} = routine <- CommandRoutines.get(id) do
      runs = Map.get(CommandRoutines.recent_runs([id], @shown_runs), id, [])
      run = picked(routine, run_id, runs)

      page = %{
        routine: routine,
        runs: runs,
        run: run,
        # A link in an old message can outlive its run.
        gone?: run_id != nil and (run == nil or run.id != run_id),
        usual_ms: CommandRoutines.usual_ms(id),
        people: people(routine, List.wrap(run) ++ runs),
        paused_by: paused_by(routine),
        updating?: Quiet.draining?()
      }

      {page, run && tail(run, earlier?)}
    end
  end

  defp picked(%Routine{id: id}, run_id, runs) do
    case run_id && CommandRoutines.get_run(run_id) do
      %Run{routine_id: ^id} = run -> run
      _none -> if newest = List.first(runs), do: CommandRoutines.get_run(newest.id)
    end
  end

  defp people(routine, runs) do
    ids = [
      routine.agent_id,
      routine.proposed_by_agent_id | Enum.map(runs, & &1.asked_by_agent_id)
    ]

    ids
    |> Enum.reject(&is_nil/1)
    |> Agents.by_ids()
    |> Map.new(fn {id, agent} -> {id, %{name: agent.name, mark: Icon.mark_for(agent)}} end)
  end

  defp paused_by(%Routine{paused_by: slug}) when slug in [nil, "owner"], do: nil

  defp paused_by(%Routine{paused_by: slug}),
    do: if(agent = Agents.get(slug), do: agent.name, else: slug)

  @doc "The end of the log of `run`."
  @spec tail(Run.t(), boolean()) :: Log.tail()
  def tail(run, earlier?), do: Log.tail(log_run(run), lines(run, earlier?))

  defp lines(_run, true), do: @most_lines
  defp lines(run, false), do: if(Run.open?(run), do: @live_lines, else: @ended_lines)

  @doc "The run with the try whose log there is. One that waits for its next try has none of it yet."
  @spec log_run(Run.t()) :: Run.t()
  def log_run(run),
    do: if(Run.state(run) == :waiting, do: %{run | attempt: run.attempt - 1}, else: run)
end
