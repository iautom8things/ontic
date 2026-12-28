defmodule Ontic.Evals.Acceptance do
  @moduledoc """
  Project acceptance as the evals page shows it (ontic.evals.acceptance_beside). It only reads.
  Its programs are not graded alike, and all questions run in one session, so nothing here can
  be ranked, compared or drawn as a trend.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Evals, Repo}
  alias Ontic.Evals.Run
  alias Ontic.Projects.Project

  @type shown :: %{
          project: Project.t(),
          run: Run.t(),
          passing: non_neg_integer(),
          answered: non_neg_integer(),
          graded_by: [String.t()]
        }

  @doc "The newest acceptance run of each project on each program, with who graded it."
  @spec list() :: [shown()]
  def list do
    projects =
      Repo.all(
        from p in Project,
          where:
            p.id in subquery(from r in Run, where: r.set == :acceptance, select: r.project_id),
          order_by: p.name
      )

    for project <- projects, {_harness, run} <- Evals.latest(project, :acceptance) do
      answers = [run.id] |> Evals.answers() |> Map.get(run.id, [])
      graded = answers |> Enum.map(& &1.graded_by) |> Enum.reject(&is_nil/1) |> Enum.uniq()

      %{
        project: project,
        run: run,
        passing: Evals.passing(answers),
        answered: length(answers),
        graded_by: Enum.map(graded, &to_string/1)
      }
    end
  end
end
