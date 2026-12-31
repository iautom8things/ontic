defmodule OnticWeb.Studio.Pages do
  @moduledoc """
  What each page of the Studio shows, read at once from its source. `OnticWeb.StudioLive` draws
  this machine's with it, and `OnticWeb.LinkedEvals` sends the same to a linked machine.
  """

  @type action :: :index | :show | :pair

  @doc "Where the experiments come from: `OnticWeb.Studio.Source`, or a test's example."
  @spec source() :: module()
  def source, do: Application.get_env(:ontic, :studio_source, OnticWeb.Studio.Source)

  @doc """
  The list with the trends, one experiment, or one pair of its runs, by the page's own
  `params`. Nil when that is not there.
  """
  @spec read(action(), map()) :: map() | nil
  def read(:index, _params), do: %{experiments: source().experiments(), trends: source().trends()}

  def read(:show, %{"id" => id}),
    do: with(%{} = experiment <- source().experiment(id), do: %{experiment: experiment})

  def read(:pair, %{"id" => id, "task" => task_id, "n" => n} = params) do
    with %{} = experiment <- source().experiment(id),
         %{} = task <- Enum.find(experiment.tasks, &(&1.id == task_id)),
         {n, ""} <- Integer.parse(n),
         [_, _] = sides <- sides(experiment.sides, params),
         [%{steps: _}, %{steps: _}] = runs <-
           Enum.map(sides, &source().run(id, task_id, &1.key, n)) do
      judges =
        if experiment.question == "setup" and task.kind == :main,
          do: source().judges(id, task_id, n),
          else: []

      %{experiment: experiment, task: task, n: n, sides: sides, runs: runs, judges: judges}
    else
      _ -> nil
    end
  end

  # Two sides of the owner's setup are always both. Of several programs, the
  # address names two.
  defp sides([_, _] = sides, _params), do: sides

  defp sides(sides, params) do
    left = Enum.find(sides, hd(sides), &(&1.key == params["left"]))
    others = List.delete(sides, left)
    [left, Enum.find(others, hd(others), &(&1.key == params["right"]))]
  end
end
