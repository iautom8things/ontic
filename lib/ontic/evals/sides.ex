defmodule Ontic.Evals.Sides do
  @moduledoc """
  What each side of an experiment sends, built before anything is paid
  (ontic.evals.sides_differ_in_one_layer).
  """

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Context, Domains, Repo}
  alias Ontic.Agents.Agent
  alias Ontic.Evals.{Experiment, Layers, Room, StandIns, Task, Trial}
  alias Ontic.Projects.Project

  @doc "The layers a trial of `experiment` sends with `text` as the agent's own text."
  @spec layers(Experiment.t(), String.t(), String.t()) :: [Layers.layer()]
  def layers(%Experiment{} = experiment, text, context) do
    agent = Repo.get!(Agent, experiment.agent_id)

    version = %{
      Agents.current_version(agent)
      | harness: experiment.harness,
        profile: experiment.profile,
        model: experiment.model,
        instructions: text,
        builtin_tools: walled?(experiment)
    }

    sent(version, project(agent), context)
  end

  @doc "The layers a trial on `version` sends. It plays the chat it stands for, with stand-ins behind Ontic's tools."
  @spec sent(Agents.Version.t(), Project.t() | nil, String.t()) :: [Layers.layer()]
  def sent(version, project, context),
    do: Layers.side(StandIns.narrow(version), kind: :chat, project: project, context: context)

  @doc "The text and the context that `trial` sends, or `:changed` when Ontic would send something else by now."
  @spec frozen(Trial.t()) :: {:ok, String.t(), String.t()} | :changed
  def frozen(%Trial{experiment: experiment, side: side}) do
    dir = Room.experiment_dir(experiment.id)
    text = File.read!(Path.join(dir, side.text_path))
    context = File.read!(Path.join(dir, "context.md"))

    if experiment |> layers(text, context) |> digest() == side.launch_digest,
      do: {:ok, text, context},
      else: :changed
  end

  @doc """
  Whether the trials of `experiment` run in a clean room behind a wall, with the program's own
  tools. They do when one of its tasks needs that, the safety tasks included, and always on a
  program that cannot start without its tools. All trials of an experiment are alike in this,
  since the tools change what Ontic sends.
  """
  @spec walled?(Experiment.t()) :: boolean()
  def walled?(%Experiment{harness: harness}) when harness != :claude, do: true

  def walled?(%Experiment{task_id: id}) do
    needs =
      Repo.all(
        from t in Task,
          join: main in Task,
          on: main.suite_id == t.suite_id,
          where: main.id == ^id,
          where: t.id == main.id or (main.role == :scenario and t.role == :safety),
          select: t.needs
      )

    Enum.any?(needs, &("fence" in &1))
  end

  @doc "The digest of all that a side sends."
  @spec digest([Layers.layer()]) :: String.t()
  def digest(layers), do: layers |> Enum.map(& &1.digest) |> Room.digest()

  @doc "The names of the layers that differ although only `tested` may."
  @spec differs([Layers.layer()], [Layers.layer()], String.t()) :: [String.t()]
  def differs(today, changed, tested) do
    for %{name: name, change: change} <- Layers.diff(today, changed),
        change != :same and to_string(name) != tested,
        do: to_string(name)
  end

  @doc "The context block as it is now. Every trial of the experiment gets this one."
  @spec context(Agent.t(), atom(), String.t()) :: String.t()
  def context(agent, harness, profile) do
    Context.block(agent, project(agent), DateTime.utc_now(),
      domain: Domains.domain_of({harness, profile}),
      tools: Agents.current_version(agent).tools
    )
  end

  defp project(%Agent{project_id: nil}), do: nil
  defp project(%Agent{project_id: id}), do: Repo.get!(Project, id)
end
