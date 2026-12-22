defmodule Ontic.Bw.StoreTest do
  # async: false -- drives the global Bw.Store GenServer export and polling loop
  use Ontic.DataCase, async: false

  @moduletag :bw

  alias Ontic.Bw
  alias Ontic.Bw.Store
  alias Ontic.Workers.Tickets

  import Ontic.ToolsHelpers, only: [put_env: 2]

  defmodule Cli do
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(["-C", board, "export", "--status", status]), do: command(board, status)

    def run(["-C", board, "update", id | _]),
      do: command(board, {:update, id})

    def run(["-C", board, "sync"]), do: command(board, :sync)
    def run(["-C", board, "list", "--json" | _]), do: command(board, :list)
    def run(["-C", board, "show", id, "--json"]), do: command(board, {:show, id})
    def run(["-C", _board, "history", _id, "--json"]), do: {:ok, "[]"}

    @impl Ontic.Bw
    def url(board, id), do: command(board, {:url, id})

    defp command(board, command) do
      send(Ontic.Env.get(Bw)[:test_owner], {:bw_command, board, command, self()})

      receive do
        {:answer, result} -> result
      end
    end
  end

  setup do
    Store.reset!()
    on_exit(&Store.reset!/0)
    board = Path.join(Ontic.TestTmp.physical_dir!("bw-store"), "board")
    ref!(board, "a")
    configure([board])
    Phoenix.PubSub.subscribe(Ontic.PubSub, "bw:tickets")
    %{board: board}
  end

  @tag spec: "ontic.attention.bw_index_snapshot"
  test "registry changes announce additions, changed domains and removals without a ticket edit",
       %{board: board} do
    configure([{board, :work}])
    Store.poll()
    assert_receive {:bw_board_state, ^board, :cold}
    assert Store.board(board).domain == :work
    configure([{board, :personal}])
    Store.poll()
    assert_receive {:bw_board_state, ^board, :cold}
    assert Store.board(board).domain == :personal
    configure([])
    Store.poll()
    assert_receive {:bw_board_state, ^board, :missing}
    refute Store.board(board)
  end

  @tag spec: "ontic.attention.bw_index_snapshot"
  test "ten ticks cannot retry a failed export until the board head moves", %{board: board} do
    Store.poll()
    active = hold_active(board)
    Enum.each(active, fn {_status, pid} -> send(pid, {:answer, {:error, "Unavailable"}}) end)
    assert_receive {:bw_board_state, ^board, :error}

    for _ <- 1..10, do: Store.poll()
    _ = :sys.get_state(Store)
    assert Ontic.RuntimeCase.eventually(fn -> :sys.get_state(Store).jobs == %{} end)
    refute_received {:bw_command, ^board, _, _}

    ref!(board, "b")
    Store.poll()
    answer_active(hold_active(board), [])
    answer_export(board, "closed", [])
    assert_receive {:bw_board_state, ^board, :ready}
  end

  @tag spec: "ontic.attention.bw_index_snapshot"
  test "parallel active export is readable while closed export waits", %{board: board} do
    Store.warm()
    active = hold_active(board)
    parent = ticket("bw-1", "An epic")

    child =
      ticket("bw-2", "A child", "deferred")
      |> Map.put("dependencies", [
        %{"type" => "parent-child", "issue_id" => "bw-2", "depends_on_id" => "bw-1"},
        %{"type" => "blocks", "issue_id" => "bw-2", "depends_on_id" => "bw-1"}
      ])

    answer_active(active, [parent, child])
    assert_receive {:bw_board_state, ^board, :active_ready}
    assert %{"children" => ["bw-2"], "blocks" => ["bw-2"]} = Store.get_detail(board, "bw-1")
    assert %{"parent" => "bw-1", "body_loaded?" => true} = Store.get_detail(board, "bw-2")

    closed =
      ticket("bw-3", "Closed ticket", "closed")
      |> Map.put("description", String.duplicate("A", 300))
      |> Map.put("comments", [%{"text" => "A comment"}])

    assert Store.get_summary(board, "bw-3") == nil
    answer_export(board, "closed", [closed])
    assert_receive {:bw_board_state, ^board, :ready}

    assert %{
             "description" => nil,
             "comments" => nil,
             "comment_count" => 1,
             "body_loaded?" => false,
             "snippet" => snippet
           } = Store.get_detail(board, "bw-3")

    assert String.length(snippet) == 200
  end

  @tag spec: "ontic.attention.bw_index_snapshot"
  test "a concurrent BoardServer write is visible before a clean rerun", %{board: board} do
    old = ticket("bw-1", "Old")
    updated = ticket("bw-1", "New")
    Store.warm()
    answer_active(hold_active(board), [old])
    closing = hold_command(board, "closed")
    assert_receive {:bw_board_state, ^board, :active_ready}

    task = Task.async(fn -> Bw.update(:owner, board, "bw-1", %{title: "New"}, links: false) end)
    write = hold_command(board, {:update, "bw-1"})
    ref!(board, "b")
    send(write, {:answer, {:ok, Jason.encode!(updated)}})
    assert {:ok, ^updated} = Task.await(task)
    assert %{"title" => "New"} = Store.get_detail(board, "bw-1")

    send(closing, {:answer, {:ok, ""}})
    answer_active(hold_active(board), [updated])
    answer_export(board, "closed", [])
    assert_receive {:bw_board_state, ^board, :ready}
    assert %{"title" => "New"} = Store.get_detail(board, "bw-1")
  end

  @tag spec: "ontic.attention.one_board_fails"
  @tag spec: "ontic.attention.bw_index_snapshot"
  test "a broken export leaves another board available", %{board: board} do
    other = Path.join(Path.dirname(board), "other")
    ref!(other, "d")
    configure([board, other])
    Store.warm()
    answer_active(hold_active(board), [ticket("bw-1", "Available")])
    send(hold_command(other, "open"), {:answer, {:error, "Export failed"}})
    assert_receive {:bw_board_state, ^other, :error}
    answer_export(board, "closed", [])
    assert_receive {:bw_board_state, ^board, :ready}
    assert [%{"id" => "bw-1"}] = Store.list_tickets(board)
    assert %{active_error: "Export failed"} = Store.board(other)
  end

  @tag spec: "ontic.tools.bw_links_from_bw_url"
  @tag spec: "ontic.attention.bw_index_changes"
  test "Home and list summaries share links until the board ref or sync changes", %{board: board} do
    waiting = Map.put(ticket("bw-1", "Review"), "labels", ["needs-owner"])
    sha = String.duplicate("a", 40)
    load(board, [waiting])

    cold = Task.async(&Ontic.Attention.Bw.read_cached/0)
    resolve_url(board, "https://example.test/first")
    assert {:ok, [%{link: "https://example.test/first"}]} = Task.await(cold)

    assert [ticket] = summary(board, waiting)
    assert ticket["link"] == "https://example.test/first"
    assert {:ok, [%{link: "https://example.test/first"}]} = Ontic.Attention.Bw.read_cached()
    refute_received {:bw_command, ^board, {:url, _}, _}

    next = String.duplicate("b", 40)
    ref!(board, "b")
    :ok = Store.apply_write(board, {:ok, sha}, {:ok, next}, [waiting], [])

    assert [ticket] = summary(board, waiting, :bare)
    refute Map.has_key?(ticket, "link")
    assert {:ok, [%{link: nil}]} = Ontic.Attention.Bw.read_cached()
    refute_received {:bw_command, ^board, {:url, _}, _}

    sync = Task.async(fn -> Bw.sync(:owner, board) end)
    send(hold_command(board, :sync), {:answer, {:ok, ""}})
    assert {:ok, _} = Task.await(sync)
    answer_active(hold_active(board), [waiting])
    answer_export(board, "closed", [])
    assert_receive {:bw_board_state, ^board, :ready}

    assert [ticket] = summary(board, waiting, "https://example.test/synced")
    assert ticket["link"] == "https://example.test/synced"
  end

  @tag spec: "ontic.workers.configured_boards_only"
  test "worker lookup uses complete active tickets and falls back for other rows", %{board: board} do
    open = Map.put(ticket("bw-1", "Open"), "description", "Cached body")
    closed = Map.put(ticket("bw-2", "Closed", "closed"), "description", "CLI body")

    Store.warm()
    answer_active(hold_active(board), [open])
    assert_receive {:bw_board_state, ^board, :active_ready}
    closed_export = hold_command(board, "closed")

    assert {:ok, %{description: "From show"}} =
             find_with_show(
               board,
               "bw-1",
               {:ok, Jason.encode!(%{open | "description" => "From show"})}
             )

    answer(closed_export, [closed])
    assert_receive {:bw_board_state, ^board, :ready}

    assert {:ok, %{description: "Cached body", board: ^board}} = Tickets.find(:owner, "bw-1")
    refute_received {:bw_command, ^board, {:show, "bw-1"}, _}

    assert {:ok, %{description: "CLI body"}} =
             find_with_show(board, "bw-2", {:ok, Jason.encode!(closed)})

    assert :none =
             find_with_show(
               board,
               "bw-3",
               {:error, ~s|bw show failed (exit 1): error: no issue found matching "bw-3"|}
             )

    ref!(board, "b")

    assert {:ok, %{description: "External edit"}} =
             find_with_show(
               board,
               "bw-1",
               {:ok, Jason.encode!(%{open | "description" => "External edit"})}
             )
  end

  defp find_with_show(board, id, result) do
    task = Task.async(fn -> Tickets.find(:owner, id) end)
    send(hold_command(board, {:show, id}), {:answer, result})
    Task.await(task)
  end

  defp summary(board, row, url \\ nil) do
    task = Task.async(fn -> Bw.list_summary(:owner, board, %{}, 50) end)
    send(hold_command(board, :list), {:answer, {:ok, Jason.encode!([row])}})
    if url, do: resolve_url(board, url)
    assert {:ok, %{tickets: tickets}} = Task.await(task)
    tickets
  end

  defp resolve_url(board, :bare),
    do: send(hold_command(board, {:url, "bw-1"}), {:answer, :bare})

  defp resolve_url(board, url),
    do: send(hold_command(board, {:url, "bw-1"}), {:answer, {:ok, url}})

  defp configure(paths), do: put_env(Bw, boards: paths, impl: Cli, test_owner: self())

  defp ref!(board, digit) do
    ref = Path.join(board, ".git/refs/heads/beadwork")
    File.mkdir_p!(Path.dirname(ref))
    File.write!(Path.join(board, ".git/HEAD"), "ref: refs/heads/beadwork\n")
    File.write!(ref, String.duplicate(digit, 40) <> "\n")
  end

  defp ticket(id, title, status \\ "open"),
    do: %{"id" => id, "title" => title, "status" => status}

  defp hold_command(board, command) do
    assert_receive {:bw_command, ^board, ^command, pid}
    pid
  end

  defp hold_active(board) do
    for status <- ~w(open in_progress deferred),
        into: %{},
        do: {status, hold_command(board, status)}
  end

  defp answer_active(commands, tickets) do
    for {status, pid} <- commands do
      answer(pid, Enum.filter(tickets, &(&1["status"] == status)))
    end
  end

  defp answer_export(board, status, tickets), do: answer(hold_command(board, status), tickets)

  defp answer(pid, tickets),
    do: send(pid, {:answer, {:ok, Enum.map_join(tickets, "\n", &Jason.encode!/1)}})

  defp load(board, tickets) do
    Store.warm()
    answer_active(hold_active(board), tickets)
    answer_export(board, "closed", [])
    assert_receive {:bw_board_state, ^board, :ready}
  end
end
