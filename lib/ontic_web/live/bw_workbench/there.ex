defmodule OnticWeb.BwWorkbench.There do
  @moduledoc """
  The tickets of linked machines in the quick drawer (ontic.web.shell.req.bw_quick_drawer), as
  rows of `Ontic.Bw.Workbench`, so its views and filters serve them as they do the ones here.

  `Ontic.Fleet.Tickets` asks each machine for the 500 tickets that changed last, and for the
  open ones when there are more than that. It asks what /tickets asks, so an older Ontic answers too.
  """
  alias Ontic.Bw.Workbench
  alias Ontic.Fleet.{Remote, Tickets}

  @most 500
  @wait_ms to_timeout(second: 15)

  @typedoc """
  What to read: the boards of the project `slug` of `machine`, or with `slug` nil those of every
  linked machine. `machine` is the one whose page is open, if it is a linked one's. A new `at` asks
  for the same once more.
  """
  @type scope :: %{
          required(:machine) => String.t() | nil,
          required(:slug) => String.t() | nil,
          optional(:at) => term()
        }

  @typedoc """
  `boards` and `rows` are what the scope holds. `others` are rows outside it that the page may
  name. `notes` say in a sentence what is missing. With `silent?` a machine only did not answer, so
  what it said before still stands.
  """
  @type t :: %{
          boards: [map()],
          rows: [Workbench.row()],
          others: [Workbench.row()],
          notes: [String.t()],
          silent?: boolean()
        }

  @spec none() :: t()
  def none, do: %{boards: [], rows: [], others: [], notes: [], silent?: false}

  @doc "`found`, with the rows `before` of the boards that a silent machine did not send again."
  @spec keep(t(), t() | nil) :: t()
  def keep(%{silent?: true} = found, %{} = before) do
    sent = MapSet.new(found.boards, & &1.slug)
    lost = &Enum.reject(&1, fn %{board: board} -> board.slug in sent end)

    %{
      found
      | boards: found.boards ++ Enum.reject(before.boards, &(&1.slug in sent)),
        rows: found.rows ++ lost.(before.rows),
        others: found.others ++ lost.(before.others)
    }
  end

  def keep(found, _before), do: found

  @doc "Reads `scope` with the search `q`. `refs` are the ids on the page."
  @spec read(scope(), [String.t()], String.t() | nil) :: t()
  def read(%{slug: nil}, _refs, q) do
    asks =
      for machine <- Tickets.machines(), domain <- machine.domains, do: {machine, domain, nil}

    asks |> pages(q) |> found()
  end

  def read(%{machine: name, slug: slug}, refs, q) do
    with %{} = machine <- Enum.find(Tickets.machines(), &(&1.name == name)),
         {:ok, %{"boards" => boards}} when is_list(boards) <- Remote.get_project(name, slug) do
      found =
        for(
          %{"slug" => board, "domain" => domain} <- boards,
          domain = Enum.find(machine.domains, &(to_string(&1) == domain)),
          do: {machine, domain, board}
        )
        |> pages(q)
        |> found()

      %{found | others: others(machine, refs -- ids(found.rows), q)}
    else
      {:ok, _older} -> %{none() | notes: [Tickets.words(name, :outdated)]}
      {:error, :not_found} -> %{none() | notes: ["#{name} does not show that project here."]}
      {:error, {:refused, why}} -> %{none() | notes: ["#{name}: #{why}"]}
      _away -> %{none() | notes: [Tickets.words(name, :offline)], silent?: true}
    end
  end

  # An id on the page can be of any board there.
  defp others(_machine, [], _q), do: []

  defp others(machine, _refs, q),
    do: found(pages(for(domain <- machine.domains, do: {machine, domain, nil}), q)).rows

  defp ids(rows), do: Enum.map(rows, & &1.ticket["id"])

  defp pages(asks, q) do
    # Linked, so a question that the page takes back ends on its way too.
    asks
    |> Task.async_stream(&page(&1, q), timeout: @wait_ms, on_timeout: :kill_task)
    |> Enum.zip_with(asks, fn
      {:ok, page}, _ask -> page
      {:exit, _late}, {machine, _domain, _board} -> {:error, Tickets.words(machine.name, :late)}
    end)
  end

  defp page({machine, domain, board}, q) do
    params = %{"limit" => @most, "offset" => 0, "status" => "all"}
    params = if board, do: Map.put(params, "board", board), else: params
    params = if q, do: Map.put(params, "q", q), else: params

    with {:ok, page} <- Tickets.list(machine, domain, params) do
      open =
        with true <- page.total > @most,
             {:ok, open} <- Tickets.list(machine, domain, Map.delete(params, "status")),
             do: open.rows,
             else: (_all_or_failed -> [])

      boards =
        for there <- page.boards,
            board in [nil, there.slug |> Tickets.split() |> elem(1)],
            do: row_board(there, page.labels)

      {:ok, %{boards: boards, rows: Enum.map(page.rows ++ open, &row(&1, page.labels, q))}}
    end
  end

  # The workbench tells boards apart by their path. One there goes by its slug.
  defp row_board(board, labels), do: Map.merge(board, %{path: board.slug, labels: labels})

  defp row(%{board: board, ticket: ticket, blockers: blockers}, labels, q) do
    %{
      key: {board.slug, ticket["id"]},
      board: row_board(board, labels),
      ticket: ticket,
      blockers: blockers,
      updated: Workbench.updated_at(ticket),
      found_by: q
    }
  end

  defp found(pages) do
    good = for {:ok, page} <- pages, do: page

    unread =
      for %{boards: boards} <- good,
          %{state: "failed"} = board <- boards,
          do: "#{board.machine} could not read its board #{board.name}."

    %{
      boards: good |> Enum.flat_map(& &1.boards) |> Enum.uniq_by(& &1.slug),
      rows: good |> Enum.flat_map(& &1.rows) |> Enum.uniq_by(& &1.key),
      others: [],
      notes: Enum.uniq(for({kind, why} <- pages, kind != :ok, do: why) ++ unread),
      silent?: List.keymember?(pages, :error, 0) and not List.keymember?(pages, :refused, 0)
    }
  end
end
