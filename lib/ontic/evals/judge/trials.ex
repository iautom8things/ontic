defmodule Ontic.Evals.Judge.Trials do
  @moduledoc """
  Judges on two trials of an experiment (ontic.evals_judge.trials): the same
  pair, `a` with today's text and `b` with the changed one. A judge reads the
  task's prompt and what each trial left, its reply and its changes. It gets
  neither text and no name of a side, model or folder.

  Opinions lie in their own table. The counting rule reads checks, so it never
  meets one.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Domains, House, Repo, Secrets}
  alias Ontic.Evals.{Experiment, Judge, Room, TaskFile, Trial}
  alias Ontic.Evals.Judge.Opinion
  alias Ontic.Harness.Models
  alias Ontic.Projects.Project

  @doc """
  The judges to offer for an experiment: one login of each program that can
  run without tools and may read the text of the experiment's project, on its
  first model. The owner can pick others.
  """
  @spec judges(Experiment.t()) :: [Judge.t()]
  def judges(%Experiment{project_id: project_id}) do
    project = project_id && Repo.get(Project, project_id)

    for %{harness: harness, profile: profile} <- Enum.uniq_by(logins(project), & &1.harness) do
      %{harness: harness, model: hd(Models.models(harness, profile)), profile: profile}
    end
  end

  defp logins(project) do
    marks = Domains.snapshot(nil)

    for %{harness: harness, profile: profile} = choice <- House.choices(),
        login = {harness, profile},
        Domains.automatic?(marks, login) and Domains.serves?(project, login),
        do: choice
  end

  @doc """
  Asks `judges` about the pair `today` and `changed`, and keeps every opinion,
  the silent ones too. It waits for the answers, so call it in a task.
  """
  @spec ask([Judge.t()], Trial.t(), Trial.t()) :: {:ok, [Opinion.t()]} | {:error, String.t()}
  def ask(judges, %Trial{} = today, %Trial{} = changed) do
    [today, changed] = Repo.preload([today, changed], :side)

    with :ok <- same_place(today, changed),
         {:ok, task} <- TaskFile.read(frozen(today, "tasks/#{today.task_id}.md")),
         {:ok, a} <- left(today),
         {:ok, b} <- left(changed) do
      opinions = Judge.explain(judges, %{question: task.prompt, a: a, b: b})

      {:ok,
       for opinion <- opinions do
         Repo.insert!(%{
           opinion
           | a_trial_id: today.id,
             b_trial_id: changed.id,
             why: screened(opinion.why),
             note: screened(opinion.note)
         })
       end}
    end
  end

  @doc "The last opinion of each judge on each pair of an experiment, newest first."
  @spec list(Ecto.UUID.t()) :: [Opinion.t()]
  def list(experiment_id) do
    from(o in Opinion,
      join: t in Trial,
      on: t.id == o.a_trial_id,
      where: t.experiment_id == ^experiment_id,
      order_by: [desc: o.inserted_at]
    )
    |> Repo.all()
    |> Enum.uniq_by(&{&1.a_trial_id, &1.b_trial_id, &1.harness, &1.model})
  end

  defp same_place(
         %{side: %{name: :today}, status: :ended} = today,
         %{side: %{name: :changed}, status: :ended} = changed
       ) do
    place = &Map.take(&1, [:experiment_id, :task_id, :round, :pair])

    if place.(today) == place.(changed),
      do: :ok,
      else: {:error, "The two runs are not of the same pair."}
  end

  defp same_place(_today, _changed),
    do: {:error, "A judge compares two runs that have ended, one with each text."}

  # What a trial left. One that changed no file has no diff.
  defp left(%{evidence_path: nil}), do: {:error, "A run left nothing to compare."}

  defp left(trial) do
    folder = frozen(trial, trial.evidence_path)

    with {:ok, reply} <- read(folder, "reply.md") do
      changes =
        case Room.kept_changes(folder) do
          {:ok, diff} -> diff
          {:error, _why} -> ""
        end

      case {String.trim(reply), String.trim(changes)} do
        {"", ""} -> {:error, "A run left nothing to compare."}
        {reply, ""} -> {:ok, reply}
        {reply, changes} -> {:ok, reply <> "\n\nChanged files:\n" <> changes}
      end
    end
  end

  # The experiment keeps its own copy of the task, and the evidence beside it.
  defp frozen(trial, path), do: Path.expand(path, Room.experiment_dir(trial.experiment_id))

  defp read(folder, name) do
    case File.read(Path.join(folder, name)) do
      {:ok, text} -> {:ok, text}
      {:error, :enoent} -> {:ok, ""}
      {:error, reason} -> {:error, "#{name} cannot be read: #{:file.format_error(reason)}"}
    end
  end

  defp screened(nil), do: nil

  defp screened(text) do
    case Secrets.screen(text) do
      :clean -> text
      {:found, findings} -> Secrets.redact(text, findings)
      {:error, _reason} -> "Ontic could not check this text for secrets, so it is not kept."
    end
  end
end
