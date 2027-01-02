defmodule OnticWeb.ThreadLive.Panel do
  @moduledoc """
  What stands at the right of a thread, for one of this machine and for a linked one
  (ontic.web.threads.req.workbench): whether the workbench is open and on what, how much room
  the window has for it, and whether the Inspector, Session info or the diff is over it.

  The page keeps the state and `OnticWeb.ThreadPanel` draws it. A linked thread keeps its own
  part in `remote`, with other names for what is open.
  """
  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [connected?: 1, send_update: 2, start_async: 3]

  alias Ontic.Repo
  alias OnticWeb.{ArtifactsDrawer, DiffDrawer, ThreadGuard, ThreadLive}
  alias OnticWeb.ThreadLive.{Answered, Swarm}
  alias Phoenix.LiveView.Socket

  @typedoc "An item by its key, a terminal with the hold whose row led to it, or nil for the list."
  @type at :: String.t() | {:terminal, Ecto.UUID.t(), String.t() | nil} | nil

  @typedoc """
  The open workbench: `at` is the item, nil for its list. `turn` is new each time something
  opens it, and `itself?` is true when nobody asked for it. `view` is the tab that is open, the
  workbench or the decisions of the thread.
  """
  @type t :: %{
          required(:at) => at(),
          required(:turn) => integer(),
          optional(:full?) => boolean() | nil,
          optional(:itself?) => boolean(),
          optional(:view) => :work | :decisions
        }

  # The Inspector's tabs that are read when they open.
  @read_tabs ~w(work ledger context)

  @doc "The workbench opened on the item `at`, or with nil on its list."
  @spec opened(at(), boolean() | nil) :: t()
  def opened(at, full? \\ nil), do: %{at: at, turn: System.unique_integer(), full?: full?}

  @doc "The workbench opened by itself, where it has room beside the text."
  @spec by_itself() :: t()
  def by_itself, do: %{at: nil, turn: System.unique_integer(), itself?: true}

  @doc """
  Whether the tab `view` brings back what was open in it: it waits under Logs, or another tab of
  the same card is open. Else a tap on it leads to its list.
  """
  @spec back?(map(), :work | :decisions) :: boolean()
  def back?(a, view) do
    case workbench(a) do
      nil -> false
      bench -> covers?(a) or Map.get(bench, :view, :work) != view
    end
  end

  @doc """
  What the window has room for, as the browser says it: the workbench beside the text and the
  Inspector too ("both"), the workbench alone ("one"), or neither. On the phone all of it is one
  sheet, and closing one tab closes it.
  """
  @spec room(String.t() | nil) :: %{both?: boolean(), stands?: boolean(), phone?: boolean()}
  def room(room),
    do: %{both?: room == "both", stands?: room in ["both", "one"], phone?: room == "phone"}

  @doc "Whether the Inspector, Session info or a turn's evidence is open."
  @spec inspecting?(map()) :: boolean()
  def inspecting?(%{remote: %{} = remote}),
    do: !!(remote.usage || remote.info || remote.activity || remote.tab)

  def inspecting?(a), do: !!(a[:inspector] || a.info_open || evidence_run(a))

  @doc """
  Whether Logs or Artifacts has the one place at the right, with no room for a second
  card. The tab row over it leads back to the workbench.
  """
  @spec covers?(map()) :: boolean()
  def covers?(a), do: not a.both? and (inspecting?(a) or diff?(a))

  @doc "Whether the workbench is open and waits under what has its place."
  @spec under?(map()) :: boolean()
  def under?(a), do: workbench(a) != nil and (covers?(a) or transcript?(a))

  # A subagent's transcript, opened from Lineage. On the phone both are sheets of one layer.
  defp transcript?(%{phone?: true, subagent_drawer: %{}}), do: true
  defp transcript?(_assigns), do: false

  @doc "Whether Logs is open: the Inspector or, as one of its tabs, the diff."
  @spec logs?(map()) :: boolean()
  def logs?(a), do: not artifacts?(a) and (inspecting?(a) or diff?(a))

  @doc "Whether the tab Artifacts is open. It holds the place of an Inspector tab."
  @spec artifacts?(map()) :: boolean()
  def artifacts?(%{remote: %{} = remote}), do: match?(%{name: "artifacts"}, remote.tab)
  def artifacts?(a), do: a[:inspector] == "artifacts"

  @doc "Whether the diff waits under Artifacts, where a tap on Logs brings it back."
  @spec diff_under?(map()) :: boolean()
  def diff_under?(a), do: artifacts?(a) and diff?(a)

  @doc "All that a render asks of the panel."
  @spec shown(map()) :: %{
          inspecting?: boolean(),
          logs?: boolean(),
          artifacts_open?: boolean(),
          covers?: boolean(),
          under?: boolean()
        }
  def shown(a),
    do: %{
      inspecting?: inspecting?(a),
      logs?: logs?(a),
      artifacts_open?: artifacts?(a),
      covers?: covers?(a),
      under?: under?(a)
    }

  @doc """
  What the row of tabs in a sheet of the phone says (`OnticWeb.ThreadPanel.phone_tabs/1`), from
  the thread's briefs and the count of what waits there.
  """
  @spec tabs([map()], keyword()) :: map()
  def tabs(briefs, opts) do
    %{
      asks: opts[:asks],
      asked?: Enum.any?(briefs, &(&1.asks? and Answered.decision?(&1))),
      artifacts: if(opts[:artifacts?], do: :offer),
      logs: if(opts[:logs?], do: :offer),
      ledger: opts[:ledger]
    }
  end

  @doc """
  What waits for the owner and what failed in the thread's Ledger. A hold of the thread itself is
  the workbench's count, and not a second one here.
  """
  @spec ledger(map()) :: %{waiting: non_neg_integer(), failed: non_neg_integer()}
  def ledger(%{remote: %{thread: thread, counts: counts}}) do
    if "ledger" in (thread[:takes] || []),
      do: Map.take(counts, [:waiting, :failed]),
      else: %{waiting: 0, failed: 0}
  end

  def ledger(%{thread_ledger: ledger, guard: guard, held_here: held}) do
    %{
      waiting: max(((ledger && ledger.waiting_count) || 0) - held, 0),
      failed:
        (ledger[:failed_commitments] || 0) + (guard[:failed_routines] || 0) +
          (guard[:errored_pr_watches] || 0)
    }
  end

  @doc "Whether a tap on Logs leads to the Ledger, since something waits or failed there."
  @spec ledger_first?(map()) :: boolean()
  def ledger_first?(a), do: ledger(a) != %{waiting: 0, failed: 0}

  defp workbench(%{remote: %{workbench: workbench}}), do: workbench
  defp workbench(%{workbench: workbench}), do: workbench

  # A page that loses its diff has no drawer any more to say that it closed.
  defp diff?(%{remote: %{} = remote} = a),
    do: a.diff_beside? and not remote.closed and "diff" in (remote.thread[:takes] || [])

  defp diff?(a), do: a.diff_available and a.diff_beside?

  @doc "The turn whose evidence is open. The one that runs now is not among the finished runs."
  @spec evidence_run(map()) :: map() | nil
  def evidence_run(a), do: evidence_run(a[:evidence], a[:runs] || %{}, a.progress)

  @spec evidence_run(String.t() | nil, map(), map()) :: map() | nil
  def evidence_run(id, _runs, %{run: %{id: id} = run}), do: run
  def evidence_run(id, runs, _progress), do: id && runs[id]

  @doc """
  Opens the diff, or brings back the one that waits under another tab of Logs with what is open
  in it. The page then closes that tab.
  """
  @spec show_diff(Socket.t()) :: :ok
  def show_diff(socket) do
    unless diff?(socket.assigns), do: send_update(DiffDrawer, id: "diff-drawer", open: true)
    :ok
  end

  @doc "Leads the open Artifacts back to their list."
  @spec list_artifacts(Socket.t()) :: Socket.t()
  def list_artifacts(socket) do
    send_update(ArtifactsDrawer, id: "artifacts-drawer", list: true)
    socket
  end

  @doc "Closes the diff that stands beside the thread."
  @spec close_diff(Socket.t()) :: Socket.t()
  def close_diff(socket) do
    if socket.assigns.diff_beside?, do: send_update(DiffDrawer, id: "diff-drawer", toggle: true)
    socket
  end

  @doc """
  Reads what an Inspector tab shows, off the page's process. The answer comes to
  `handle_async` as `{:inspector_tab, tab, token}`, and counts while `reading?/3` says so.
  """
  @spec read_tab(Socket.t(), String.t() | nil) :: Socket.t()
  def read_tab(%{assigns: %{thread: %{} = thread}} = socket, tab) when tab in @read_tabs do
    if connected?(socket) do
      ref = make_ref()
      now = Map.take(socket.assigns, [:session, :session_id, :domain_focus])

      socket
      |> assign(inspector_loading: {tab, ref})
      |> start_async({:inspector_tab, tab, ref}, fn -> read(tab, thread, now) end)
    else
      stop_reading(socket)
    end
  end

  def read_tab(socket, _tab), do: stop_reading(socket)

  @doc "Whether the page still waits for this read of `tab`."
  @spec reading?(Socket.t(), String.t(), reference()) :: boolean()
  def reading?(socket, tab, token), do: socket.assigns[:inspector_loading] == {tab, token}

  @doc "Whether an Inspector tab has nothing to show yet. What it showed before stays until the new read is here."
  @spec first_read?({String.t(), reference()} | nil, String.t() | nil, list(), map() | nil) ::
          boolean()
  def first_read?({tab, _token}, tab, inspected, thread), do: {thread.key, tab} not in inspected
  def first_read?(_loading, _tab, _inspected, _thread), do: false

  @doc "The tabs that were read, with `tab` of the open thread."
  @spec inspected(map(), String.t()) :: [{term(), String.t()}]
  def inspected(%{inspected: before, thread: thread}, tab),
    do: Enum.uniq([{thread.key, tab} | before])

  @doc "Waits for no tab any more, or for none of `tabs`, whose data came another way."
  @spec stop_reading(Socket.t(), [String.t()]) :: Socket.t()
  def stop_reading(socket, tabs \\ @read_tabs) do
    case socket.assigns[:inspector_loading] do
      {tab, _token} -> if tab in tabs, do: assign(socket, inspector_loading: nil), else: socket
      _none -> socket
    end
  end

  defp read("work", thread, now) do
    Repo.read_many([
      fn -> ThreadGuard.delegated_workers(thread) end,
      fn -> ThreadGuard.thread_flows(thread, session_id: now[:session_id]) end,
      fn -> Swarm.of_thread(thread) end
    ])
  end

  defp read("ledger", thread, now) do
    {{guard, workers, ledger}, flows} =
      Repo.read_many([
        fn -> ThreadGuard.load_all(thread, now[:domain_focus]) end,
        fn -> ThreadGuard.thread_flows(thread, session_id: now[:session_id]) end
      ])

    {guard, workers, ledger, flows}
  end

  defp read("context", thread, now),
    do: ThreadLive.load_context_snapshot_data(thread, now[:session])
end
