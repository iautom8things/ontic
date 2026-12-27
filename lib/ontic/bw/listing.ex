defmodule Ontic.Bw.Listing do
  @moduledoc """
  The filters, the order and the counts of /tickets, over the boards here. The page reads it
  for this machine, and `Ontic.Bw.Linked` for a linked machine that asks.
  """
  alias Ontic.Bw.Workbench

  @filters ~w(status priority type label q sort)

  @doc "The filters a listing takes, as the page's address names them."
  @spec filters() :: [String.t()]
  def filters, do: @filters

  @doc """
  The tickets on `boards` that match `filters`, in order. `total` counts them, `closed`
  the closed ones that match but for the status, and `types` and `labels` are what the
  boards have to filter by.
  """
  @spec read([map()], map()) :: %{
          rows: [Workbench.row()],
          total: non_neg_integer(),
          closed: non_neg_integer(),
          types: [String.t()],
          labels: [String.t()]
        }
  def read(boards, filters) do
    all = Enum.flat_map(boards, &Workbench.board_rows/1)
    matches = Enum.filter(all, &matches?(&1.ticket, filters))
    rows = matches |> Enum.filter(&status?(&1, filters["status"])) |> sort(filters["sort"])

    %{
      rows: rows,
      total: length(rows),
      closed: Enum.count(matches, &(&1.ticket["status"] == "closed")),
      types: all |> Enum.map(& &1.ticket["type"]) |> present(),
      labels: boards |> Enum.flat_map(& &1.labels) |> present()
    }
  end

  defp present(values),
    do: values |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()

  @doc "Rows of any machine in the order `sort` names, the last updated first unless it names one."
  @spec sort([map()], String.t() | nil) :: [map()]
  def sort(rows, "title"), do: Enum.sort_by(rows, &sort_key("title", &1), :asc)
  def sort(rows, sort), do: Enum.sort_by(rows, &sort_key(sort, &1), :desc)

  defp sort_key("priority", %{board: board, ticket: ticket}),
    do: {-Workbench.priority_number(ticket), ticket["updated_at"], board.slug, ticket["id"]}

  defp sort_key("title", %{board: board, ticket: ticket}),
    do: {String.downcase(title(ticket["title"])), board.slug, ticket["id"]}

  defp sort_key(_sort, %{board: board, ticket: ticket}),
    do: {ticket["updated_at"] || ticket["created"] || "", board.slug, ticket["id"]}

  defp title(title) when title in [nil, ""], do: "Untitled ticket"
  defp title(title), do: title

  defp matches?(ticket, filters) do
    query = String.downcase(String.trim(filters["q"] || ""))

    equal?(filters["priority"], priority(ticket)) and
      equal?(filters["type"], ticket["type"]) and
      (is_nil(filters["label"]) or filters["label"] in ticket["labels"]) and
      (query == "" or String.contains?(ticket["search_text"], query) or
         Enum.any?(ticket["labels"], &String.contains?(String.downcase(&1), query)))
  end

  defp equal?(filter, value), do: is_nil(filter) or filter == value

  defp priority(ticket) do
    case Workbench.priority_number(ticket) do
      5 -> nil
      n -> Integer.to_string(n)
    end
  end

  defp status?(_row, "all"), do: true
  defp status?(row, "blocked"), do: Workbench.blocked?(row)
  defp status?(%{ticket: ticket}, "needs-you"), do: Ontic.Attention.Bw.waiting?(ticket)

  defp status?(%{ticket: ticket}, status) when status in ~w(open in_progress deferred closed),
    do: ticket["status"] == status

  defp status?(%{ticket: ticket}, _status), do: ticket["status"] in ~w(open in_progress)
end
