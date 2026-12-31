defmodule Ontic.Attention.Commands do
  @moduledoc """
  The Waiting on you rows of command routines (ontic.command_routines.req.home):
  one for a routine that fails, and one for what a run said when it waits for the
  owner or did not reach its agent. A routine has one row, so a failure carries the
  text that waits, and a newer text takes the place of an older one.

  A failure's row id holds the start of its streak, so each streak alerts once.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Attention.Row
  alias Ontic.CommandRoutines.{Limits, Routine, Run}
  alias Ontic.Repo

  @told ~w(home failed)
  @failures ~w(failed timed_out)
  @title_characters 120

  # Every page reads these rows, so scripts and environments stay in the database.
  @routine_fields [
    :id,
    :name,
    :agent_id,
    :project_id,
    :domain,
    :last_success_at,
    :failing_since,
    :failed_runs,
    :missed_runs,
    :failure_told_at
  ]
  @run_fields [
    :id,
    :routine_id,
    :asked_by_agent_id,
    :started_at,
    :finished_at,
    :outcome,
    :exit_code,
    :reason,
    :last_line,
    :result,
    :tell,
    :tell_kind,
    :tell_note,
    :tell_error
  ]

  @type read :: %{
          failing: [Routine.t()],
          failed: %{String.t() => Run.t()},
          said: [{Run.t(), Routine.t()}]
        }

  @doc """
  The routines whose failure waits at `now`: not paused, and not put away in this
  streak or put away too long ago.
  """
  @spec failing(DateTime.t()) :: Ecto.Query.t()
  def failing(now) do
    again = DateTime.add(now, -Limits.tell_again_days(), :day)

    from c in Routine,
      where: c.enabled and is_nil(c.deleted_at) and not is_nil(c.failing_since),
      where:
        is_nil(c.failure_seen_at) or c.failure_seen_at < c.failing_since or
          c.failure_seen_at <= ^again
  end

  @doc "The runs whose text waits for the owner, before the newest of each routine is picked."
  @spec unseen() :: Ecto.Query.t()
  def unseen, do: from(r in Run, where: r.tell in @told and is_nil(r.seen_at))

  @doc "What `rows/2` needs, as of `now`."
  @spec read(DateTime.t()) :: read()
  def read(now) do
    routines = from c in failing(now), select: struct(c, ^@routine_fields)
    failing = Repo.all(routines)
    %{failing: failing, failed: newest_failed(failing), said: said()}
  end

  # The newest of all told runs, seen or not: putting it away never brings up an
  # older one.
  defp said do
    newest =
      from(r in Run, where: r.tell in @told)
      |> Repo.newest([:routine_id], desc: :finished_at, desc: :id)

    Repo.all(
      from r in unseen(),
        join: c in Routine,
        on: c.id == r.routine_id and is_nil(c.deleted_at),
        where: r.id in subquery(newest),
        select: {struct(r, ^@run_fields), struct(c, ^@routine_fields)}
    )
  end

  defp newest_failed([]), do: %{}

  defp newest_failed(routines) do
    ids = Enum.map(routines, & &1.id)

    newest =
      from(r in Run,
        where: r.routine_id in ^ids and r.outcome in @failures and r.trigger != "test"
      )
      |> Repo.newest([:routine_id], desc: :finished_at, desc: :id)

    from(r in Run, where: r.id in subquery(newest), select: struct(r, ^@run_fields))
    |> Repo.all()
    |> Map.new(&{&1.routine_id, &1})
  end

  @doc "The rows of what `read/1` found. `names` holds the agents by id."
  @spec rows(read(), %{String.t() => map()}) :: [Row.t()]
  def rows(%{failing: failing, failed: failed, said: said}, names) do
    texts = Map.new(said, fn {run, routine} -> {routine.id, run} end)
    failing_ids = MapSet.new(failing, & &1.id)

    Enum.map(failing, &failure_row(&1, failed[&1.id], texts[&1.id], names)) ++
      for {run, routine} <- said,
          not MapSet.member?(failing_ids, routine.id),
          do: result_row(run, routine, names)
  end

  # `run` is the failed run, or nil when the streak is runs that never ran, and
  # `said` the run whose text the row carries.
  defp failure_row(routine, run, said, names) do
    missed? = routine.missed_runs >= Limits.missed_in_a_row()

    %Row{
      id: Row.dom_id(["command-fail", routine.id, DateTime.to_unix(routine.failing_since)]),
      group: :retry,
      kind: :failed_command,
      source: :ontic,
      title: routine.name <> if(missed?, do: " has not run", else: " failed"),
      action: :retry,
      at: routine.failing_since,
      who: %{tile: :command},
      data: %{
        routine: routine,
        run: if(missed?, do: nil, else: run),
        said: said,
        agent: agent(routine.agent_id, names),
        reader: said && reader(said, routine, names),
        reader_id: said && reader_id(said, routine)
      }
    }
  end

  defp result_row(run, routine, names) do
    {headline, _rest} = split(run.result)

    %Row{
      id: Row.dom_id(["command-result", run.id]),
      group: :thumbs_up,
      kind: :command_result,
      source: :ontic,
      title: headline || "#{routine.name} #{ended(Run.state(run))}",
      action: :dismiss,
      at: run.finished_at,
      who: %{tile: :command},
      data: %{
        routine: routine,
        run: run,
        reader: reader(run, routine, names),
        reader_id: reader_id(run, routine)
      }
    }
  end

  defp ended(:ok), do: "finished"
  defp ended(state) when state in [:failed, :timed_out], do: "failed"
  defp ended(_state), do: "ended"

  # Who a run's message is for: the agent that started it, else the routine's.
  defp reader(run, routine, names), do: run |> reader_id(routine) |> agent(names)

  defp reader_id(%Run{tell_kind: "asked", asked_by_agent_id: id}, _routine), do: id
  defp reader_id(_run, routine), do: routine.agent_id

  defp agent(nil, _names), do: nil

  defp agent(id, names) do
    case names[id] do
      %{name: name} -> name
      nil -> "Unknown agent"
    end
  end

  @doc """
  A result as its headline and the text under it: the first line without a Markdown
  heading's marks, then the rest. A first line too long for a title is cut there and
  stays whole in the text. No result has no headline.
  """
  @spec split(String.t() | nil) :: {String.t() | nil, String.t()}
  def split(nil), do: {nil, ""}

  def split(text) do
    text = String.trim(text)
    [first | rest] = String.split(text, "\n", parts: 2)
    headline = first |> String.replace(~r/\A#+\s+/, "") |> String.trim()

    cond do
      headline == "" ->
        {nil, text}

      String.length(headline) > @title_characters ->
        {cut(headline), text}

      true ->
        {headline, rest |> Enum.join() |> String.trim_leading("\n") |> String.trim_trailing()}
    end
  end

  defp cut(headline), do: String.slice(headline, 0, @title_characters - 1) <> "…"
end
