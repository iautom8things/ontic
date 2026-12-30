defmodule Ontic.AttentionFakes do
  @moduledoc """
  Fakes for home's sources in the CI tier: a bw that answers from boards
  the test sets and records every command, Slack unreads through the mcpd
  goldens' stub (`Ontic.ScratchMcpd`), and mcpd's poller started on that
  stub. Tests that use them run async: false, since the bw implementation,
  the poller and home's store are global.
  """
  import ExUnit.Callbacks

  alias Ontic.{Attention, ScratchMcpd, ToolsHelpers}

  defmodule Bw do
    @moduledoc "An `Ontic.Bw` implementation over boards held in an Agent."
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(["-C", board | args]) do
      record({board, args})

      case args do
        ["export", "--status", status] -> export(board, status)
        ["list" | _] -> {:ok, Jason.encode!(Map.get(get(:boards), board, []))}
        ["history", id | _] -> {:ok, Jason.encode!(get(:history) |> Map.get({board, id}, []))}
        ["show", id, "--json"] -> show(board, id)
        ["label", id | changes] -> label(board, id, changes -- ["--json"])
        ["comment", id, text, "-a", author, "--json"] -> comment(board, id, text, author)
        _ -> {:error, "the fake bw does not know #{inspect(args)}"}
      end
    end

    @impl Ontic.Bw
    def url(_board, id), do: {:ok, "https://bw.test/" <> id}

    defp show(board, id) do
      case Enum.find(get(:boards)[board] || [], &(&1["id"] == id)) do
        nil -> {:error, "no ticket #{id}"}
        ticket -> {:ok, Jason.encode!(ticket)}
      end
    end

    defp comment(board, id, text, author) do
      Agent.update(__MODULE__, fn state ->
        update_in(state, [:boards, board], fn tickets ->
          for ticket <- tickets do
            if ticket["id"] == id,
              do:
                Map.update(
                  ticket,
                  "comments",
                  [%{"text" => text, "author" => author}],
                  &(&1 ++ [%{"text" => text, "author" => author}])
                ),
              else: ticket
          end
        end)
      end)

      show(board, id)
    end

    # Labels a ticket as bw does, with its history entry, unless `:refuse_label` says why not.
    defp label(board, id, changes) do
      if why = Agent.get(__MODULE__, & &1[:refuse_label]) do
        {:error, why}
      else
        Agent.update(__MODULE__, fn state ->
          update_in(state, [:boards, board], fn tickets ->
            for ticket <- tickets,
                do: if(ticket["id"] == id, do: relabel(ticket, changes), else: ticket)
          end)
        end)

        at = DateTime.to_iso8601(DateTime.utc_now())
        Ontic.AttentionFakes.history!(board, id, "label #{id} #{Enum.join(changes, " ")}", at)
        ticket = Enum.find(get(:boards)[board], &(&1["id"] == id))
        {:ok, Jason.encode!(ticket)}
      end
    end

    defp relabel(ticket, changes) do
      Enum.reduce(changes, ticket, fn
        "+" <> label, ticket -> Map.update!(ticket, "labels", &(&1 ++ [label]))
        "-" <> label, ticket -> Map.update!(ticket, "labels", &(&1 -- [label]))
      end)
    end

    defp export(board, status) do
      if status == "open" and board in get(:raise),
        do: raise("the fake bw was told to fail on #{board}")

      if status == "closed", do: get(:before_closed).()

      {:ok,
       get(:boards)
       |> Map.get(board, [])
       |> Enum.filter(&(&1["status"] == status))
       |> Enum.map_join("\n", &Jason.encode!/1)}
    end

    defp record(call),
      do: Agent.update(__MODULE__, &Map.update!(&1, :calls, fn c -> c ++ [call] end))

    defp get(key), do: Agent.get(__MODULE__, &Map.fetch!(&1, key))
  end

  @doc "An open ticket as bw export prints it."
  def ticket(id, title, labels) do
    %{
      "id" => id,
      "title" => title,
      "labels" => labels,
      "status" => "open",
      "created_at" => "2026-12-01T09:00:00Z",
      "updated_at" => "2026-12-01T09:00:00Z"
    }
  end

  @doc """
  Puts the fake bw in place with `boards` (path => tickets) as the
  configured board list, plus `extra` boards the fake knows but the list
  leaves out, and returns the board paths.
  """
  def fake_bw!(boards, opts \\ []) do
    listed = Keyword.get(opts, :listed, Map.keys(boards))
    before_closed = Keyword.get(opts, :before_closed, fn -> :ok end)
    Ontic.Bw.Store.reset!()

    for path <- Map.keys(boards), File.dir?(Path.dirname(path)) do
      File.mkdir_p!(Path.dirname(ref(path)))
      bump_ref(path)
    end

    start_supervised!(
      %{
        id: Bw,
        start:
          {Agent, :start_link,
           [
             fn ->
               %{boards: boards, history: %{}, raise: [], calls: [], before_closed: before_closed}
             end,
             [name: Bw]
           ]}
      },
      id: Bw
    )

    ToolsHelpers.put_env(Ontic.Bw, impl: Bw, boards: listed)
    on_exit(&Ontic.Bw.Store.reset!/0)
    listed
  end

  @doc "Sets a board's tickets."
  def put_tickets(board, tickets) do
    Agent.update(Bw, &put_in(&1, [:boards, board], tickets))
    bump_ref(board)
  end

  defp ref(board), do: Path.join(board, ".git/refs/heads/beadwork")

  def bump_ref(board) do
    path = ref(board)
    next = path <> ".next"
    File.write!(next, Base.encode16(:crypto.strong_rand_bytes(20), case: :lower))
    File.rename!(next, path)
  end

  @doc "Appends a history entry, as `bw label` or `bw comment` leaves one."
  def history!(board, id, intent, at) do
    entry = %{
      "hash" => Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
      "timestamp" => at,
      "intent" => intent
    }

    Agent.update(Bw, fn state ->
      state
      |> update_in([:history], fn h ->
        Map.update(h, {board, id}, [entry], fn entries -> entries ++ [entry] end)
      end)
      |> update_in([:boards, board], fn tickets ->
        Enum.map(tickets, fn ticket ->
          if ticket["id"] == id, do: Map.put(ticket, "updated_at", at), else: ticket
        end)
      end)
    end)

    bump_ref(board)
  end

  @doc "Makes the active export raise on each given board."
  def raise_on!(boards) do
    boards = List.wrap(boards)
    Agent.update(Bw, &Map.put(&1, :raise, boards))
    Enum.each(boards, &bump_ref/1)
  end

  @doc "The boards whose active export began, in order."
  def list_reads, do: for({board, ["export", "--status", "open"]} <- bw_calls(), do: board)

  @doc "Every bw command the fake ran."
  def bw_calls, do: Agent.get(Bw, & &1.calls)

  ## Slack and mcpd

  @doc "A conversation as mcpd's slack_unreads lists it."
  def conversation(id, kind, ts, opts \\ []) do
    %{
      "id" => id,
      "kind" => kind,
      "mention_count" => Keyword.get(opts, :mentions, if(kind == "channel", do: 1, else: 0)),
      "unread_count" => Keyword.get(opts, :unread, 1),
      "has_unreads" => true,
      "last_read" => "1765000000.000100",
      "recent" => [%{"ts" => ts, "user" => "U0ZURI", "text" => Keyword.get(opts, :text, "Ping")}]
    }
  end

  @doc """
  Stubs mcpd with the goldens and starts the poller on the stub. `unreads`
  is a function answering slack_unreads with a list of conversations, or
  `{:error, text}`. Every other tools/call waits for the test to release
  it, as `Ontic.ScratchMcpd.stub!/1` does. mcpd lists no cards unless
  `handlers` gives a `:cards` function. Returns the client options.
  """
  def mcpd!(unreads, handlers \\ %{}) do
    test = self()

    tools_call = fn
      %{name: "slack_unreads"} ->
        case unreads.() do
          {:error, text} -> ScratchMcpd.result(text, true)
          list -> ScratchMcpd.result(Jason.encode!(%{"channels" => list}))
        end

      call ->
        send(test, {:mcpd, :waiting, self(), call})
        ref = Process.monitor(test)

        receive do
          {:release, result} -> result
          {:DOWN, ^ref, :process, _pid, _reason} -> exit(:shutdown)
        end
    end

    no_cards = fn -> %{"cards" => [], "draining" => false} end
    client = ScratchMcpd.stub!(Map.merge(%{tools_call: tools_call, cards: no_cards}, handlers))
    pid = start_supervised!({Ontic.Mcpd.Poller, client: client, schedule: fn _ms -> :ok end})
    ScratchMcpd.allow(pid)
    :ok = Ontic.Mcpd.Poller.poll()
    client
  end

  @doc "Home's store starts empty and is emptied again when the test ends."
  def fresh_store! do
    Attention.Store.reset()
    on_exit(fn -> Attention.Store.reset() end)
    :ok
  end
end
