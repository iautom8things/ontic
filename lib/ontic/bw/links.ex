defmodule Ontic.Bw.Links do
  @moduledoc "A companion holds tickets privately. Its worker still checks out the selected project."
  alias Ontic.Projects

  def companion(project_id), do: Path.join([Ontic.Paths.state_dir(), "boards", project_id])

  def owner(board) do
    board = Path.expand(board)
    id = Path.basename(board)

    with true <- board == companion(id),
         {:ok, _} <- Ecto.UUID.cast(id),
         %{} = project <- Projects.get(id, as: :owner),
         true <-
           Enum.any?(
             Projects.BoardLinks.for_project(project),
             &(&1.path == board and &1.explicit?)
           ) do
      project
    else
      _ -> nil
    end
  end
end
