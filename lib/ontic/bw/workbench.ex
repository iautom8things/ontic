defmodule Ontic.Bw.Workbench do
  @moduledoc """
  The one ticket query behind /tickets, a project's Board tab and the quick
  drawer (ontic.web.project.req.bw_workbench).

  `snapshot/1` reads each board once from the index (`Ontic.Bw.Store`, ETS),
  builds a by-id map per board and computes every ticket's open blockers
  from it, so a read is O(N+E) in tickets and dependencies. A blocker no
  board row knows still counts as open. It also says whether a board is
  still loading (`warming?`) or failed (`failures`), so an empty list never
  pretends a board has nothing.

  `query/2` filters and sorts a snapshot for one view:

    * `:recent`: changed within the window (1h, 4h, 24h, 7d or all), newest first;
    * `:in_progress`: in progress;
    * `:ready`: open, with no open blocker and no deferral past today;
    * `:blocked`: not closed, with an open blocker;
    * `:all`: every active ticket, or the status picked;
    * `:on_screen`: the tickets `resolve_refs/2` found, in the order seen.

  Times parse with `DateTime.from_iso8601/1` and a deferral's date with
  `Date.from_iso8601/1` against `Ontic.Stamp.today/0`, never as strings.
  """
  alias Ontic.Bw.Store
  alias Ontic.Stamp

  @views [:on_screen, :recent, :in_progress, :ready, :blocked, :all]
  @windows %{
    "1h" => 3600,
    "4h" => 4 * 3600,
    "24h" => 24 * 3600,
    "7d" => 7 * 24 * 3600,
    "all" => nil
  }
  @ref_cap 60

  @type row :: %{
          key: {Path.t(), String.t()},
          board: map(),
          ticket: map(),
          blockers: [String.t()],
          updated: DateTime.t() | nil
        }
  @type snapshot :: %{boards: [map()], rows: [row()], warming?: boolean(), failures: [map()]}

  @doc "The views in the order the strip shows them."
  def views, do: @views

  @doc "The Recent windows in the order the picker shows them."
  def windows, do: ~w(1h 4h 24h 7d all)

  @doc "Every ticket on `boards`, read once per board, with board health."
  @spec snapshot([map()]) :: snapshot()
  def snapshot(boards) do
    rows = Enum.flat_map(boards, &board_rows/1)

    %{
      boards: boards,
      rows: rows,
      warming?: Enum.any?(boards, &(&1[:state] in [:cold, :active_ready])),
      failures: Enum.filter(boards, &(&1[:state] in [:error, :missing]))
    }
  end

  @doc "One board's rows, each with its open blockers read from the board's own map."
  @spec board_rows(map()) :: [row()]
  def board_rows(%{path: path} = board) do
    tickets = Store.list_tickets(path)
    by_id = Map.new(tickets, &{&1["id"], &1})
    Enum.map(tickets, &row(board, &1, unresolved_blockers(by_id, &1)))
  end

  defp row(board, ticket, blockers) do
    %{
      key: {board.path, ticket["id"]},
      board: board,
      ticket: ticket,
      blockers: blockers,
      updated: updated_at(ticket)
    }
  end

  @doc """
  The tickets behind up to #{@ref_cap} refs seen on screen, in the order
  seen: each looked up on `scoped` boards first, then on every listed
  board. Refs no board holds drop out.
  """
  @spec resolve_refs([String.t()], [map()]) :: [row()]
  def resolve_refs(refs, scoped) when is_list(refs) do
    refs = refs |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.take(@ref_cap)

    if refs == [] do
      []
    else
      boards = Enum.uniq_by(scoped ++ Store.boards(), & &1.path)

      for ref <- refs,
          {board, ticket} <- find(boards, ref),
          do: row(board, ticket, unresolved_blockers(board.path, ticket))
    end
  end

  defp find(boards, ref) do
    Enum.find_value(boards, [], fn board ->
      case Store.get_summary(board.path, ref) do
        nil -> nil
        ticket -> [{board, ticket}]
      end
    end)
  end

  @doc """
  A view of a snapshot: `%{rows:, total:, counts:}`, where `counts` holds
  each view's size under the same search and filters. `params` takes
  `:view`, `:window`, `:q`, `:priority`, `:label`, `:board`, `:status`,
  `:sort` and `:on_screen` (rows from `resolve_refs/2`). A row whose `found_by` is `:q` matches
  it: a linked machine found it in words that stay there.
  """
  @spec query(snapshot(), map()) :: %{rows: [row()], total: non_neg_integer(), counts: map()}
  def query(snapshot, params) do
    now = params[:now] || DateTime.utc_now()
    today = params[:today] || Stamp.today()
    view = params[:view] || :recent
    window = params[:window] || "24h"
    keep = &filtered?(&1, params)

    rows = Enum.filter(snapshot.rows, keep)
    on_screen = Enum.filter(params[:on_screen] || [], keep)

    counts = %{
      on_screen: length(on_screen),
      recent: Enum.count(rows, &recent?(&1, window, now)),
      in_progress: Enum.count(rows, &in_progress?/1),
      ready: Enum.count(rows, &ready?(&1, today)),
      blocked: Enum.count(rows, &blocked?/1),
      all: Enum.count(rows, &status?(&1, params[:status]))
    }

    shown =
      case view do
        :on_screen -> on_screen
        :recent -> Enum.filter(rows, &recent?(&1, window, now))
        :in_progress -> Enum.filter(rows, &in_progress?/1)
        :ready -> Enum.filter(rows, &ready?(&1, today))
        :blocked -> Enum.filter(rows, &blocked?/1)
        :all -> Enum.filter(rows, &status?(&1, params[:status]))
      end

    shown = sort(shown, params[:sort] || default_sort(view))
    %{rows: shown, total: length(shown), counts: counts}
  end

  @doc "The sort a view starts with."
  def default_sort(:on_screen), do: :screen
  def default_sort(:recent), do: :updated
  def default_sort(_view), do: :priority

  @doc """
  Counts for a project's summary strip: `%{in_progress:, ready:, blocked:,
  recent_24h:, total_active:, by_board: %{slug => %{in_progress:, ready:,
  blocked:}}, warming?:, failures:}`, in one pass.
  """
  @spec summary(snapshot(), DateTime.t()) :: map()
  def summary(snapshot, now \\ DateTime.utc_now()) do
    today = Stamp.today()
    zero = %{in_progress: 0, ready: 0, blocked: 0}
    boards = Map.new(snapshot.boards, &{&1.slug, zero})

    totals = %{in_progress: 0, ready: 0, blocked: 0, recent_24h: 0, total_active: 0}

    {totals, by_board} =
      Enum.reduce(snapshot.rows, {totals, boards}, fn row, {totals, boards} ->
        kinds =
          Enum.filter(
            [
              in_progress: in_progress?(row),
              ready: ready?(row, today),
              blocked: blocked?(row),
              recent_24h: recent?(row, "24h", now),
              total_active: row.ticket["status"] != "closed"
            ],
            &elem(&1, 1)
          )
          |> Keyword.keys()

        totals = Enum.reduce(kinds, totals, &Map.update!(&2, &1, fn n -> n + 1 end))

        board_kinds = Enum.filter(kinds, &(&1 in [:in_progress, :ready, :blocked]))

        boards =
          Map.update(boards, row.board.slug, zero, fn counts ->
            Enum.reduce(board_kinds, counts, &Map.update!(&2, &1, fn n -> n + 1 end))
          end)

        {totals, boards}
      end)

    Map.merge(totals, %{
      by_board: by_board,
      warming?: snapshot.warming?,
      failures: snapshot.failures
    })
  end

  ## Predicates

  @doc "In progress."
  def in_progress?(%{ticket: ticket}), do: ticket["status"] == "in_progress"

  @doc "Ready to start: open, nothing open blocks it, and no deferral past `today`."
  def ready?(%{ticket: ticket, blockers: blockers}, today \\ Stamp.today()) do
    ticket["status"] == "open" and blockers == [] and not deferred?(ticket, today)
  end

  @doc "Blocked: not closed, with an open blocker. /tickets reads the same rule."
  def blocked?(%{ticket: ticket, blockers: blockers}),
    do: ticket["status"] != "closed" and blockers != []

  @doc "Changed within `window` of `now`; \"all\" keeps every ticket with a time."
  def recent?(%{updated: nil}, _window, _now), do: false

  def recent?(%{updated: updated}, window, now) do
    case Map.get(@windows, window, @windows["24h"]) do
      nil -> true
      seconds -> DateTime.diff(now, updated) <= seconds
    end
  end

  defp status?(%{ticket: ticket}, status) when status in [nil, ""],
    do: ticket["status"] != "closed"

  defp status?(_row, "all"), do: true
  defp status?(%{ticket: ticket}, status), do: ticket["status"] == status

  @doc "Deferred to a day after `today`."
  def deferred?(ticket, today) do
    case ticket["defer_until"] do
      value when is_binary(value) and value != "" ->
        case Date.from_iso8601(String.slice(value, 0, 10)) do
          {:ok, date} -> Date.compare(date, today) == :gt
          _invalid -> false
        end

      _none ->
        false
    end
  end

  defp filtered?(%{ticket: ticket, board: board} = row, params) do
    (blank?(params[:board]) or board.slug == params[:board]) and
      (blank?(params[:priority]) or
         Integer.to_string(priority_number(ticket)) == params[:priority]) and
      (blank?(params[:label]) or params[:label] in (ticket["labels"] || [])) and
      (matches?(ticket, params[:q]) or row[:found_by] == params[:q])
  end

  defp matches?(ticket, query) do
    case String.downcase(String.trim(query || "")) do
      "" ->
        true

      query ->
        text = ticket["search_text"] || String.downcase("#{ticket["id"]} #{ticket["title"]}")

        String.contains?(text, query) or
          Enum.any?(ticket["labels"] || [], &String.contains?(String.downcase(&1), query)) or
          String.contains?(String.downcase(ticket["assignee"] || ""), query)
    end
  end

  ## Shared helpers

  @doc "A ticket's priority 0 to 4, or 5 when it has none."
  def priority_number(ticket) do
    case ticket["priority"] do
      n when n in 0..4 -> n
      <<n>> when n in ?0..?4 -> n - ?0
      _ -> 5
    end
  end

  @doc "The ids a ticket names as its blockers."
  def blocker_ids(ticket) do
    dependencies =
      for %{"type" => "blocks", "depends_on_id" => id} <- ticket["dependencies"] || [], do: id

    Enum.uniq((ticket["blocked_by"] || []) ++ dependencies)
  end

  @doc """
  The blockers of `ticket` still open: with a board path, each read from
  the index; with a by-id map of the board's tickets, read from the map.
  A blocker neither holds counts as open.
  """
  def unresolved_blockers(by_id, ticket) when is_map(by_id) do
    Enum.reject(blocker_ids(ticket), &match?(%{"status" => "closed"}, by_id[&1]))
  end

  def unresolved_blockers(path, ticket) when is_binary(path) do
    Enum.reject(blocker_ids(ticket), fn id ->
      match?(%{"status" => "closed"}, Store.get_summary(path, id))
    end)
  end

  @doc "When a ticket last changed: updated_at, else closed_at, else created."
  @spec updated_at(map()) :: DateTime.t() | nil
  def updated_at(ticket) do
    Enum.find_value(["updated_at", "closed_at", "created"], &parse(ticket[&1]))
  end

  defp parse(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} ->
        at

      _other ->
        case Stamp.parse_local(value) do
          {:ok, at} -> at
          _invalid -> nil
        end
    end
  end

  defp parse(_value), do: nil

  defp sort(rows, :screen), do: rows

  defp sort(rows, :title),
    do: Enum.sort_by(rows, &{String.downcase(&1.ticket["title"] || ""), &1.ticket["id"]})

  defp sort(rows, :updated), do: Enum.sort_by(rows, &{-unix(&1.updated), &1.ticket["id"]})

  defp sort(rows, _priority),
    do: Enum.sort_by(rows, &{priority_number(&1.ticket), -unix(&1.updated), &1.ticket["id"]})

  defp unix(nil), do: 0
  defp unix(at), do: DateTime.to_unix(at)

  defp blank?(value), do: value in [nil, ""]
end
