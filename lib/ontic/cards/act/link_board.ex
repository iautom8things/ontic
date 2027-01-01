defmodule Ontic.Cards.Act.LinkBoard do
  @moduledoc """
  The owner's tap on a card links a ticket board to the project of the thread that asks, as Link
  board on the project's Board tab does (`Ontic.Projects.BoardLinks.link/3`), with its refusals.

  Every agent may offer it for its own project. One on a work login offers work boards alone, and
  a personal one is as unknown to it as one that does not exist.
  """
  @behaviour Ontic.Cards.Act

  alias Ontic.Cards.Act
  alias Ontic.Projects
  alias Ontic.Projects.{BoardLinks, Project}
  alias Ontic.Tools.Context

  @impl Act
  def offer(args, ctx) do
    with {:ok, project} <- own_project(ctx),
         {:ok, board} <- named(args["board"], project, ctx) do
      act = %{
        "do" => "link_board",
        "project" => project.id,
        "slug" => board.slug,
        "board" => board.name,
        "line" => line(project, board),
        "doing" => "Linking the board #{board.name}"
      }

      with :ok <- check(act), do: {:ok, act}
    end
  end

  defp own_project(%{session: %{project_id: nil}}),
    do: {:error, "This thread is in no project, so there is none to link a board to."}

  defp own_project(ctx), do: Context.session_project(ctx)

  defp named(name, project, ctx) do
    boards = for {board, _link} <- boards(project), theirs?(board, ctx), do: board

    cond do
      name in [nil, ""] ->
        {:error, "Name the board to link in board."}

      board =
          Enum.find(boards, &(name in [&1.path, &1.slug])) ||
            Enum.find(boards, &(&1.name == name)) ->
        {:ok, board}

      boards == [] ->
        {:error, "#{name}: no such board. There is none to link."}

      true ->
        {:error, "#{name}: no such board. There are #{Enum.map_join(boards, ", ", & &1.slug)}."}
    end
  end

  defp theirs?(board, %{scope: {:agent, :work}}), do: board.domain == :work
  defp theirs?(_board, _ctx), do: true

  defp line(project, board) do
    "Ontic links the board #{board.name} to the project #{project.name}. Its page shows the tickets, " <>
      "and its agents can read and change them#{also(project, board)}. No agent stops. " <>
      "Unlink on the project's Board tab takes it back."
  end

  # An agent of a personal project can run on a work login (`Ontic.Bw.allow_path/2`).
  defp also(%{domain: :personal}, %{domain: :personal}), do: ", also those on a work login"
  defp also(_project, _board), do: ""

  @impl Act
  def check(act) do
    with {:ok, project, _board, link} <- find(act) do
      case link do
        :free -> :ok
        :linked -> {:error, "#{project.name} already has the board #{act["board"]}."}
        {:refused, why} -> {:error, why}
      end
    end
  end

  @impl Act
  def start(act) do
    with {:ok, project, board, _link} <- find(act) do
      case BoardLinks.link(project, board.path, by: :owner) do
        {:ok, _link} -> :ok
        {:error, {:refused, why}} -> {:error, why}
        {:error, _why} -> {:error, not_linked(act)}
      end
    end
  end

  @impl Act
  def stand(act, _answer) do
    with {:ok, project, board, link} <- find(act) do
      if link == :linked,
        do: {:done, "#{board.name} is linked to #{project.name}.", path(project)},
        else: {:error, not_linked(act)}
    end
  end

  defp path(project), do: "/projects/#{project.slug}?tab=tickets"

  defp not_linked(act), do: "Could not link #{act["board"]}. Try again."

  defp find(%{"project" => id, "slug" => slug, "board" => name}) do
    with %Project{} = project <- Projects.get(id, as: :owner),
         {board, link} <-
           Enum.find(boards(project), fn {board, _link} ->
             {board.slug, board.name} == {slug, name}
           end) do
      {:ok, project, board, link}
    else
      nil -> {:error, "The board #{name} or its project is not there any more."}
    end
  end

  # What Link board offers and refuses, and what the project has already.
  defp boards(project) do
    own = BoardLinks.for_project(project)

    others =
      for %{board: board} = other <- BoardLinks.available_to_link(project, own),
          do: {board, if(other.allowed?, do: :free, else: {:refused, other.reason})}

    Enum.map(own, &{&1, :linked}) ++ others
  end
end
