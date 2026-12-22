defmodule Ontic.Bw.Normalize do
  @moduledoc "Normalizes Beadwork's issue JSON and JSON Lines exports."

  @doc "Reads a JSON Lines export. An empty export has no tickets."
  def export(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, tickets} ->
      case Jason.decode(line) do
        {:ok, %{"id" => id} = ticket} when is_binary(id) ->
          {:cont, {:ok, [ticket(ticket) | tickets]}}

        _ ->
          {:halt, {:error, "The board export contains an invalid ticket."}}
      end
    end)
    |> case do
      {:ok, tickets} -> {:ok, Enum.reverse(tickets)}
      error -> error
    end
  end

  @doc "Uses the same field names for exports and ticket reads."
  def ticket(%{"id" => id} = ticket) do
    parent =
      Enum.find_value(ticket["dependencies"] || [], fn
        %{"type" => "parent-child", "issue_id" => ^id, "depends_on_id" => parent} -> parent
        _ -> nil
      end)

    ticket
    |> rename("issue_type", "type")
    |> rename("created_at", "created")
    |> rename("owner", "assignee")
    |> Map.put_new("parent", parent)
    |> Map.update("comments", [], fn comments ->
      Enum.map(comments || [], &rename(&1, "created_at", "timestamp"))
    end)
  end

  defp rename(map, from, to) do
    case Map.pop(map, from) do
      {nil, map} -> map
      {value, map} -> Map.put_new(map, to, value)
    end
  end
end
