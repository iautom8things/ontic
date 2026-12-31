defmodule Ontic.Handover do
  @moduledoc """
  The handover steps the owner finishes on a project's Handover tab
  (ontic.handover). This stage builds two: their 10 eval questions and the
  archive import (`Ontic.Archive`). Stage E2 adds the source list, the
  backfill start rule and the missed question.

  Each step that waits on them has exactly one open `handover_step` pending
  item (ontic.handover.step_items_on_home): the questions under the verb
  Write while fewer than 10 are saved, the archive under Import while none is
  imported. `open_items/2` opens the missing ones, and the change that
  finishes a step settles its item. A step the owner skipped on Home stays put
  away (`skipped/0`), and can still be done on the tab. An item names the step and the project,
  never a question's text, because agents read pending items
  (ontic.handover.questions_hidden_until_acceptance).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Archive, Ledger, Pending, Repo}
  alias Ontic.Evals.Question
  alias Ontic.Pending.Item
  alias Ontic.Projects.{LeadPin, Project}

  @count 10
  @steps [:questions, :archive]
  @skipped "Skipped."
  @asks [:handover_step, :grade_run]

  @doc "How many questions make the set: #{@count}."
  @spec count() :: pos_integer()
  def count, do: @count

  @doc "The receipt of a step the owner skipped on Home, which `open_items/2` never opens again."
  @spec skipped() :: String.t()
  def skipped, do: @skipped

  @doc "Whether the project has a Handover tab: its handover_from is set."
  @spec handover?(Project.t()) :: boolean()
  def handover?(%Project{handover_from: from}), do: is_binary(from) and from != ""

  @doc "The project's numbered questions that are not marked missed, by number."
  @spec questions(Project.t()) :: %{pos_integer() => Question.t()}
  def questions(%Project{id: id}) do
    Repo.all(from q in Question, where: q.project_id == ^id and not q.missed)
    |> Map.new(&{&1.n, &1})
  end

  @doc """
  The time the set was last saved whole, once questions 1 to 10 all hold
  text, else nil.
  """
  @spec saved_at(%{pos_integer() => Question.t()}) :: DateTime.t() | nil
  def saved_at(questions) when map_size(questions) == @count,
    do: questions |> Map.values() |> Enum.map(& &1.updated_at) |> Enum.max(DateTime)

  def saved_at(_questions), do: nil

  @doc """
  Saves the questions as `actor`. `texts` maps a number from 1 to 10 (an
  integer or its string) to the field's text. A non-blank field becomes
  question n, replacing an earlier text for n; a blank field writes nothing.
  When the save leaves 10 questions written, the same change settles the
  open Write item. A save that changes nothing writes no change.

  Returns `{:ok, %{written: n, changed: n}}`.
  """
  @spec save_questions(Ledger.actor(), Project.t(), map()) :: {:ok, map()} | {:error, term()}
  def save_questions(actor, %Project{} = project, texts) do
    existing = questions(project)

    changed =
      for {n, text} <- texts,
          n = number(n),
          n in 1..@count,
          text = String.trim(text || ""),
          text != "",
          text != (existing[n] && existing[n].text),
          do: {n, text}

    # By number, so two saves at once take the rows in one order.
    changed = Enum.sort(changed)

    if changed == [] do
      {:ok, %{written: map_size(existing), changed: 0}}
    else
      actor
      |> Ledger.transact(
        "Saved #{length(changed)} eval questions for #{project.name}",
        fn change ->
          for {n, text} <- changed do
            case existing[n] do
              nil -> Repo.insert!(%Question{project_id: project.id, n: n, text: text})
              question -> question |> Ecto.Changeset.change(text: text) |> Repo.update!()
            end
          end

          written = map_size(questions(project))

          if written == @count,
            do: settle!(change, project, :questions, "Your #{@count} questions are saved.")

          {:ok, %{written: written, changed: length(changed)}}
        end
      )
      |> unwrap()
    end
  end

  defp number(n) when is_integer(n), do: n

  defp number(n) when is_binary(n) do
    case Integer.parse(n) do
      {n, ""} -> n
      _ -> nil
    end
  end

  @doc """
  Opens the missing handover_step items of a project with a handover: Write
  while fewer than 10 questions are saved, Import while no archive is
  imported. Writes nothing when each waiting step already has its item or was
  skipped, or for a project without a handover.
  """
  @spec open_items(Ledger.actor(), Project.t()) :: {:ok, [Item.t()]} | {:error, term()}
  def open_items(actor, %Project{} = project) do
    waiting = [
      questions: map_size(questions(project)) < @count,
      archive: Archive.for_project(project) == nil
    ]

    missing =
      for {step, true} <- waiting,
          items(project, step) == [],
          not skipped?(project, step),
          do: step

    if handover?(project) and missing != [] do
      actor
      |> Ledger.transact("Opened the handover steps for #{project.name}", fn _change ->
        {:ok, Enum.map(missing, &Pending.open!(actor, item(project, &1)))}
      end)
      |> unwrap()
    else
      {:ok, []}
    end
  end

  @doc """
  `items` without the handover steps and runs to grade of a project that another machine leads:
  that machine asks for them (ontic.agents.lead_stands_down). They stay open, so they are asked
  here again once this machine leads.
  """
  @spec asked_here([Item.t()]) :: [Item.t()]
  def asked_here(items) do
    if Enum.any?(items, &(&1.kind in @asks)) do
      elsewhere = LeadPin.led_elsewhere()
      Enum.reject(items, &(&1.kind in @asks and &1.project_id in elsewhere))
    else
      items
    end
  end

  defp item(project, :questions) do
    %{
      kind: :handover_step,
      summary: "Write your #{@count} questions for #{project.name}.",
      refs: %{"project_id" => project.id, "step" => "questions"},
      offers: ["write"],
      project_id: project.id
    }
  end

  defp item(project, :archive) do
    %{
      kind: :handover_step,
      summary: "Import #{project.handover_from}'s conversation for #{project.name}.",
      refs: %{"project_id" => project.id, "step" => "archive"},
      offers: ["import"],
      project_id: project.id
    }
  end

  @doc "The open handover_step items of a project, for one step or all, oldest first."
  @spec items(Project.t(), atom() | nil) :: [Item.t()]
  def items(%Project{id: id}, step \\ nil) do
    query =
      from i in Item,
        where: i.kind == :handover_step and i.status == :open and i.project_id == ^id,
        order_by: [asc: i.inserted_at]

    Repo.all(if step in @steps, do: of_step(query, step), else: query)
  end

  defp skipped?(%Project{id: id}, step) do
    query =
      from i in Item,
        where: i.kind == :handover_step and i.status == :settled and i.project_id == ^id,
        where: i.receipt == @skipped

    query |> of_step(step) |> Repo.exists?()
  end

  defp of_step(query, step),
    do: from(i in query, where: fragment("?->>'step' = ?", i.refs, ^to_string(step)))

  @doc "Settles the step's open items inside the running ledger change."
  @spec settle!(Ledger.Change.t(), Project.t(), atom(), String.t()) :: [Item.t()]
  def settle!(change, project, step, receipt) do
    for item <- items(project, step), do: Pending.settle!(change, item, receipt)
  end

  defp unwrap({:ok, {_change, result}}), do: {:ok, result}
  defp unwrap({:error, _reason} = error), do: error
end
