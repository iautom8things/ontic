defmodule OnticWeb.ThreadLive.Home do
  @moduledoc """
  Home, the page at / (ontic.attention), which has no thread: the morning
  lead line, the Waiting on you index (`#waiting-index`), each row's object
  grouped by what it needs, and Your agents, all from the
  `@attention` state the Shell hook keeps (`Ontic.Attention`).

  `attach/1`, called from `OnticWeb.ThreadLive.mount/3`, hooks home into the
  thread LiveView:

    * entering home on a connected page runs `Ontic.Attention.refresh_stale/1`
      off the page's process, so bw and Slack are fresh on page open
      (ontic.attention.refresh_cadence), and loads what the objects need:
      cited facts, conflict sides, proposals, the Retry lists and the lead
      line's tripwires from `status.waiting`;
    * attention changes reload the objects. The minute tick checks for
      newly ended turns while the browser keeps the age labels current. Each enter
      starts the tick under a fresh token and leaving cancels it, so after
      any number of trips away and back one tick a minute runs;
    * every `att_` event is one of the owner's taps, on home or on a sign-off
      object in a thread. Restoring Run free from Ask requires confirmation on native hosts.
      Thumbs up and a conflict resolution raise a toast with Undo; Approve,
      Deny, Retry and the rest raise an info toast with none
      (ontic.attention.undo_rule).

  Under a domain focus other than All (`OnticWeb.DomainFocus`), Home hides
  the other domain's Your agents rows that need nothing, and a quiet line
  says how many, with Show all (ontic.attention.domain_focus). Everything
  that waits on the owner shows and counts under every focus. The chief of
  staff's and Diagnose's rows always show.

  The owner's other machines join Home from their last snapshots
  (ontic.attention.federated_home): their waiting items as rows that
  carry the machine's `<.instance_tag>`, and their live agents under Your
  agents. A decision on one goes to its machine through
  `Ontic.Fleet.Remote.decide_approval/3` (`att_remote`,
  ontic.attention.remote_approvals). While it runs, only that row locks.
  Home keeps refusals and timeouts on the object for retry.
  A machine that drops out of reach
  shows one calm "<machine> offline" toggle beside the source lamps, whose
  popover says what that means with Retry and Diagnose; its rows stay,
  with their buttons off, while this machine's rows stay enabled.
  """
  use OnticWeb, :html

  import Ecto.Query, only: [from: 2]

  import Phoenix.LiveView,
    only: [
      attach_hook: 4,
      connected?: 1,
      push_event: 3,
      put_flash: 3,
      start_async: 3,
      stream: 4,
      stream_insert: 3,
      stream_configure: 3
    ]

  import OnticWeb.Components.OwnWords, only: [own_words: 1]
  import OnticWeb.ObjectComponents, only: [home_object: 1, ref_after: 1, row_who: 1]
  import OnticWeb.ShellComponents, only: [focus_note: 1, lamp: 1]

  alias Ontic.{Agents, Attention, CommandRoutines, Holds, HostCatalog, Projects, PrWatcher}
  alias Ontic.Holds.{Hold, Words}
  alias Ontic.{Runtime, Sources, Stamp, Watches}
  alias Ontic.Fleet.{KeptAnswers, Peer, Reach, Remote, Restarting, Store}
  alias Ontic.Agents.Presence
  alias Ontic.Attention.{Row, Shared}
  alias Ontic.CommandRoutines.Routine
  alias Ontic.Evals.Sweeps
  alias Ontic.Mcpd.Poller
  alias Ontic.Ontology.{Conflict, Kind, LinkKind}
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Threads
  alias Ontic.Workers.Commitment
  alias OnticWeb.AgentLive.Grid
  alias OnticWeb.Components.{CardChat, HomeOpsComponents}
  alias OnticWeb.InstancesComponents
  alias OnticWeb.{DomainFocus, ObjectComponents, SnoozeMenu, ThreadComponents, ThreadLive}
  alias OnticWeb.{HoldStill, LinkedRows, QuickAct, RailTriage}
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.Thread
  alias Phoenix.LiveView.AsyncResult

  require Logger

  @page_size 25
  @handover_link_kinds [:handover, :digest]
  @tick to_timeout(minute: 1)
  @toast_for to_timeout(second: 8)
  # Taps on a card that decide nothing.
  @reads ~w(att_toggle att_open att_name att_check att_combine att_combine_edit att_combine_cancel)
  @default_coalesce_ms if Mix.env() == :test, do: 0, else: 150
  # How long an answered card keeps its place after the last answer.
  @answered_for if Mix.env() == :test, do: 0, else: to_timeout(second: 2)

  @doc "Hooks home into a thread page. See the moduledoc."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    socket
    |> stream_configure(:home_waiting, dom_id: &"waiting-row-#{&1.id}")
    |> reset()
    |> attach_hook(:home_params, :handle_params, &handle_params/3)
    |> attach_hook(:home_events, :handle_event, &handle_event/3)
    |> attach_hook(:home_info, :handle_info, &handle_info/2)
    |> attach_hook(:home_async, :handle_async, &handle_async/3)
    |> attach_hook(:home_agents, :after_render, &refresh_agents_after_render/1)
  end

  defp reset(socket) do
    socket
    |> cancel_home_coalesce()
    |> stream(:home_waiting, [], reset: true)
    |> assign(
      home_on: false,
      home_chief: nil,
      home_open: MapSet.new(),
      home_ctx: nil,
      home_names: %{},
      home_combine: %{},
      home_toast: nil,
      # What a linked machine can take back, by its change.
      home_undos: %{},
      # What a batch button still waits for, by its run, and what its Undo takes back.
      home_batches: %{},
      home_retries: %{},
      home_details: %{},
      home_lead: nil,
      home_feed: AsyncResult.ok(false),
      home_now: DateTime.utc_now(),
      home_checks: %{},
      home_quota_ids: MapSet.new(),
      home_backlog_at: nil,
      home_sheet: nil,
      home_approving: [],
      home_retrying: MapSet.new(),
      home_tick: nil,
      home_waiting_limit: @page_size,
      home_agents_limit: @page_size,
      home_group_by: :action,
      home_visit: nil,
      home_coalesce_timer: nil,
      home_coalesce_dirty: nil,
      home_answered: %{},
      home_answered_until: nil,
      home_order: [],
      home_shelves: %{},
      home_batch: [],
      home_held: false,
      home_drawn: nil
    )
  end

  ## Entering and leaving home

  defp handle_params(_params, _uri, socket) do
    home? = socket.assigns.live_action == :home

    socket =
      cond do
        home? and not socket.assigns.home_on -> enter(socket)
        not home? and socket.assigns.home_on -> socket |> stop_tick() |> reset()
        true -> socket
      end

    {:cont, socket}
  end

  @doc """
  Opens the row of a hold that waits, in its own place, as a tap on it does, and
  brings it into view unless `reveal?: false`. Returns `:error` when Home draws no
  row for the hold now: the hold is settled, or its row is past the ones the index
  shows.
  """
  @spec open_hold(Phoenix.LiveView.Socket.t(), Hold.t(), reveal?: boolean()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :error
  def open_hold(socket, hold, opts \\ [])

  def open_hold(
        %{assigns: %{home_on: true, attention: %Attention{rows: rows}, home_lead: %{} = lead}} =
          socket,
        %Hold{status: :pending, id: id},
        opts
      ) do
    drawn =
      visible_rows(
        in_place(rows, socket),
        socket.assigns.home_waiting_limit,
        lead[:group_by] || :action,
        lead[:row_projects] || %{}
      )

    case Enum.find(drawn, &(&1.source != :peer and match?(%{hold: %{id: ^id}}, &1.data))) do
      %Row{} = row ->
        socket = open_row(socket, row)
        socket = if Keyword.get(opts, :reveal?, true), do: reveal_row(socket, row), else: socket
        {:ok, sync_waiting_stream(socket)}

      nil ->
        :error
    end
  end

  def open_hold(_socket, _hold, _opts), do: :error

  defp enter(socket) do
    socket =
      assign(socket,
        home_on: true,
        home_visit: make_ref(),
        home_chief: Agents.get("chief-of-staff")
      )

    if connected?(socket) do
      subscribe_live_ops()

      # A person can have installed an agent since the last scan.
      if HostCatalog.no_agent(), do: HostCatalog.refresh(), else: HostCatalog.ensure_fresh()

      socket
      |> load(async_feed?: true)
      |> tick(make_ref())
      |> start_async(:att_refresh, fn -> Attention.refresh_stale(DateTime.utc_now()) end)
    else
      socket
    end
  end

  defp subscribe_live_ops do
    for topic <- [
          Ontic.Env.test_topic("flows"),
          "workers",
          PrWatcher.topic(),
          Watches.topic(),
          HostCatalog.topic()
        ] do
      unless topic in Registry.keys(Ontic.PubSub, self()) do
        Phoenix.PubSub.subscribe(Ontic.PubSub, topic)
      end
    end
  end

  # Home's one tick: the token names the chain that may run, and a tick
  # that carries any other token is a stale chain's and ends it.
  defp tick(socket, token) do
    timer = Process.send_after(self(), {:att_tick, token}, @tick)
    assign(socket, home_tick: {token, timer})
  end

  defp stop_tick(%{assigns: %{home_tick: {_token, timer}}} = socket) do
    Process.cancel_timer(timer)
    assign(socket, home_tick: nil)
  end

  defp stop_tick(socket), do: socket

  defp cancel_home_coalesce(%{assigns: %{home_coalesce_timer: timer}} = socket)
       when is_reference(timer) do
    Process.cancel_timer(timer)
    assign(socket, home_coalesce_timer: nil, home_coalesce_dirty: nil)
  end

  defp cancel_home_coalesce(socket), do: socket

  defp home_coalesce_ms,
    do: Ontic.Env.get(:home_pubsub_coalesce_ms, @default_coalesce_ms)

  # Leading-edge immediate refresh plus 150 ms trailing-edge burst coalescing so
  # single updates stay instant while PubSub storms run at most twice.
  defp coalesce_refresh(socket, mode) do
    ms = home_coalesce_ms()

    cond do
      ms <= 0 ->
        apply_home_refresh(socket, mode)

      socket.assigns.home_coalesce_timer == nil ->
        timer = Process.send_after(self(), :flush_home_refresh, ms)
        socket = assign(socket, home_coalesce_timer: timer, home_coalesce_dirty: nil)
        apply_home_refresh(socket, mode)

      true ->
        dirty =
          case {socket.assigns.home_coalesce_dirty, mode} do
            {:full, _} -> :full
            {_, :full} -> :full
            _ -> :ops
          end

        socket = assign(socket, home_coalesce_dirty: dirty)
        # The page already holds the new rows, so an answered card takes its place now.
        if mode == :full, do: sync_waiting_stream(socket, :if_changed), else: socket
    end
  end

  # Every thread, worker, session and linked machine that moves comes through here, and most
  # change no row.
  defp apply_home_refresh(socket, :full), do: load(socket, redraw: :if_changed)

  defp apply_home_refresh(socket, :ops) do
    socket
    |> refresh_live_ops()
    |> refresh_changes()
    |> sync_waiting_stream(:if_changed)
  end

  # Shell coalesces presence announcements and consumes them before Home's
  # info hook, with Your agents from the same read. Home follows only when the thread
  # list actually changed, avoiding a spurious second-pass bottom shift when Chief of Staff's initial
  # history load settles `:status`.
  defp refresh_agents_after_render(%{assigns: %{home_on: true} = assigns} = socket) do
    if not changed?(assigns, :attention) and changed?(assigns, :threads) do
      send(self(), :home_agents_changed)
    end

    socket
  end

  defp refresh_agents_after_render(socket), do: socket

  defp handle_info(:flush_home_refresh, %{assigns: %{home_on: true}} = socket) do
    dirty = socket.assigns.home_coalesce_dirty
    socket = assign(socket, home_coalesce_timer: nil, home_coalesce_dirty: nil)

    socket =
      if dirty, do: apply_home_refresh(socket, dirty), else: socket

    {:halt, socket}
  end

  defp handle_info(:flush_home_refresh, socket),
    do: {:halt, assign(socket, home_coalesce_timer: nil, home_coalesce_dirty: nil)}

  defp handle_info(:home_agents_changed, %{assigns: %{home_on: true}} = socket),
    do: {:halt, socket |> put_focus() |> coalesce_refresh(:ops)}

  defp handle_info(:home_agents_changed, socket), do: {:halt, socket}

  defp handle_info(
         {:att_tick, token},
         %{assigns: %{home_on: true, home_tick: {token, _}}} = socket
       ) do
    {:halt, socket |> tick(token) |> refresh_home_clock()}
  end

  defp handle_info({:att_tick, _stale}, socket), do: {:halt, socket}

  defp handle_info({:att_toast_expired, change_id}, socket) do
    case socket.assigns.home_toast do
      %{change_id: ^change_id} -> {:halt, assign(socket, home_toast: nil)}
      _other -> {:halt, socket}
    end
  end

  defp handle_info(
         {:att_answered_over, last},
         %{assigns: %{home_answered_until: last}} = socket
       ) do
    # One whose answer can still be taken back stays until it goes out.
    waiting =
      Map.reject(socket.assigns.home_answered, fn {_id, kept} ->
        kept.gone? and kept.undo == nil
      end)

    {:halt,
     socket
     |> assign(home_answered: waiting, home_answered_until: nil)
     |> sync_waiting_stream()}
  end

  defp handle_info({:att_answered_over, _stale}, socket), do: {:halt, socket}

  defp handle_info({:shell_attention, _token}, %{assigns: %{home_on: true}} = socket),
    do: {:halt, coalesce_refresh(socket, :full)}

  defp handle_info({:host_catalog, :updated}, %{assigns: %{home_on: true}} = socket),
    do: {:halt, load(socket)}

  defp handle_info(:fleet_refreshed, %{assigns: %{home_on: true}} = socket),
    do: {:halt, coalesce_refresh(socket, :full)}

  defp handle_info({:domain_focus_changed, _value}, %{assigns: %{home_on: true}} = socket),
    do: {:cont, load(socket)}

  defp handle_info({kind, _value}, %{assigns: %{home_on: true}} = socket)
       when kind in [:attention, :mcpd_cards],
       do: {:cont, coalesce_refresh(socket, :full)}

  defp handle_info({:flow_changed, _run_id}, %{assigns: %{home_on: true}} = socket),
    do: {:cont, coalesce_refresh(socket, :ops)}

  defp handle_info({kind, _payload}, %{assigns: %{home_on: true}} = socket)
       when kind in [:watches, :pr_watch, :schedules],
       do: {:cont, coalesce_refresh(socket, :ops)}

  defp handle_info({:pr_watch_polled, _account, _at}, %{assigns: %{home_on: true}} = socket),
    do: {:cont, coalesce_refresh(socket, :ops)}

  defp handle_info({:workers, _event, _ref}, %{assigns: %{home_on: true}} = socket),
    do: {:cont, coalesce_refresh(socket, :ops)}

  defp handle_info(
         {:ledger_changed, %{tables: tables}},
         %{assigns: %{home_on: true}} = socket
       )
       when is_list(tables) do
    if Enum.any?(tables, &(&1 in ["workers", "sessions", "flow_runs", "pr_watches", "watches"])) do
      {:cont, coalesce_refresh(socket, :ops)}
    else
      {:cont, socket}
    end
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  defp handle_async(:att_refresh, _result, socket), do: {:halt, socket}

  defp handle_async({:home_feed, visit}, {:ok, feed}, socket) do
    socket =
      if socket.assigns.home_on and socket.assigns.home_visit == visit do
        socket
        |> assign(
          home_details: Map.merge(socket.assigns.home_details, feed.details),
          home_feed: AsyncResult.ok(true)
        )
        |> start_quota_retries(feed.visible_rows)
        |> sync_waiting_stream(:if_changed)
      else
        socket
      end

    {:halt, socket}
  end

  defp handle_async({:home_feed, _visit}, _failed, socket) do
    {:halt, assign(socket, home_feed: AsyncResult.ok(false))}
  end

  # load/1 closes the sheet only if its own source answered, so a retry
  # that ends on one source leaves another source's open sheet alone.
  defp handle_async({:att_source, source}, _result, socket) do
    state = Attention.state()

    socket =
      socket
      |> update(:home_retrying, &MapSet.delete(&1, source))
      |> Shell.put_attention(state)
      |> load()

    cond do
      Attention.partial?(state, source) ->
        {:halt,
         put_flash(socket, :error, "A #{source_name(source)} board is still not answering.")}

      Keyword.has_key?(Attention.failing(state), source) ->
        {:halt, put_flash(socket, :error, "#{source_name(source)} is still not answering.")}

      true ->
        {:halt, put_flash(socket, :info, "#{source_name(source)} is answering again.")}
    end
  end

  defp handle_async({:att_retry, visit, session_id}, result, socket) do
    socket =
      if socket.assigns.home_visit == visit do
        retry =
          case result do
            {:ok, retry} -> retry
            _failed -> %{allowed: [], refused: []}
          end

        update(socket, :home_retries, &Map.put(&1, session_id, retry))
        |> sync_waiting_stream()
      else
        socket
      end

    {:halt, socket}
  end

  defp handle_async({:scribe, visit, id}, result, socket) do
    if socket.assigns.home_visit == visit do
      socket = update(socket, :home_approving, &List.delete(&1, id))

      case result do
        {:ok, {:ok, %{change_id: change_id}}} ->
          {:halt,
           socket
           |> settled()
           |> toast("Approved.", change_id)
           |> label(id, "Approved.", change_id)
           |> sync_waiting_stream()}

        {:ok, {:error, reason}} ->
          {:halt, socket |> sync_waiting_stream() |> put_flash(:error, message(reason))}

        {:exit, _} ->
          {:halt,
           socket
           |> sync_waiting_stream()
           |> put_flash(:error, "Could not check the proposal. Try again.")}
      end
    else
      {:halt, socket}
    end
  end

  # The card says so until the machine's next snapshot brings it back.
  defp handle_async({:undo_there, change_id}, result, %{assigns: %{home_undos: undos}} = socket)
       when is_map_key(undos, change_id) do
    {%{id: id, instance: instance} = there, undos} = Map.pop(undos, change_id)

    socket =
      case result do
        {:ok, {:ok, "decided"}} when is_map_key(there, :stays?) ->
          socket |> assign(home_undos: undos) |> put_flash(:info, "Undone on #{instance}.")

        {:ok, {:ok, "decided"}} ->
          socket
          |> assign(home_undos: undos)
          |> decision_state(id, nil)
          |> label(id, "Undone.")
          |> put_flash(:info, "Undone. It's back under Waiting on you.")

        {:ok, {:error, reason}} when reason not in [:gone, :not_found] ->
          socket
          |> assign(home_undos: Map.put(undos, change_id, %{there | sent?: false}))
          |> put_flash(:error, remote_refusal(reason, "undo", instance))

        {:exit, _} ->
          socket
          |> assign(home_undos: Map.put(undos, change_id, %{there | sent?: false}))
          |> put_flash(:error, "#{instance} did not answer. Try again.")

        _changed_since ->
          socket |> assign(home_undos: undos) |> put_flash(:error, message(:changed_since))
      end

    {:halt, sync_waiting_stream(socket)}
  end

  defp handle_async({:undo_there, _change_id}, _result, socket), do: {:halt, socket}

  # It waits here for its machine (ontic.attention.kept_answers), and this page may have heard
  # that before the reply, so the row can be out of the list already.
  defp handle_async({:decision, ref, id, _instance, _}, {:ok, {:ok, {:waits, _}}}, socket) do
    socket = if decisions(socket)[id] == ref, do: decision_state(socket, id, nil), else: socket
    {:halt, socket |> settled() |> sync_waiting_stream()}
  end

  defp handle_async({:decision, ref, id, instance, decision}, result, socket) do
    # The row id includes the peer, and the reply belongs to this request until
    # the row disappears.
    socket =
      with %{^id => ^ref} <- decisions(socket),
           %Row{source: :peer} = row <- Attention.row(socket.assigns.attention, id) do
        case result do
          {:ok, reply} ->
            # A third machine's copy must not take the place of the one they cleared.
            if decision in ~w(mark_handled remove_flag) and match?({:ok, _}, reply),
              do: Shared.settle(row)

            decision_reply(socket, row, decision, reply)

          {:exit, _} ->
            decision_state(socket, id, "#{instance} did not answer. Try again.")
        end
      else
        _ -> socket
      end

    {:halt, sync_waiting_stream(socket)}
  end

  defp handle_async(
         {:answer_all, ref, what},
         result,
         %{assigns: %{home_batches: batches}} = socket
       )
       when is_map_key(batches, ref) do
    {{here, asks}, batches} = Map.pop(batches, ref)

    {there, socket} =
      Enum.map_reduce(asks, assign(socket, home_batches: batches), fn {row, _, _} = ask, socket ->
        reply =
          with {:ok, replies} <- result, do: replies[row.id], else: (_exit -> {:error, :timeout})

        batch_reply(socket, ask, reply)
      end)

    {:halt, socket |> say_batch(what, here, there) |> sync_waiting_stream()}
  end

  # The owner left Home before the machines answered.
  defp handle_async({:answer_all, _ref, _what}, _result, socket), do: {:halt, socket}

  defp handle_async({:att_check, harness}, result, socket) do
    name = harness_text(harness)

    socket =
      case result do
        {:ok, :running} ->
          socket

        {:ok, %{status: :match}} ->
          put_flash(socket, :info, "#{name} works again.")

        {:ok, %{status: :no_answer, version: nil}} ->
          put_flash(socket, :error, "#{name} still does not start.")

        {:ok, _failed} ->
          put_flash(socket, :error, "#{name} still fails the check.")

        {:exit, _reason} ->
          put_flash(socket, :error, "The check stopped. Try again.")
      end

    {:halt, socket}
  end

  defp handle_async({:start_again, id}, result, socket) do
    socket = update(socket, :home_approving, &List.delete(&1, id))

    socket =
      case result do
        {:ok, {kind, text}} ->
          socket |> settled() |> put_flash(kind, text)

        {:exit, _why} ->
          put_flash(socket, :error, "That did not finish. Open the thread to see where it is.")
      end

    {:halt, socket}
  end

  defp handle_async({:flag, id, what, key}, result, socket) do
    socket = update(socket, :home_approving, &List.delete(&1, id))

    socket =
      case result do
        {:ok, {:ok, _ack}} when what == "remove_flag" ->
          socket |> settled() |> toast("Your label is off.", "flag:" <> key)

        {:ok, {:ok, pm}} ->
          socket |> settled() |> put_flash(:info, "Asked #{pm.name} what it needs.")

        {:ok, {:error, reason}} ->
          put_flash(socket, :error, message(reason))

        {:exit, _why} ->
          put_flash(
            socket,
            :error,
            "That did not finish. The ticket still has your label. Try again."
          )
      end

    {:halt, socket}
  end

  defp handle_async(_name, _result, socket), do: {:cont, socket}

  defp refresh_home_clock(socket) do
    now = DateTime.utc_now()

    %{home_quota_ids: quota_ids, home_backlog_at: backlog_at} = socket.assigns

    cond do
      Attention.chat_outcomes_changed?(quota_ids) ->
        socket |> Shell.put_attention(Attention.state(now: now)) |> load()

      backlog_at && DateTime.after?(now, backlog_at) ->
        rows = socket.assigns.attention.rows

        socket
        |> update(:home_lead, &%{&1 | greeting: greeting(now), backlog: backlog(rows, now)})
        |> assign(home_backlog_at: next_backlog_check(rows, now))
        |> update_check_times(now)

      true ->
        socket
        |> update(:home_lead, &%{&1 | greeting: greeting(now)})
        |> update_check_times(now)
    end
  end

  defp update_check_times(socket, now) do
    checks = Attention.check_times(now)

    if checks == socket.assigns.home_checks do
      socket
    else
      socket
      |> assign(home_checks: checks)
      |> push_event("home_checked", Map.new(checks, fn {source, at} -> {source, iso(at)} end))
    end
  end

  defp iso(nil), do: nil
  defp iso(at), do: DateTime.to_iso8601(at)

  defp next_backlog_check(rows, now) do
    for %Row{source: :ontic, at: %DateTime{} = at} <- rows,
        boundary = DateTime.add(at, 3, :day),
        not DateTime.before?(boundary, now),
        reduce: nil do
      nil -> boundary
      first -> if DateTime.before?(boundary, first), do: boundary, else: first
    end
  end

  # What the objects and the lead line need beyond the rows themselves.
  defp load(socket, opts \\ [])

  defp load(%{assigns: %{home_on: true, attention: %Attention{} = state}} = socket, opts) do
    now = DateTime.utc_now()
    focus = Map.get(socket.assigns, :domain_focus, :all)
    async_feed? = Keyword.get(opts, :async_feed?, false)
    guard = OnticWeb.ThreadGuard.home_guard_summary(focus)

    if async_feed? do
      visit = socket.assigns.home_visit
      open = socket.assigns.home_open
      combine = socket.assigns.home_combine
      limit = socket.assigns.home_waiting_limit
      group_by = socket.assigns.home_group_by
      drawn = in_place(state.rows, socket)

      # Read before the list is drawn: names that come later send their rows a second time.
      row_projects = row_projects(state.rows)

      base_lead =
        %{
          greeting: greeting(now),
          backlog: backlog(state.rows, now),
          count: state.count
        }
        |> put_peers(socket.assigns.home_lead, state.rows, focus)
        |> Map.merge(%{
          guard: guard,
          # Drawn above the lead line, so it comes with it and never moves it down later.
          live_ops: Attention.live_operations(focus: focus, now: now),
          group_by: group_by,
          row_projects: row_projects
        })

      socket
      |> assign(
        home_now: now,
        home_checks: Map.new(state.sources, fn {source, check} -> {source, check.checked_at} end),
        home_backlog_at: next_backlog_check(state.rows, now),
        home_quota_ids:
          MapSet.new(for %Row{kind: :quota, data: %{session: s}} <- state.rows, do: s.id),
        home_lead: base_lead,
        home_feed: AsyncResult.loading(),
        home_sheet: failing_sheet(socket.assigns.home_sheet, state)
      )
      |> put_focus()
      |> sync_waiting_stream()
      |> start_async({:home_feed, visit}, fn ->
        shown = visible_rows(drawn, limit, group_by, row_projects)
        rows = Enum.reject(shown, &(&1.source == :peer))

        {linked, cards} = Enum.split_with(rows, &(&1.kind in @handover_link_kinds))
        expanded = Enum.filter(cards, &open?(&1, open))

        details_map = Map.merge(handover_paths(linked), details(expanded, combine))

        %{
          details: details_map,
          visible_rows: rows ++ linked_turns(shown)
        }
      end)
    else
      socket
      |> assign(
        home_now: now,
        home_checks: Map.new(state.sources, fn {source, check} -> {source, check.checked_at} end),
        home_backlog_at: next_backlog_check(state.rows, now),
        home_quota_ids:
          MapSet.new(for %Row{kind: :quota, data: %{session: s}} <- state.rows, do: s.id),
        home_lead:
          lead(state, now)
          |> put_peers(socket.assigns.home_lead, state.rows, focus)
          |> Map.merge(%{
            guard: guard,
            live_ops: Attention.live_operations(focus: focus, now: now),
            group_by: socket.assigns.home_group_by,
            row_projects: row_projects(state.rows)
          }),
        home_feed: AsyncResult.ok(true),
        home_sheet: failing_sheet(socket.assigns.home_sheet, state)
      )
      |> put_focus()
      |> load_details()
      |> sync_waiting_stream(Keyword.get(opts, :redraw, :always))
    end
  end

  defp load(socket, _opts), do: socket

  defp refresh_live_ops(%{assigns: %{home_on: true, home_lead: %{} = lead}} = socket) do
    now = DateTime.utc_now()
    focus = Map.get(socket.assigns, :domain_focus, :all)

    socket
    |> assign(:home_now, now)
    |> assign(
      :home_lead,
      Map.merge(lead, %{
        guard: OnticWeb.ThreadGuard.home_guard_summary(focus),
        live_ops: Attention.live_operations(focus: focus, now: now)
      })
    )
  end

  defp refresh_live_ops(socket), do: socket

  # A session that ends changes no row, only whether an open card offers a restart.
  defp refresh_changes(%{assigns: %{attention: state, home_details: details}} = socket) do
    rows = Enum.filter(state.rows, &(&1.kind == :agent_changed and is_map_key(details, &1.id)))
    assign(socket, home_details: Map.merge(details, detail_rows(:agent_changed, rows)))
  end

  # Resolves each Waiting on you row to its project (`%{key, name}`) in two
  # batched queries (projects + sessions/agents) for By project grouping and
  # clean project attribution on open approval cards.
  defp row_projects([]), do: %{}

  defp row_projects(rows) do
    projects = Projects.list(as: :owner)
    by_id = Map.new(projects, &{&1.id, &1})
    by_slug = Map.new(projects, &{&1.slug, &1})

    by_board =
      for %{workdir: workdir} = p <- projects,
          is_binary(workdir),
          into: %{},
          do: {Path.expand(workdir), p}

    session_ids =
      rows
      |> Enum.flat_map(fn row ->
        [
          row.data[:hold] && row.data.hold.session_id,
          row.data[:item] && row.data.item.refs["session_id"],
          row.data[:session] && row.data.session.id
        ]
      end)
      |> Enum.flat_map(fn id ->
        case id && Ecto.UUID.cast(id) do
          {:ok, uuid} -> [uuid]
          _ -> []
        end
      end)
      |> Enum.uniq()

    session_projects =
      if session_ids == [] do
        %{}
      else
        Repo.all(
          from s in Session,
            left_join: a in Agents.Agent,
            on: a.id == s.agent_id,
            where: s.id in ^session_ids,
            select: {s.id, coalesce(s.project_id, a.project_id)}
        )
        |> Map.new()
      end

    for row <- rows,
        project = resolve_row_project(row, by_id, by_slug, by_board, session_projects),
        into: %{} do
      {row.id, project}
    end
  end

  defp resolve_row_project(%Row{source: :peer, data: data}, _by_id, by_slug, _by_board, _sessions) do
    case get_in(data, [:meta, :project_slug]) do
      slug when is_binary(slug) and slug != "" ->
        case by_slug[slug] do
          %Project{} = p -> %{key: p.slug, name: p.name}
          nil -> %{key: Row.dom_id([slug]), name: slug}
        end

      _ ->
        nil
    end
  end

  defp resolve_row_project(%Row{data: data}, by_id, _by_slug, by_board, session_projects) do
    project =
      cond do
        match?(%Project{}, data[:project]) ->
          data.project

        data[:item] && is_binary(data.item.project_id) ->
          by_id[data.item.project_id]

        data[:watch] && is_binary(data.watch.project_id) ->
          by_id[data.watch.project_id]

        data[:session] && is_binary(data.session.project_id) ->
          by_id[data.session.project_id]

        data[:routine] && is_binary(data.routine.project_id) ->
          by_id[data.routine.project_id]

        data[:hold] && is_binary(data.hold.session_id) ->
          by_id[session_projects[data.hold.session_id]]

        data[:item] && is_binary(data.item.refs["session_id"]) ->
          by_id[session_projects[data.item.refs["session_id"]]]

        data[:session] && is_binary(data.session.id) ->
          by_id[session_projects[data.session.id]]

        data[:ticket] && is_binary(data.ticket.board) ->
          by_board[Path.expand(data.ticket.board)]

        true ->
          nil
      end

    case project do
      %Project{slug: slug, name: name} -> %{key: slug, name: name}
      _ -> nil
    end
  end

  # The machines that dropped out of reach and whose rows Home still shows,
  # the one whose popover is open, and the agents the others run. Kept on
  # the lead, which Home's body already takes.
  defp put_peers(lead, previous, rows, focus) do
    down =
      for peer <- Store.list(),
          peer.enabled and peer[:snapshot] != nil and Remote.down?(peer),
          do: Map.take(peer, [:name, :status, :error, :database_gone, :last_seen_at, :restarting])

    open = previous && previous[:peer_sheet]
    digests = for %Row{source: :peer} = row <- rows, into: %{}, do: {row.id, row.data.digest}
    before = (previous && previous[:digests]) || %{}

    # A settled card that its machine sends with something new, such as the next failure of
    # a routine that ran again, waits again.
    news? = fn {id, state} -> state == :settled and before[id] not in [nil, digests[id]] end

    Map.merge(lead, %{
      peers_down: down,
      restarted: Ontic.Ops.Restarted.at(),
      silent_there: Remote.silent(),
      broken_boards: Enum.filter(Attention.Bw.broken(), &(focus in [:all, &1.domain])),
      board_move: previous && previous[:board_move],
      host: HostCatalog.snapshot(),
      peer_sheet: if(Enum.any?(down, &(&1.name == open)), do: open),
      decisions:
        ((previous && previous[:decisions]) || %{})
        |> Map.take(Enum.map(rows, & &1.id))
        |> Map.reject(news?),
      digests: digests,
      remote_agents: Attention.remote_agents()
    })
  end

  # What Home says with nothing in the index: All clear only when an agent can
  # run here and every source answered (ontic.attention.no_agent).
  defp clear(state, %{host: host} = lead) do
    {restarting, away} = Enum.split_with(lead.peers_down, &Restarting.now?/1)

    silent =
      for(
        {source, _message} <- Attention.failing(state),
        do: silent_name(source, Attention.partial?(state, source))
      ) ++ Enum.map(away, & &1.name)

    cond do
      why = HostCatalog.no_agent(host) ->
        Map.merge(why, %{kind: "stuck", check: true})

      lead.broken_boards != [] ->
        %{
          kind: "stuck",
          lamp: "A board cannot be read",
          line: "Say below what becomes of it."
        }

      silent != [] ->
        %{
          kind: "stuck",
          lamp: "Ontic cannot see everything",
          line:
            "What waits in #{Enum.join(silent, " and ")} may be missing. Tap it below to retry."
        }

      lead.silent_there != [] ->
        names = Enum.map_join(lead.silent_there, " and ", &elem(&1, 0))

        %{
          kind: "stuck",
          lamp: "Ontic cannot see everything",
          line: "What waits on #{names} may be missing."
        }

      Ontic.Instances.starter?() and is_nil(host.checked_at) ->
        %{
          kind: "quiet",
          lamp: "Checking this machine",
          line: "Ontic is looking for agents that can run here."
        }

      restarting != [] ->
        names = Enum.map_join(restarting, " and ", & &1.name)
        verb = if match?([_one], restarting), do: "is", else: "are"

        %{
          kind: "quiet",
          lamp: "#{names} #{verb} restarting",
          line: "What waits there shows again once it is back. No action needed."
        }

      lead[:restarted] ->
        %{kind: "quiet", lamp: "Catching up", line: restarted(lead.restarted), restarted: true}

      true ->
        Map.put(ThreadLive.all_clear(), :kind, "done")
    end
  end

  defp restarted(at),
    do:
      "#{Ontic.Instances.name()} restarted at #{Stamp.clock(at)}. Catching up, no action needed."

  # One line for each source that linked machines have not read for some time, with the
  # machines and what to do.
  defp silent_there(silent) do
    for source <- [:mcpd, :bw, :records],
        names = for({name, sources} <- silent, List.keymember?(sources, source, 0), do: name),
        names != [],
        do: {source, silent_words(source, Enum.join(names, " and "))}
  end

  defp silent_words(:mcpd, names),
    do: "mcpd on #{names} stopped, so approvals from there are missing here. Start it there."

  defp silent_words(:bw, names),
    do: "Tickets from #{names} may be missing here. Home there says which board and why."

  defp silent_words(:records, names),
    do: "The database on #{names} does not answer, so what waits there may be missing here."

  defp silent_name(:records, _partial), do: "the database"
  defp silent_name(source, true), do: "a #{source_name(source)} board"
  defp silent_name(source, false), do: source_name(source)

  # What the focus hides on Home, kept on the lead: the slugs of Your agents
  # of the other domain that need nothing from the owner. Nil under All,
  # which reads nothing.
  defp put_focus(%{assigns: %{home_lead: %{} = lead, attention: state}} = socket) do
    focus = Map.get(socket.assigns, :domain_focus, :all)
    assign(socket, :home_lead, Map.put(lead, :focus, focus_view(state, focus)))
  end

  defp put_focus(socket), do: socket

  defp focus_view(_state, :all), do: nil

  defp focus_view(%Attention{agents: agents}, focus) do
    lookup = DomainFocus.lookup(sessions: Enum.map(agents, & &1.session_id), focus: focus)
    workers = worker_sessions(agents)

    hidden? = fn agent ->
      session = workers[agent.session_id]
      row = if session, do: %{kind: :worker, session: session}, else: agent
      not DomainFocus.matches?(DomainFocus.domain_of(row, lookup), focus)
    end

    %{
      focus: focus,
      agents:
        for(
          a <- agents,
          a.slug != "chief-of-staff" and a.presence not in [:waiting, :stuck] and hidden?.(a),
          into: MapSet.new(),
          do: a.slug
        )
    }
  end

  # The project and domain of each worker row's session. The sidebar places a
  # worker by its project first, and the row itself names only its session.
  defp worker_sessions(agents) do
    case for %{ref: ref, session_id: id} when is_binary(ref) and is_binary(id) <- agents, do: id do
      [] ->
        %{}

      ids ->
        Repo.all(
          from s in Session, where: s.id in ^ids, select: map(s, [:id, :project_id, :domain])
        )
        |> Map.new(&{&1.id, &1})
    end
  end

  defp broken_board(socket, path),
    do: Enum.find(socket.assigns.home_lead.broken_boards, &(&1.path == path))

  defp board_refusal(words) when is_binary(words), do: words
  defp board_refusal(reason), do: message(reason)

  # A sheet stays open only while its source fails, so a source that
  # answers and later fails again never reopens it on its own.
  defp failing_sheet(source, %Attention{} = state) do
    if source && Keyword.has_key?(Attention.failing(state), source), do: source
  end

  defp failing_sheet(_source, _state), do: nil

  @doc "What the object of a local row, or of a linked quota turn, draws beside the row, read now."
  @spec detail(Row.t()) :: map()
  def detail(%Row{source: :peer, kind: :quota, data: %{instance: instance, meta: meta}}) do
    with "" <> _ = slug <- meta[:chat_slug],
         {:ok, %{"allowed" => rows}} <- Remote.thread_act(instance, slug, "retry_list") do
      %{retry: %{allowed: OnticWeb.ThreadLive.Remote.retry_rows(rows), refused: []}}
    else
      _no_answer -> %{retry: :unknown}
    end
  end

  def detail(%Row{kind: :quota, data: %{session: session, agent: agent}}),
    do: %{retry: retry_list(agent, session)}

  def detail(%Row{id: id, kind: kind} = row), do: kind |> detail_rows([row]) |> Map.get(id, %{})

  defp retry_list(agent, session) do
    case Thread.load(agent.slug) do
      %Thread{} = thread -> Thread.retry(thread, session)
      nil -> %{allowed: [], refused: []}
    end
  end

  defp load_details(socket) do
    %{
      attention: state,
      home_open: open,
      home_combine: combine,
      home_lead: lead
    } = socket.assigns

    group_by = (lead && lead[:group_by]) || socket.assigns.home_group_by
    row_projects = (lead && lead[:row_projects]) || %{}

    shown =
      state.rows
      |> in_place(socket)
      |> visible_rows(socket.assigns.home_waiting_limit, group_by, row_projects)

    rows = Enum.reject(shown, &(&1.source == :peer))

    {linked, cards} = Enum.split_with(rows, &(&1.kind in @handover_link_kinds))
    expanded = Enum.filter(cards, &open?(&1, open))

    # A linked machine's conflict brings its own sides, so only its editor is kept.
    drafts = for {"peer-" <> _ = id, text} <- combine, into: %{}, do: {id, %{combine: text}}

    details =
      linked |> handover_paths() |> Map.merge(drafts) |> Map.merge(details(expanded, combine))

    socket = assign(socket, home_details: details)

    start_quota_retries(socket, rows ++ linked_turns(shown))
  end

  # A machine out of reach is asked once it answers.
  defp linked_turns(rows),
    do: for(%Row{source: :peer, kind: :quota, data: %{down: false}} = row <- rows, do: row)

  defp start_quota_retries(socket, rows) do
    visit = socket.assigns.home_visit

    for %Row{kind: :quota} = row <- rows,
        id = turn_id(row),
        not Map.has_key?(socket.assigns.home_retries, id),
        reduce: socket do
      socket ->
        socket
        |> update(:home_retries, &Map.put(&1, id, nil))
        |> start_async({:att_retry, visit, id}, fn -> detail(row).retry end)
    end
  end

  defp turn_id(%Row{source: :peer, id: id}), do: id
  defp turn_id(%Row{data: %{session: session}}), do: session.id

  # A stream sends every row again on each reset, so `:if_changed` sends only the rows that
  # draw differently, each in its place, as long as all stand in the same order. After a tap
  # the reset always goes out, since the browser may have hidden or locked a row by itself.
  defp sync_waiting_stream(socket, mode \\ :always)

  defp sync_waiting_stream(
         %{assigns: %{home_on: true, attention: %Attention{} = state, home_lead: %{} = lead}} =
           socket,
         mode
       ) do
    rows = state.rows
    socket = keep_answered(socket, state)

    kept =
      for {_id, %{gone?: true}} = entry <- socket.assigns.home_answered,
          into: %{},
          do: spoken(entry, socket)

    rows = rows |> with_kept(kept, socket.assigns.home_order) |> in_place(socket)

    group_by = lead[:group_by] || :action

    row_projects =
      for {id, %{project: %{} = project}} <- kept,
          into: lead[:row_projects] || %{},
          do: {id, project}

    groups =
      rows
      |> visible_rows(socket.assigns.home_waiting_limit, group_by, row_projects)
      |> grouped_rows(group_by, row_projects)

    items =
      for {{group_key, group_label, group_rows}, g} <- Enum.with_index(groups),
          {row, i} <- Enum.with_index(group_rows) do
        %{
          id: row.id,
          row: row,
          group_key: group_key,
          group_label: group_label,
          group_index: g,
          row_index: i,
          answered: kept[row.id]
        }
      end

    # While an answered card stands, the batch buttons stand too, so nothing above it moves.
    kept? = kept != %{}
    still? = Enum.any?(kept, fn {_id, kept} -> kept[:waits?] != true end)
    batch = if still?, do: socket.assigns.home_batch, else: batch_buttons(state, lead)
    drawn = drawn(socket, items, {group_by, row_projects})

    # A reset that waits for this render would lose the place of a row sent after it.
    was = if not changed?(socket.assigns, :home_drawn), do: socket.assigns.home_drawn

    socket
    |> assign(
      home_drawn: drawn,
      home_batch: batch,
      home_order: Enum.map(rows, & &1.id),
      home_shelves: Map.new(rows, &{&1.id, &1.shelf}),
      # An empty list has no pointer on it, and cannot say when one leaves.
      home_held: socket.assigns.home_held and rows != [],
      home_lead:
        Map.merge(lead, %{
          kept?: kept?,
          kept_rows: map_size(kept),
          batch: batch,
          row_projects: row_projects
        })
    )
    |> stream_waiting(mode, items, was, drawn)
  end

  defp sync_waiting_stream(socket, _mode), do: socket

  defp stream_waiting(socket, :if_changed, items, %{items: was_items} = was, drawn) do
    if Enum.map(items, & &1.id) == Enum.map(was_items, & &1.id) and shared(was) == shared(drawn) do
      for {item, was_item} <- Enum.zip(items, was_items),
          own(item, drawn) != own(was_item, was),
          reduce: socket,
          do: (socket -> stream_insert(socket, :home_waiting, item))
    else
      stream(socket, :home_waiting, items, reset: true)
    end
  end

  defp stream_waiting(socket, _mode, items, _was, _drawn),
    do: stream(socket, :home_waiting, items, reset: true)

  # What only one row is drawn from: its item, its details and its project's name.
  defp own(item, %{grouping: {_group_by, row_projects}, kept: %{home_details: details}}),
    do: {item, details[item.id], row_projects[item.id]}

  # What every row is drawn from. While one row has an action, all leave room for it.
  defp shared(%{items: items, grouping: {group_by, _row_projects}, kept: kept} = drawn) do
    %{
      drawn
      | items: Enum.any?(items, & &1.row.action),
        grouping: group_by,
        kept: Map.delete(kept, :home_details)
    }
  end

  # Everything a row of the index is drawn from (`index/1`).
  defp drawn(%{assigns: assigns}, items, grouping) do
    %{
      items: items,
      grouping: grouping,
      day: Stamp.today(),
      decisions: assigns.home_lead[:decisions],
      failing: Attention.failing(assigns.attention),
      kept: Map.take(assigns, ~w(home_open home_details home_names home_approving home_retries)a)
    }
  end

  # The batch buttons the index shows now. Clear stale stands beside the backlog line instead
  # while there is one.
  defp batch_buttons(state, lead) do
    batch = batch(state, DateTime.utc_now(), lead[:decisions] || %{})

    for key <- [:thumbs_up, :ack, :stale],
        batch_count(batch[key]) > 1,
        key != :stale or is_nil(lead.backlog),
        do: key
  end

  # While the owner uses the list, every row keeps the place it was drawn in, and one that
  # is new waits at the end (ontic.attention.held_up_first).
  defp in_place(rows, socket) do
    %{home_shelves: shelves, home_order: order} = socket.assigns

    if in_use?(rows, socket) do
      {drawn, new} =
        rows
        |> Enum.map(&%{&1 | shelf: Map.get(shelves, &1.id, :new)})
        |> HoldStill.split(order, & &1.id)

      drawn ++ new
    else
      rows
    end
  end

  # What waited for a quiet moment takes its place.
  defp settle_order(
         %{assigns: %{attention: %Attention{rows: rows}, home_shelves: drawn}} = socket
       ) do
    if Enum.any?(rows, &(Map.get(drawn, &1.id, :new) != &1.shelf)),
      do: socket |> load_details() |> sync_waiting_stream(),
      else: socket
  end

  defp settle_order(socket), do: socket

  # The pointer is on the list, an answered card still stands, or the owner opened a card.
  defp in_use?(_rows, %{assigns: %{home_order: []}}), do: false
  defp in_use?(_rows, %{assigns: %{home_held: true}}), do: true

  defp in_use?(rows, %{assigns: %{home_answered: answered, home_open: open}}) do
    Enum.any?(answered, fn {_id, kept} -> kept.gone? end) or
      Enum.any?(rows, &(&1.id in open and open?(&1, open)))
  end

  # An answered card stays where it was until two seconds after the last
  # answer, so no other card's buttons move under the owner's thumb while they
  # work down the list (ontic.attention.answered_stays). A tap notes the row as
  # it reads then; once the row leaves the list, it is kept.
  defp note_tap(%{assigns: %{home_on: true, attention: %Attention{rows: rows}}} = socket, params) do
    row = answered_for() > 0 && Enum.find(rows, &tapped?(&1, params))

    if row do
      %{home_details: details, home_lead: lead} = socket.assigns

      kept = %{
        row: row,
        details: Map.take(details, [row.id]),
        project: lead && lead[:row_projects][row.id],
        text: nil,
        change_id: nil,
        undo: nil,
        gone?: false
      }

      # The tap before this one has its answer by now, and the toast names it.
      # Later the toast speaks for this tap alone.
      socket
      |> update(:home_answered, fn answered ->
        answered |> Map.new(&spoken(&1, socket)) |> Map.put(row.id, kept)
      end)
      |> Phoenix.LiveView.clear_flash(:info)
    else
      socket
    end
  end

  defp note_tap(socket, _params), do: socket

  defp tapped?(%Row{id: id}, %{"row" => id}), do: true
  defp tapped?(%Row{data: %{hold: %{id: id}}}, %{"hold" => id}), do: true
  defp tapped?(%Row{data: %{hold: %{ref: ref}}}, %{"hold" => ref}), do: true
  defp tapped?(_row, _params), do: false

  defp spoken({id, %{text: nil} = kept}, socket),
    do: {id, %{kept | text: Phoenix.Flash.get(socket.assigns.flash, :info) || "Settled."}}

  defp spoken(entry, _socket), do: entry

  defp label(%{assigns: %{home_answered: answered}} = socket, id, text, change_id \\ nil) do
    case answered do
      %{^id => kept} ->
        kept = %{kept | text: text, change_id: change_id}
        assign(socket, home_answered: %{answered | id => kept})

      _ ->
        socket
    end
  end

  defp keep_answered(%{assigns: %{home_answered: answered}} = socket, %{answered: []})
       when answered == %{},
       do: socket

  defp keep_answered(%{assigns: %{home_answered: answered}} = socket, state) do
    open = MapSet.new(state.rows, & &1.id)

    # Undo brought a kept row back.
    {back, answered} = Map.split_with(answered, fn {id, kept} -> kept.gone? and id in open end)
    new = for {id, kept} <- answered, not kept.gone?, id not in open, do: id

    answered = Enum.reduce(new, answered, &put_in(&2, [&1, :gone?], true))

    # A decision shows its answer and Undo until it goes out, also on a page where
    # nobody tapped (ontic.attention.decision_undo).
    held = Map.new(state.answered, &{&1.id, held(&1, answered[&1.id])})

    sent =
      for {id, %{undo: undo} = kept} <- answered,
          undo != nil or kept[:waits?] == true,
          not is_map_key(held, id),
          do: id

    answered =
      sent
      |> Enum.reduce(answered, fn id, answered ->
        Map.update!(
          answered,
          id,
          &Map.merge(&1, %{undo: nil, waits?: false, text: &1[:sent] || &1.text})
        )
      end)
      |> Map.merge(held)

    new = new ++ sent

    socket =
      socket
      |> assign(home_answered: answered)
      |> update(:home_lead, fn lead ->
        %{lead | decisions: Map.drop(lead.decisions, Map.keys(back))}
      end)

    if new == [] do
      socket
    else
      last = make_ref()
      Process.send_after(self(), {:att_answered_over, last}, answered_for())
      assign(socket, home_answered_until: last)
    end
  end

  defp held(%Row{source: source, data: %{hold: hold}} = row, kept) do
    kept = kept || %{row: row, details: %{}, project: nil, change_id: nil}
    undo = if source == :peer, do: %{row: row.id}, else: %{id: hold.id}
    # An older machine takes no note once the answer is given.
    words = if source != :peer or row.data[:own_words?] == true, do: %{hold: hold, row: row}

    Map.merge(kept, %{
      text: ObjectComponents.kept_words(hold),
      # What it says once it is there.
      sent: ObjectComponents.kept_words(%{hold | answer: Map.delete(hold.answer, "for")}),
      # It can stand for days, so nothing around it waits for it.
      waits?: is_map_key(hold.answer, "for"),
      undo_word: ObjectComponents.undo_word(hold.answer),
      # What an answer began (ontic.attention.answer_acts) cannot be taken back.
      acts?: hold.answer["acts"] == true,
      undo: if(hold.answer["acts"] != true and hold.answer["tried"] != true, do: undo),
      words: words,
      gone?: true
    })
  end

  # Each kept row goes back in front of the row that followed it, and one that
  # this page never listed goes last.
  defp with_kept(rows, kept, _order) when kept == %{}, do: rows

  defp with_kept(rows, kept, order) do
    {rows, _after} =
      order
      |> Enum.reverse()
      |> Enum.reduce({rows, []}, fn id, {rows, following} ->
        rows =
          case kept do
            %{^id => %{row: row}} ->
              at = Enum.find_index(rows, &(&1.id in following)) || length(rows)
              List.insert_at(rows, at, row)

            _ ->
              rows
          end

        {rows, [id | following]}
      end)

    rows ++ for({id, %{row: row}} <- kept, id not in order, do: row)
  end

  defp answered_for, do: Ontic.Env.get(:home_answered_ms, @answered_for)

  defp visible_rows(rows, limit, group_by, row_projects) do
    rows
    |> grouped_rows(group_by, row_projects)
    |> Enum.flat_map(&elem(&1, 2))
    |> Enum.take(limit)
  end

  defp detail_rows(:draft, rows) do
    rows
    |> Enum.map(fn %Row{id: id, data: %{hold: hold, card: card}, who: who} ->
      %{id: id, hold: hold, card: card, who: who[:name] || "An agent"}
    end)
    |> ObjectComponents.prepare_signoffs(nil)
    |> Map.new(&{&1.id, %{signoff: &1.signoff}})
  end

  defp detail_rows(:report, rows) do
    ids = Map.new(rows, &{&1.id, uuid_list(&1.data.item.refs["fact_ids"])})
    facts = ids |> Map.values() |> List.flatten() |> Enum.uniq() |> fact_index()

    Map.new(ids, fn {id, listed} ->
      {id, %{facts: Enum.flat_map(listed, &List.wrap(facts[&1]))}}
    end)
  end

  defp detail_rows(:conflict, rows) do
    conflicts =
      rows
      |> Enum.flat_map(&uuid_list(&1.data.item.refs["conflict_id"]))
      |> fetch_by(Conflict, :id, :id)

    facts =
      conflicts
      |> Map.values()
      |> Enum.flat_map(&Conflict.fact_ids/1)
      |> Enum.uniq()
      |> fact_index()

    labels =
      facts
      |> Map.values()
      |> Enum.map(& &1.predicate)
      |> fetch_by(LinkKind, :key, :label)

    Map.new(rows, fn row ->
      conflict =
        with %{fact_a_id: a, fact_b_id: b} = conflict <-
               conflicts[row.data.item.refs["conflict_id"]],
             %{} = fact <- facts[a],
             %{} = peer <- facts[b] do
          Attention.conflict(conflict, {fact, peer, labels})
        else
          _ -> nil
        end

      {row.id, %{conflict: conflict}}
    end)
  end

  defp detail_rows(:proposal, rows) do
    keys = fn key -> for row <- rows, value = row.data.item.refs[key], do: value end
    kinds = fetch_by(keys.("kind_key"), Kind, :key, :key)
    links = fetch_by(keys.("link_kind_key"), LinkKind, :key, :key)

    Map.new(rows, &{&1.id, %{proposed: proposed(&1.data.item.refs, kinds, links)}})
  end

  defp detail_rows(:agent_changed, rows) do
    # A changed fact, and a change to a project, name no agent.
    changes = Map.new(rows, &{&1.id, %{changes: Ontic.Pending.changes(&1.data.item)}})
    agents = for %Row{data: %{item: %{refs: %{"agent_id" => id}}}} = row <- rows, do: {row.id, id}
    outdated = agents |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Runtime.outdated_agents()

    ids = Enum.map(agents, &elem(&1, 1))
    here = from a in Agents.Agent, where: a.id in ^ids and is_nil(a.archived_at)
    slugs = Map.new(Repo.all(from a in here, select: {a.id, a.slug}))

    for {row_id, agent_id} <- agents, reduce: changes do
      details ->
        path = if slug = slugs[agent_id], do: "/chat/" <> slug
        update_in(details[row_id], &Map.merge(&1, %{outdated?: agent_id in outdated, path: path}))
    end
  end

  defp detail_rows(_kind, _rows), do: %{}

  defp handover_paths(rows) do
    projects = rows |> Enum.map(& &1.data.item.project_id) |> Enum.reject(&is_nil/1)
    slugs = fetch_by(projects, Project, :id, :slug)

    lists =
      Sources.lists_for_items(
        for %Row{data: %{item: %{id: id, refs: %{"step" => "sources"}}}} <- rows, do: id
      )

    Map.new(rows, fn row ->
      item = row.data.item
      slug = slugs[item.project_id]

      {row.id,
       Map.merge(
         %{
           path: if(slug, do: ObjectComponents.handover_href(item, slug)),
           sources: lists[item.id] && lists[item.id].sources
         },
         routine(row, slug)
       )}
    end)
  end

  # A digest's routine facts and where Review facts in the project goes
  # (ontic.attention.routine_confirm).
  defp routine(%Row{kind: :digest, source: source, data: %{item: item}}, slug)
       when source != :peer do
    %{
      routine: Attention.routine_facts(item),
      review_path: if(slug, do: "/projects/#{slug}?review=unreviewed")
    }
  end

  defp routine(_row, _slug), do: %{}

  defp uuid_list(ids) do
    for id <- List.wrap(ids), {:ok, id} <- [Ecto.UUID.cast(id)], do: id
  end

  defp fact_index(ids), do: Map.new(Attention.facts(ids), &{&1.id, &1})

  defp fetch_by([], _schema, _key, _value), do: %{}

  defp fetch_by(keys, schema, key, value) do
    from(row in schema, where: field(row, ^key) in ^Enum.uniq(keys))
    |> Repo.all()
    |> Map.new(fn row ->
      {Map.fetch!(row, key), if(key == value, do: row, else: Map.fetch!(row, value))}
    end)
  end

  defp proposed(%{"kind_key" => key}, kinds, _links) do
    case kinds[key] do
      %Kind{} = kind -> [{"Key", kind.key}, {"Label", kind.label}, {"Family", kind.family}]
      nil -> [{"Key", key}]
    end
  end

  defp proposed(%{"link_kind_key" => key}, _kinds, links) do
    case links[key] do
      %LinkKind{} = kind ->
        [
          {"Key", kind.key},
          {"Label", kind.label},
          {"From", kinds(kind.from_kinds)},
          {"To", kinds(kind.to_kinds)},
          {"Points to", if(kind.object == :value, do: "a value", else: "a node")},
          {"Per subject", to_string(kind.cardinality)}
        ]

      nil ->
        [{"Key", key}]
    end
  end

  defp proposed(%{"board" => board}, _kinds, _links), do: [{"Board", board}]
  defp proposed(_refs, _kinds, _links), do: nil

  defp kinds([]), do: "any kind"
  defp kinds(keys), do: Enum.join(keys, ", ")

  ## The lead line

  defp lead(state, now) do
    %{
      greeting: greeting(now),
      backlog: backlog(state.rows, now),
      count: state.count
    }
  end

  defp backlog(rows, now) do
    cutoff = DateTime.add(now, -3, :day)

    old =
      for %Row{source: :ontic, at: %DateTime{} = at, data: data} <- rows,
          DateTime.before?(at, cutoff),
          do: if(data[:item], do: to_string(data.item.kind), else: "hold")

    if length(old) > 20 do
      %{n: length(old), by_kind: old |> Enum.frequencies() |> Enum.sort_by(&(-elem(&1, 1)))}
    end
  end

  @doc """
  The lead line's greeting for `now` in the time zone the owner picked, else their
  browser's: Morning before noon, Afternoon before 18:00, then Evening. Nil while neither
  is known, so the line never greets by this machine's clock and corrects itself later.
  `now` may carry any offset.
  """
  @spec greeting(DateTime.t()) :: String.t() | nil
  def greeting(%DateTime{} = now) do
    if Stamp.preferences().zone do
      case Stamp.local(now).hour do
        hour when hour < 12 -> "Morning"
        hour when hour < 18 -> "Afternoon"
        _hour -> "Evening"
      end
    end
  end

  ## Taps

  defp handle_event("ctx_open", %{"row" => "waiting-row-" <> id} = params, socket) do
    %{attention: attention, home_details: details} = socket.assigns

    ctx =
      case Attention.row(attention, id) do
        %Row{} = row ->
          open =
            case row_path(row, details) do
              nil ->
                %{
                  label: "Open item",
                  icon: "hero-arrow-right-mini",
                  group: :open,
                  on_pick: JS.push("att_open", value: %{row: id})
                }

              path ->
                %{label: "Open item", icon: "hero-arrow-right-mini", navigate: path}
            end

          actions = if Attention.down?(attention, row), do: [], else: waiting_actions(row)

          row_context(
            params,
            "Waiting item actions",
            [open | actions] ++
              row_snooze(row) ++
              [
                %{
                  label: "Copy title",
                  icon: "hero-document-duplicate-mini",
                  copy: index_title(row)
                }
              ]
          )

        nil ->
          nil
      end

    {:halt, assign(socket, :home_ctx, ctx)}
  end

  defp handle_event("home_check_agents", _params, socket) do
    HostCatalog.check_now()
    {:halt, socket}
  end

  defp handle_event("home_ctx_close", _params, socket),
    do: {:halt, assign(socket, :home_ctx, nil)}

  defp handle_event("home_more", %{"list" => "waiting"}, socket),
    do:
      {:halt,
       socket
       |> update(:home_waiting_limit, &(&1 + @page_size))
       |> load_details()
       |> sync_waiting_stream()}

  # The list says when the owner begins to use it and when they are done.
  defp handle_event("hold_still", %{"on" => on?}, socket) when is_boolean(on?) do
    socket = assign(socket, home_held: on?)
    {:halt, if(on?, do: socket, else: settle_order(socket))}
  end

  defp handle_event("home_more", %{"list" => "agents"}, socket),
    do: {:halt, update(socket, :home_agents_limit, &(&1 + @page_size))}

  defp handle_event("att_" <> _ = event, params, socket) do
    before = Attention.row(socket.assigns.attention, params["row"] || "")
    toast = socket.assigns.home_toast
    socket = if event in @reads, do: socket, else: note_tap(socket, params)
    socket = event |> tap(params, socket) |> refocus(before)

    socket =
      case socket.assigns.home_toast do
        %{text: text, change_id: change_id} = new when new != toast and before != nil ->
          label(socket, before.id, text, change_id)

        _ ->
          socket
      end

    {:halt, sync_waiting_stream(socket)}
  end

  # The thread page takes the taps on a call's own object.
  defp handle_event(_event, %{"hold" => _} = params, socket),
    do: {:cont, note_tap(socket, params)}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp row_snooze(row), do: row |> SnoozeMenu.token() |> List.wrap() |> SnoozeMenu.items()

  defp waiting_actions(%Row{action: :answer} = row) do
    case ObjectComponents.question_link(row) do
      nil ->
        []

      path ->
        [
          %{
            label: "Answer in thread",
            group: :act,
            icon: "hero-chat-bubble-left-mini",
            navigate: path
          }
        ]
    end
  end

  defp waiting_actions(%Row{action: :thumbs_up, id: id}),
    do: [
      %{
        label: "Thumbs up",
        icon: "hero-hand-thumb-up-mini",
        on_pick: JS.push("att_thumbs", value: %{row: id})
      }
    ]

  defp waiting_actions(%Row{action: :skip, id: id, source: source}) do
    skip =
      if source == :peer,
        do: JS.push("att_remote", value: %{row: id, decision: "settle"}),
        else: JS.push("att_settle", value: %{row: id})

    [%{label: "Skip", icon: "hero-x-mark-mini", on_pick: skip}]
  end

  defp waiting_actions(%Row{kind: :failed_commitment, id: id}),
    do: [
      %{
        label: "Retry",
        icon: "hero-arrow-path-mini",
        on_pick: JS.push("att_retry", value: %{row: id})
      },
      %{
        label: "Dismiss",
        icon: "hero-x-mark-mini",
        on_pick: JS.push("att_deny", value: %{row: id})
      }
    ]

  defp waiting_actions(%Row{action: :dismiss, id: id}),
    do: [
      %{
        label: "Dismiss",
        icon: "hero-x-mark-mini",
        on_pick: JS.push("att_deny", value: %{row: id})
      }
    ]

  defp waiting_actions(%Row{action: :got_it, source: source, data: data, id: id}) do
    got_it =
      if source == :peer,
        do: JS.push("att_remote", value: %{row: id, decision: "settle"}),
        else: JS.push("att_settle", value: %{row: id})

    check =
      if match?(%{running?: false}, data[:check]),
        do: [
          %{
            label: "Check again",
            icon: "hero-arrow-path-mini",
            on_pick: JS.push("att_check", value: %{row: id})
          }
        ],
        else: []

    [%{label: "Got it", icon: "hero-check-mini", on_pick: got_it} | check]
  end

  defp waiting_actions(_row), do: []

  # A tap that settled a row tells the .Keys hook which one left, so focus
  # moves to the row that took its place instead of dropping to the page.
  defp refocus(%{assigns: %{home_on: true, attention: state}} = socket, %Row{id: id}) do
    if Attention.row(state, id), do: socket, else: push_event(socket, "att_settled", %{id: id})
  end

  defp refocus(socket, _before), do: socket

  defp tap("att_noop", _params, socket), do: socket
  defp tap("att_dismiss", _params, socket), do: assign(socket, home_toast: nil)
  defp tap("att_toggle", %{"row" => id}, socket), do: toggle_detail(socket, id)

  # The reveal goes out with the patch that opens the object, so the shared
  # Reveal hook (Surfaces.reveal/1) measures it open, not folded.
  defp tap("att_open", %{"row" => id}, socket) do
    case Attention.row(socket.assigns.attention, id) do
      %Row{} = row -> socket |> open_row(row) |> reveal_row(row)
      nil -> socket
    end
  end

  # A lamp opens its sheet only while its source still fails, so a tap that
  # lands after the source answered leaves nothing to reopen later.
  defp tap("att_source", %{"source" => source}, socket) do
    source = source_key(source)

    sheet =
      if socket.assigns.home_sheet == source,
        do: nil,
        else: failing_sheet(source, socket.assigns.attention)

    assign(socket, home_sheet: sheet)
  end

  defp tap("att_source_close", _params, socket), do: assign(socket, home_sheet: nil)

  defp tap("att_peer", %{"peer" => name}, socket) do
    update(socket, :home_lead, fn lead ->
      open = if lead[:peer_sheet] == name, do: nil, else: name
      %{lead | peer_sheet: if(Enum.any?(lead.peers_down, &(&1.name == open)), do: open)}
    end)
  end

  defp tap("att_peer_close", _params, socket),
    do: update(socket, :home_lead, &%{&1 | peer_sheet: nil})

  defp tap("att_peer_retry", %{"peer" => name}, socket) do
    case Peer.retry(name) do
      :ok -> put_flash(socket, :info, "Reaching #{name} again.")
      :not_running -> put_flash(socket, :error, "#{name} is switched off on this machine.")
    end
  end

  # Retry reads only the source they tapped, off the page's process. Each
  # source retries on its own, so one slow source never blocks another's.
  defp tap("att_source_retry", %{"source" => source}, socket) do
    source = source_key(source)

    if source && not MapSet.member?(socket.assigns.home_retrying, source) do
      socket
      |> update(:home_retrying, &MapSet.put(&1, source))
      |> start_async({:att_source, source}, fn -> Attention.refresh(only: source) end)
    else
      socket
    end
  end

  # Only a board that stands there broken is taken from the click.
  defp tap("att_board_stop", %{"path" => path}, socket) do
    with %{} <- broken_board(socket, path),
         {:ok, _board} <- Ontic.Bw.set_watch_on_home(:owner, path, false) do
      socket
      |> load()
      |> put_flash(
        :info,
        "Stopped watching #{Path.basename(path)}. Its project page has the switch."
      )
    else
      nil -> load(socket)
      {:error, reason} -> put_flash(socket, :error, message(reason))
    end
  end

  defp tap("att_board_move", %{"path" => path}, socket) do
    move = if broken_board(socket, path), do: %{path: path, folder: "", error: nil}
    update(socket, :home_lead, &Map.put(&1, :board_move, move))
  end

  defp tap("att_board_folder", %{"path" => path, "folder" => folder}, socket) do
    folder = String.trim(folder)

    with %{} <- broken_board(socket, path),
         {:ok, _board} <- Ontic.Bw.move_board(:owner, path, folder) do
      socket
      |> update(:home_lead, &Map.put(&1, :board_move, nil))
      |> load()
      |> put_flash(:info, "The board is read from #{folder} now.")
    else
      nil ->
        load(socket)

      {:error, reason} ->
        move = %{path: path, folder: folder, error: board_refusal(reason)}
        update(socket, :home_lead, &Map.put(&1, :board_move, move))
    end
  end

  defp tap("att_name", %{"row" => id} = params, socket),
    do: update(socket, :home_names, &Map.put(&1, id, params["name"] || ""))

  defp tap("att_signoff", %{"hold" => ref} = params, socket) do
    row = Attention.row(socket.assigns.attention, params["row"] || "")
    card = (row && row.data[:card]) || Poller.card_for(ref)

    # The card they read, never a newer one.
    approved =
      if (card || %{})["digest"] == params["digest"],
        do: Attention.approve_draft(ref, actor(socket), [card: card] ++ approval(params)),
        else: {:error, :changed}

    case approved do
      {:ok, decided} ->
        socket
        |> poll()
        |> settled()
        |> redraw(ref)
        |> put_flash(:info, approved(decided))

      {:error, reason} ->
        socket |> redraw(ref) |> put_flash(:error, message(reason))
    end
  end

  defp tap("att_deny", %{"hold" => ref} = params, socket) do
    case Attention.deny_draft(ref, actor(socket), Words.clean(params["note"])) do
      {:ok, _hold} ->
        socket
        |> poll()
        |> settled()
        |> redraw(ref)
        |> put_flash(:info, "Denied. Nothing was sent.")

      {:error, reason} ->
        socket |> redraw(ref) |> put_flash(:error, message(reason))
    end
  end

  defp tap(event, %{"row" => id} = params, socket) do
    case Attention.row(socket.assigns.attention, id) do
      %Row{} = row -> act(event, row, params, socket)
      nil -> put_flash(socket, :error, "Already settled. Nothing changed.")
    end
  end

  defp tap("att_group_by", %{"by" => by}, socket) do
    mode = if by == "project", do: :project, else: :action

    socket
    |> assign(home_group_by: mode)
    |> update(:home_lead, fn
      %{} = lead -> Map.put(lead, :group_by, mode)
      other -> other
    end)
    |> load_details()
  end

  defp tap("att_batch_thumbs", _params, socket), do: answer_all(socket, :thumbs_up)
  defp tap("att_batch_ack", _params, socket), do: answer_all(socket, :ack)
  defp tap("att_batch_notes", _params, socket), do: answer_all(socket, :notes)
  defp tap("att_batch_stale", _params, socket), do: answer_all(socket, :stale)

  # One Undo for every machine that a batch button reached.
  defp tap("att_undo", %{"change" => "all:" <> _ = id}, socket) do
    {changes, batches} = Map.pop(socket.assigns.home_batches, id, [])

    Enum.reduce(
      changes,
      assign(socket, home_batches: batches, home_toast: nil),
      &tap("att_undo", %{"change" => &1}, &2)
    )
  end

  defp tap("att_undo", %{"change" => id}, %{assigns: %{home_undos: undos}} = socket)
       when is_map_key(undos, id) do
    %{instance: instance, target: target, sent?: sent?} = there = undos[id]
    socket = assign(socket, home_toast: nil)

    if sent? do
      socket
    else
      socket
      |> assign(home_undos: Map.put(undos, id, %{there | sent?: true}))
      |> start_async({:undo_there, id}, fn ->
        Remote.decide_approval(instance, target, decision: "undo", change: id)
      end)
    end
  end

  defp tap("att_undo", %{"change" => change_id}, socket) do
    case undo(change_id) do
      :ok ->
        socket
        |> assign(home_toast: nil)
        |> settled()
        |> put_flash(:info, undone(change_id))

      {:error, reason} ->
        socket |> assign(home_toast: nil) |> put_flash(:error, message(reason))
    end
  end

  defp tap(_event, _params, socket), do: socket

  defp undone("flag:" <> _key), do: "Undone. The ticket has your label again."
  defp undone(_change_id), do: "Undone. It's back under Waiting on you."

  # No ledger change records a commitment, so its toast names the commitment.
  defp undo("commitment:" <> id), do: Commitment.undo_dismiss(id)

  defp undo("flag:" <> key), do: Attention.put_flag_back(key)

  defp undo("sweep-" <> how) do
    [how, id] = String.split(how, ":", parts: 2)
    change = Repo.get!(Sweeps.Change, id)

    with {:ok, _} <- if(how == "saved", do: Sweeps.undo(change), else: Sweeps.unskip(change)),
         do: :ok
  end

  defp undo(change_id), do: Attention.undo(change_id)

  ## Buttons that answer all

  # What the batch buttons take: the rows here and those of linked machines, but for the ones
  # that are on their way or answered.
  defp batch(state, now, decisions) do
    here = Attention.batch_candidates(state.rows, now: now, state: state)
    {older, there} = state |> Attention.linked_batch(now) |> Map.pop(:older)

    notes = %{state | rows: state.notes}
    here = Map.put(here, :notes, Attention.batch_candidates(state.notes, state: state).ack)
    there = Map.put(there, :notes, Attention.linked_batch(notes, now).ack)

    here
    |> Map.new(fn {what, rows} ->
      {what, {rows, Enum.reject(there[what], &locked?(decisions[&1.id]))}}
    end)
    |> Map.put(:older, older)
  end

  defp batch_count({here, there}), do: length(here) + length(there)

  # The rows here settle in one change at once. Each linked row goes to its own machine, and one
  # that fails stays open with the reason.
  defp answer_all(socket, what) do
    now = socket.assigns.home_now
    {here, there} = batch(socket.assigns.attention, now, decisions(socket))[what]
    done = if here != [] or there == [], do: settle_here(what, here, now)
    socket = if done, do: settled(socket), else: socket

    if there == [],
      do: say_batch(socket, what, done, []),
      else: ask_all(socket, what, done, there)
  end

  defp settle_here(:thumbs_up, rows, _now), do: Attention.batch_thumbs_up(rows)
  defp settle_here(what, rows, _now) when what in [:ack, :notes], do: Attention.batch_ack(rows)
  defp settle_here(:stale, rows, now), do: Attention.batch_clear_stale(rows, now: now)

  defp ask_all(socket, what, done, rows) do
    ref = make_ref()

    asks =
      for %Row{data: data} = row <- rows do
        opts = [
          decision: Attention.linked_decision(what, row),
          digest: data.digest,
          undo?: true
        ]

        {row, {row.kind, data.remote_id}, opts}
      end

    rows
    |> Enum.reduce(socket, &decision_state(&2, &1.id, ref))
    |> assign(home_batches: Map.put(socket.assigns.home_batches, ref, {done, asks}))
    |> start_async({:answer_all, ref, what}, fn ->
      asks
      |> Task.async_stream(
        fn {row, target, opts} ->
          {row.id, Remote.decide_approval(row.data.instance, target, opts)}
        end,
        max_concurrency: 8,
        timeout: :infinity
      )
      |> Map.new(fn {:ok, reply} -> reply end)
    end)
  end

  # The machine's next snapshot can take the row out before its answer is read here.
  defp batch_reply(socket, {row, target, opts}, reply) do
    %Row{id: id, data: %{instance: instance}} = row

    if opts[:decision] == "mark_handled" and match?({:ok, _}, reply), do: Shared.settle(row)

    case reply do
      {:ok, {:undoable, change}} ->
        there = %{id: id, instance: instance, target: target, sent?: false}

        socket =
          socket
          |> update(:home_undos, &Map.put(&1, change, there))
          |> decision_state(id, :settled)

        {{:done, change}, socket}

      {:ok, "already"} ->
        {:gone, decision_state(socket, id, :settled)}

      {:ok, _decided} ->
        {{:done, nil}, decision_state(socket, id, :settled)}

      {:error, reason} when reason in [:gone, :not_found] ->
        {:gone, decision_state(socket, id, :settled)}

      {:error, reason} ->
        socket = if reason == :offline, do: mark_down(socket, instance), else: socket

        socket =
          socket
          |> decision_state(id, remote_refusal(reason, opts[:decision], instance))
          |> update(:home_open, &if(open?(row, &1), do: &1, else: toggle(&1, id)))

        {:stays, socket}
    end
  end

  # What a batch did, here and on the linked machines, with one Undo when all of it can be
  # taken back.
  defp say_batch(socket, _what, {:error, reason}, []),
    do: put_flash(socket, :error, message(reason))

  defp say_batch(socket, what, here, there) do
    {n, changes, confirmed} =
      case here do
        {:ok, %{count: n, change_id: id} = done} ->
          {n, [if(Map.get(done, :undoable?, true), do: id)], done[:confirmed] || 0}

        _none_or_refused ->
          {0, [], 0}
      end

    changes = changes ++ for {:done, change} <- there, do: change
    n = n + Enum.count(there, &match?({:done, _}, &1))
    stay = Enum.count(there, &(&1 == :stays))
    socket = if match?({:error, _}, here), do: say_batch(socket, what, here, []), else: socket

    cond do
      n == 0 and stay == 0 ->
        put_flash(socket, :error, "Already settled there. Nothing changed.")

      n == 0 ->
        put_flash(socket, :error, stays_text(stay))

      nil in changes ->
        put_flash(socket, :info, batch_text(what, n, confirmed) <> also_stay(stay))

      true ->
        id = batch_undo(changes)
        text = batch_text(what, n, confirmed) <> also_stay(stay)

        socket
        |> update(
          :home_batches,
          &if(match?([_], changes), do: &1, else: Map.put(&1, id, changes))
        )
        |> toast(text, id)
    end
  end

  defp batch_undo([change]), do: change
  defp batch_undo(_changes), do: "all:" <> Ecto.UUID.generate()

  defp also_stay(0), do: ""
  defp also_stay(n), do: " " <> stays_text(n)

  defp stays_text(1), do: "1 item stays and says why."
  defp stays_text(n), do: "#{n} items stay and say why."

  defp batch_text(:thumbs_up, n, confirmed), do: batch_thumbs_text(n, confirmed)
  defp batch_text(:ack, n, _confirmed), do: batch_ack_text(n)
  defp batch_text(:notes, 1, _confirmed), do: "Read 1 note."
  defp batch_text(:notes, n, _confirmed), do: "Read #{n} notes."
  defp batch_text(:stale, n, _confirmed), do: batch_stale_text(n)

  defp act("att_remote", %Row{source: :peer} = row, %{"decision" => decision} = params, socket),
    do: remote(socket, row, decision, ObjectComponents.own_words_opts(row, params))

  defp act("att_approve", %Row{source: :peer} = row, params, socket),
    do: remote(socket, row, "approve", ObjectComponents.peer_approval_opts(row, params))

  defp act("att_decide", %Row{source: :peer} = row, %{"choice" => choice} = params, socket),
    do: remote(socket, row, "decide", choice: choice, note: Words.clean(params["note"]))

  defp act("att_answer", %Row{source: :peer, data: %{hold: hold}} = row, params, socket) do
    answers = ObjectComponents.question_answers(hold, params["answers"], params["note"])
    remote(socket, row, "answer", answers: answers)
  end

  defp act("att_deny", %Row{source: :peer, kind: :command_result} = row, _params, socket),
    do: remote(socket, row, "dismiss")

  defp act("att_deny", %Row{source: :peer} = row, params, socket),
    do: remote(socket, row, "deny", ObjectComponents.own_words_opts(row, params))

  defp act("att_retry", %Row{source: :peer, kind: kind} = row, _params, socket)
       when kind in [:failed_routine, :failed_command, :failed_commitment],
       do: remote(socket, row, if(kind == :failed_commitment, do: "retry", else: "run"))

  # It starts a program, which can take a moment, so no tap holds the page.
  defp act("att_retry", %Row{kind: :stuck_session, id: id} = row, _params, socket) do
    with false <- id in socket.assigns.home_approving,
         start when is_function(start) <- starter(row) do
      socket
      |> update(:home_approving, &[id | &1])
      |> start_async({:start_again, id}, start)
    else
      _busy_or_gone -> socket
    end
  end

  defp act("att_retry", %Row{source: :peer, kind: :quota} = row, %{"pair" => pair}, socket),
    do: remote(socket, row, "retry", pair: pair, slug: row.data.meta[:chat_slug])

  defp act("att_thumbs", %Row{source: :peer} = row, _params, socket),
    do: remote(socket, row, "thumbs_up")

  defp act("att_keep", %Row{source: :peer} = row, %{"keep" => keep}, socket),
    do: remote(socket, row, "keep", choice: keep)

  defp act("att_combine", %Row{source: :peer, id: id, data: data}, _params, socket) do
    case data.meta do
      %{conflict: %{draft: draft}} when is_binary(draft) -> put_combine(socket, id, draft)
      _none -> socket
    end
  end

  defp act("att_combine_edit", %Row{source: :peer, id: id}, %{"text" => text}, socket),
    do: put_combine(socket, id, text)

  defp act("att_combine_cancel", %Row{source: :peer, id: id}, _params, socket),
    do: put_combine(socket, id, nil)

  defp act("att_combine_save", %Row{source: :peer, id: id} = row, %{"text" => text}, socket),
    do: socket |> put_combine(id, text) |> remote(row, "combine", note: text)

  defp act(_event, %Row{source: :peer}, _params, socket), do: socket

  defp act("att_approve", %Row{kind: :handover, data: %{item: item}}, _params, socket) do
    case Attention.approve_sources(item.id) do
      {:ok, list} ->
        n = length(list.sources)
        words = if n == 1, do: "Approved 1 source.", else: "Approved #{n} sources."
        socket |> settled() |> put_flash(:info, words)

      {:error, reason} ->
        put_flash(socket, :error, message(reason))
    end
  end

  defp act("att_approve", %Row{kind: :card, data: %{card: card}} = row, _params, socket) do
    case Attention.approve_card(card, actor(socket), socket.assigns.home_names[row.id]) do
      {:ok, _answer} -> socket |> poll() |> put_flash(:info, "Approved. mcpd runs it once.")
      {:error, reason} -> put_flash(socket, :error, message(reason))
    end
  end

  defp act("att_deny", %Row{kind: :card, data: %{card: card}}, _params, socket) do
    case Attention.deny_card(card, actor(socket)) do
      {:ok, _answer} -> socket |> poll() |> put_flash(:info, "Denied. Nothing runs.")
      {:error, reason} -> put_flash(socket, :error, message(reason))
    end
  end

  defp act("att_thumbs", %Row{data: %{item: item}} = row, _params, socket) do
    case Attention.thumbs_up(item.id) do
      {:ok, %{change_id: change_id, confirmed: n}} ->
        socket
        |> settled()
        |> toast(thumbs_text(row.kind, n), change_id)

      {:error, reason} ->
        socket |> settled() |> put_flash(:error, message(reason))
    end
  end

  defp act("att_routine", %Row{kind: :digest, data: %{item: item}}, _params, socket) do
    case Attention.confirm_routine(item.id) do
      {:ok, %{change_id: change_id, confirmed: n}} ->
        socket
        |> settled()
        |> toast("Confirmed #{n} #{if n == 1, do: "fact", else: "facts"}.", change_id)

      {:error, reason} ->
        socket |> settled() |> put_flash(:error, message(reason))
    end
  end

  defp act("att_keep", %Row{data: %{item: item}}, %{"keep" => keep}, socket)
       when keep in ~w(a b both) do
    case Attention.resolve_conflict(item.id, String.to_existing_atom(keep)) do
      {:ok, %{change_id: change_id}} ->
        socket
        |> settled()
        |> toast("Conflict resolved.", change_id)

      {:error, reason} ->
        put_flash(socket, :error, message(reason))
    end
  end

  # Combine opens the editor in place with the card's draft; Save writes
  # the one value through Ontic.Ontology.combine/3.
  defp act("att_combine", %Row{id: id}, _params, socket) do
    case socket.assigns.home_details[id] do
      %{conflict: %{draft: draft}} when is_binary(draft) -> put_combine(socket, id, draft)
      _ -> socket
    end
  end

  defp act("att_combine_edit", %Row{id: id}, %{"text" => text}, socket),
    do: put_combine(socket, id, text)

  defp act("att_combine_cancel", %Row{id: id}, _params, socket), do: put_combine(socket, id, nil)

  defp act("att_combine_save", %Row{id: id, data: %{item: item}}, %{"text" => text}, socket) do
    case Attention.combine_conflict(item.id, text) do
      {:ok, %{change_id: change_id}} ->
        label = get_in(socket.assigns.home_details, [id, :conflict, :label]) || "value"

        socket
        |> put_combine(id, nil)
        |> settled()
        |> toast("Combined into one #{label}.", change_id)

      {:error, reason} ->
        socket |> put_combine(id, text) |> put_flash(:error, message(reason))
    end
  end

  defp act(
         "att_proposal",
         %Row{id: id, data: %{item: %{id: item_id, refs: %{"scribe_proposal" => _}}}},
         _,
         socket
       ) do
    if id in socket.assigns.home_approving do
      socket
    else
      socket
      |> update(:home_approving, &[id | &1])
      |> start_async({:scribe, socket.assigns.home_visit, id}, fn ->
        Attention.approve_proposal(item_id)
      end)
    end
  end

  defp act("att_proposal", %Row{data: %{item: item}}, params, socket) do
    domain = if params["domain"] == "work", do: :work, else: :personal

    case Attention.approve_proposal(item.id, domain) do
      {:ok, %{change_id: change_id}} -> socket |> settled() |> toast("Approved.", change_id)
      {:ok, _board} -> socket |> settled() |> put_flash(:info, "Board added.")
      {:error, reason} -> put_flash(socket, :error, message(reason))
    end
  end

  defp act(
         "att_change",
         %Row{kind: :agent_changed, data: %{item: %{refs: %{"agent_id" => id}}}},
         %{"do" => "restart"},
         socket
       ) do
    case Runtime.restart_outdated(id) do
      0 -> put_flash(socket, :info, "No sessions need a restart.")
      1 -> put_flash(socket, :info, "Restart requested for one session.")
      n -> put_flash(socket, :info, "Restart requested for #{n} sessions.")
    end
    |> refresh_changes()
  end

  defp act("att_change", %Row{data: %{item: _}} = row, %{"do" => what}, socket)
       when what in ~w(restore confirm override), do: change(socket, row, what)

  defp act("att_settle", %Row{kind: :eval_change, data: %{waiting: %{change: change}}}, _, socket) do
    case Sweeps.save(change) do
      {:ok, saved} ->
        socket
        |> settled()
        |> toast("Saved as v#{saved.saved_version}.", "sweep-saved:" <> saved.id)

      {:error, reason} ->
        socket |> settled() |> put_flash(:error, message(reason))
    end
  end

  defp act("att_deny", %Row{kind: :eval_change, data: %{waiting: %{change: change}}}, _, socket) do
    case Sweeps.skip(change) do
      {:ok, _} -> socket |> settled() |> toast("Skipped.", "sweep-skipped:" <> change.id)
      {:error, reason} -> socket |> settled() |> put_flash(:error, message(reason))
    end
  end

  defp act("att_settle", %Row{kind: :agent_changed, data: %{item: item}}, _params, socket) do
    case Attention.settle(item.id) do
      {:ok, kept} -> socket |> settled() |> toast("Kept the change.", kept.settled_change_id)
      {:error, reason} -> put_flash(socket, :error, message(reason))
    end
  end

  defp act("att_settle", %Row{kind: kind, data: %{item: item}}, _params, socket)
       when kind in [:handover, :proposal] do
    case Attention.skip(item.id) do
      {:ok, skipped} ->
        socket
        |> settled()
        |> toast("Skipped.", skipped.settled_change_id)

      {:error, reason} ->
        put_flash(socket, :error, message(reason))
    end
  end

  defp act("att_settle", %Row{data: %{item: item}}, _params, socket) do
    case Attention.settle(item.id) do
      # The note of an agent can be taken back, as its Thumbs up can.
      {:ok, %{kind: :report} = read} ->
        socket |> settled() |> toast("Got it.", read.settled_change_id)

      {:ok, _} ->
        settled(socket)

      {:error, reason} ->
        put_flash(socket, :error, message(reason))
    end
  end

  defp act("att_move", %Row{data: %{item: %{kind: :thread_move} = item}}, _params, socket) do
    case Threads.Move.accept(item) do
      {:ok, _thread} ->
        socket |> settled() |> put_flash(:info, "Moved. It goes on in the project.")

      {:error, text} ->
        put_flash(socket, :error, text)
    end
  end

  defp act("att_stay", %Row{data: %{item: %{kind: :thread_move} = item}}, _params, socket) do
    case Threads.Move.decline(item) do
      {:ok, _item} -> socket |> settled() |> put_flash(:info, "The thread stays where it is.")
      {:error, text} -> put_flash(socket, :error, text)
    end
  end

  # Runs in the background and says itself when it is done, also on every other page.
  defp act("att_check", %Row{data: %{check: %{harness: harness}}} = row, _params, socket) do
    socket
    |> open_row(row)
    |> start_async({:att_check, harness}, fn -> Ontic.Canary.Card.check_again(harness) end)
  end

  defp act("att_ack", %Row{} = row, %{"how" => "mark"}, socket) do
    case Attention.ack(row) do
      {:ok, _ack} -> socket |> settled() |> put_flash(:info, "Marked handled.")
      {:error, reason} -> put_flash(socket, :error, message(reason))
    end
  end

  # The board or the PM's session can take a moment, so no tap holds the page.
  defp act("att_flag", %Row{kind: :bw, id: id} = row, %{"decision" => what}, socket)
       when what in ~w(remove_flag ask_question) do
    if id in socket.assigns.home_approving do
      socket
    else
      socket
      |> update(:home_approving, &[id | &1])
      |> start_async({:flag, id, what, row.data.ticket.key}, fn ->
        if what == "remove_flag",
          do: Attention.remove_flag(row),
          else: Attention.ask_question(row)
      end)
    end
  end

  defp act("att_approve", %Row{kind: :routine_proposal, data: %{hold: hold}}, params, socket) do
    case Holds.approve(:owner, hold, ObjectComponents.approval_opts(params)) do
      {:ok, _} ->
        socket |> settled() |> put_flash(:info, ObjectComponents.approval_done(params))

      {:error, :decided} ->
        socket |> settled() |> put_flash(:error, "Already decided elsewhere. Nothing changed.")

      {:error, reason} ->
        put_flash(socket, :error, ObjectComponents.approval_failed(reason))
    end
  end

  defp act("att_deny", %Row{kind: :decision_ask, data: %{hold: hold}}, params, socket) do
    case Holds.deny(:owner, hold, params["note"]) do
      {:ok, _} ->
        word = ObjectComponents.dismiss_word(hold)
        said = if word == "Dismiss", do: "Dismissed.", else: word <> "."
        socket |> settled() |> put_flash(:info, said)

      {:error, reason} ->
        put_flash(socket, :error, message(reason))
    end
  end

  defp act("att_deny", %Row{kind: :routine_proposal, data: %{hold: hold}}, params, socket) do
    case Holds.deny(:owner, hold, params["note"]) do
      {:ok, _} -> socket |> settled() |> put_flash(:info, "Routine dismissed.")
      {:error, reason} -> put_flash(socket, :error, message(reason))
    end
  end

  defp act(
         "att_approve",
         %Row{kind: :pm_proposal, data: %{proposal: prop, project: project}},
         _params,
         socket
       ) do
    case Ontic.Workers.Proposal.decide(project, prop.id, :accept) do
      {:ok, _} ->
        Ontic.Workers.Server.reconcile(project.id)
        socket |> settled() |> put_flash(:info, "Accepted #{prop.ticket}.")

      {:error, reason} ->
        put_flash(socket, :error, if(is_binary(reason), do: reason, else: message(reason)))
    end
  end

  defp act(
         "att_deny",
         %Row{kind: :pm_proposal, data: %{proposal: prop, project: project}},
         _params,
         socket
       ) do
    _ = Ontic.Workers.Proposal.decide(project, prop.id, :dismiss)
    socket |> settled() |> put_flash(:info, "Dismissed #{prop.ticket}.")
  end

  defp act(
         "att_decide",
         %Row{kind: :decision_ask, data: %{hold: hold}},
         %{"choice" => choice} = params,
         socket
       ) do
    case OnticWeb.ThreadGuard.answer_decision(hold.id, choice, params["note"]) do
      {:ok, _} -> settled(socket)
      {:error, reason} -> put_flash(socket, :error, message(reason))
    end
  end

  defp act("att_keep_watch", %Row{kind: :paused_watch, data: %{watch: w}}, _params, socket) do
    _ = Ontic.Jobs.WatchReaper.keep(w.id)
    socket |> settled() |> put_flash(:info, "Timer resumed.")
  end

  defp act("att_stop_watch", %Row{kind: :paused_watch, data: %{watch: w}}, _params, socket) do
    _ = Ontic.Watches.cancel_by_owner(w.id)
    socket |> settled() |> put_flash(:info, "Timer stopped.")
  end

  defp act(
         "att_stop_pr_watch",
         %Row{kind: :errored_pr_watch, data: %{pr_watch: w}},
         _params,
         socket
       ) do
    case Ontic.PrWatcher.stop(w.id) do
      {:ok, _watch} ->
        socket |> settled() |> put_flash(:info, "Stopped watching pull request.")

      {:error, :not_found} ->
        socket |> settled() |> put_flash(:error, "That pull request watch was already stopped.")

      {:error, reason} ->
        put_flash(socket, :error, message(reason))
    end
  end

  defp act("att_retry", %Row{kind: :failed_commitment, data: %{commitment: c}}, _params, socket) do
    _ = OnticWeb.ThreadGuard.retry_commitment(c.id)
    socket |> settled() |> put_flash(:info, "Retrying commitment.")
  end

  defp act("att_deny", %Row{kind: :failed_commitment, data: %{commitment: c}}, _params, socket) do
    case Commitment.dismiss(c.id) do
      :ok -> socket |> settled() |> toast("Dismissed.", "commitment:" <> c.id)
      {:error, reason} -> socket |> settled() |> put_flash(:error, message(reason))
    end
  end

  defp act("att_retry", %Row{kind: :failed_routine, data: %{schedule: s}}, _params, socket) do
    _ = Ontic.Schedules.run_now(s)
    socket |> settled() |> put_flash(:info, "Running #{s.name} now.")
  end

  defp act("att_deny", %Row{kind: :failed_routine} = row, _params, socket) do
    case Attention.ack(row) do
      {:ok, _ack} -> socket |> settled() |> put_flash(:info, "Dismissed.")
      {:error, reason} -> put_flash(socket, :error, message(reason))
    end
  end

  # The row holds no script, so a run starts from the routine as it reads now.
  defp act("att_retry", %Row{kind: :failed_command, data: data}, _params, socket) do
    with %Routine{deleted_at: nil} = routine <- CommandRoutines.get(data.routine.id),
         {:ok, _run} <- CommandRoutines.run_now(routine, :owner) do
      socket |> settled() |> put_flash(:info, started_text(data.agent))
    else
      {:error, {:running, _run}} -> put_flash(socket, :error, "It is running now.")
      {:error, reason} -> put_flash(socket, :error, message(reason))
      _deleted -> socket |> settled() |> put_flash(:error, "Already settled. Nothing changed.")
    end
  end

  # A failure carries the text that waits, so putting it away takes both.
  defp act("att_deny", %Row{kind: :failed_command, data: data}, _params, socket) do
    :ok = CommandRoutines.dismiss_failure(data.routine.id)
    if data.said, do: :ok = CommandRoutines.dismiss_result(data.said.id)

    socket
    |> settled()
    |> put_flash(:info, "Dismissed. It comes back if it still fails in 6 days.")
  end

  defp act("att_deny", %Row{kind: :command_result, data: %{run: run}}, _params, socket) do
    :ok = CommandRoutines.dismiss_result(run.id)
    socket |> settled() |> put_flash(:info, "Dismissed.")
  end

  defp act("att_send_again", %Row{kind: kind, data: data}, _params, socket)
       when kind in [:failed_command, :command_result] do
    run = if kind == :failed_command, do: data.said, else: data.run

    case run && CommandRoutines.send_again(run.id) do
      {:ok, _run} ->
        socket |> settled() |> put_flash(:info, "Sending it to #{data.reader || "its agent"}.")

      {:error, reason} ->
        put_flash(socket, :error, message(reason))

      nil ->
        socket
    end
  end

  defp act("att_retry", %Row{kind: :quota} = row, %{"pair" => pair}, socket) do
    case retry(row, pair) do
      {:ok, label} ->
        socket |> settled() |> put_flash(:info, "Running it again on #{label}.")

      {:error, reason} ->
        put_flash(socket, :error, message(reason))
    end
  end

  defp act(_event, _row, _params, socket), do: socket

  # What Start it again runs: the Retry of the thread or worker, for the session the row shows.
  defp starter(%Row{source: :peer, data: data}) do
    session = String.replace_prefix(data.remote_id, "stuck-", "")

    cond do
      not Remote.startable?(data) -> nil
      data.worker? -> fn -> RailTriage.run(:retry, data.thread.slug, data.instance, session) end
      true -> fn -> LinkedRows.retry(data.instance, data.thread.slug, session) end
    end
  end

  defp starter(%Row{data: %{start?: true, path: "/chat/" <> slug, session: session}}),
    do: fn -> RailTriage.run(:retry, slug, nil, session.id) end

  defp starter(%Row{data: %{again?: true, path: "/chat/" <> slug}}),
    do: fn -> RailTriage.run(:try_again, slug, nil, nil) end

  defp starter(_row), do: nil

  defp change(socket, row, what) do
    case Attention.agent_change(row.data.item.id, String.to_existing_atom(what)) do
      {:ok, _} -> socket |> settled() |> put_flash(:info, change_text(what))
      {:error, reason} -> put_flash(socket, :error, message(reason))
    end
  end

  # What a machine answers a decision its release does not take
  # (OnticWeb.Peer.OperatorController's wrong_decision).
  @older_refusal "That decision does not fit this item."

  @doc false
  def approve_remote(socket, row), do: remote(socket, row, "approve")

  defp locked?(state), do: is_reference(state) or state == :settled

  defp decisions(%{assigns: %{home_on: true, home_lead: lead}}), do: lead.decisions
  defp decisions(%{assigns: %{remote: %{decisions: decisions}}}), do: decisions
  defp decisions(_socket), do: %{}

  defp in_scope?(%{home_on: true}, _row), do: true

  defp in_scope?(%{remote: %{} = remote, attention: attention}, row),
    do: OnticWeb.ThreadLive.Remote.answers?(attention, remote, row)

  defp in_scope?(_assigns, _row), do: false

  defp remote(socket, row, decision, answer \\ [])

  defp remote(%{assigns: %{attention: state}} = socket, %Row{data: data} = row, decision, answer) do
    instance = data.instance

    cond do
      not in_scope?(socket.assigns, row) or locked?(decisions(socket)[row.id]) ->
        socket

      Attention.down?(state, row) and not KeptAnswers.keeps?(row, [decision: decision] ++ answer) ->
        put_flash(socket, :error, "#{Reach.away(instance)} This waits until it is back.")

      true ->
        opts = [
          decision: decision,
          confirm: Remote.confirm(row, socket.assigns.home_names[row.id]),
          digest: data.digest,
          undo?: socket.assigns.home_on
        ]

        opts = opts ++ answer

        ref = make_ref()
        key = {:decision, ref, row.id, instance, decision}

        socket
        |> update(:home_open, fn open ->
          if not socket.assigns.home_on or open?(row, open), do: open, else: toggle(open, row.id)
        end)
        |> decision_state(row.id, ref)
        |> start_async(key, fn ->
          with {:ok, "kept"} <- KeptAnswers.answer(row, opts),
               do: {:ok, {:kept, Words.kept(opts[:choice], opts[:note])}}
        end)
    end
  end

  defp decision_state(socket, id, state) do
    owner = if socket.assigns.home_on, do: :home_lead, else: :remote

    update(socket, owner, fn lead ->
      decisions =
        if state, do: Map.put(lead.decisions, id, state), else: Map.delete(lead.decisions, id)

      %{lead | decisions: decisions}
    end)
  end

  defp decision_reply(
         socket,
         %Row{id: id, kind: kind, data: %{instance: instance} = data} = row,
         decision,
         reply
       ) do
    case reply do
      {:ok, "already"} ->
        socket
        |> decision_state(id, :settled)
        |> put_flash(:error, "Already settled on #{instance}. Nothing changed.")

      {:ok, {:kept, answer}} ->
        socket |> decision_state(id, nil) |> put_kept(id, answer)

      # The row stays in the list, and its next snapshot says what came of it.
      {:ok, {:undoable, change_id}} when decision == "confirm" ->
        there = %{id: id, instance: instance, target: {kind, data.remote_id}, sent?: false}

        socket
        |> update(:home_undos, &Map.put(&1, change_id, Map.put(there, :stays?, true)))
        |> decision_state(id, nil)
        |> toast(remote_text("decided", decision, kind, instance), change_id)

      {:ok, outcome} when decision in ~w(ask_question restart confirm) and is_binary(outcome) ->
        socket
        |> decision_state(id, nil)
        |> put_flash(:info, remote_text(outcome, decision, kind, instance))

      {:ok, {:undoable, change_id}} ->
        text = remote_text("decided", decision, kind, instance)
        there = %{id: id, instance: instance, target: {kind, data.remote_id}, sent?: false}

        socket
        |> update(:home_undos, &Map.put(&1, change_id, there))
        |> decision_state(id, :settled)
        |> label(id, text, change_id)
        |> toast(text, change_id)

      {:ok, outcome} ->
        text = remote_text(outcome, decision, kind, instance)

        socket
        |> update(:home_names, &Map.delete(&1, id))
        |> decision_state(id, :settled)
        |> keep_card(row, decision)
        |> label(id, text)
        |> put_flash(:info, text)

      {:error, :offline} ->
        socket
        |> mark_down(instance)
        |> decision_state(id, remote_refusal(:offline, decision, instance))

      {:error, reason} when reason in [:gone, :not_found] ->
        socket
        |> decision_state(id, :settled)
        |> put_flash(:error, "Already settled on #{instance}. Nothing changed.")

      {:error, reason} ->
        decision_state(socket, id, remote_refusal(reason, decision, instance))
    end
  end

  # A linked thread's page keeps the card they answered, with what they said, while that
  # machine shows the thread here.
  defp keep_card(
         %{assigns: %{home_on: false, remote: %{answered: _, closed: false}}} = socket,
         row,
         said
       ) do
    case OnticWeb.ThreadLive.Remote.answered(row, said) do
      nil -> socket
      card -> OnticWeb.ThreadLive.Remote.keep_card(socket, card)
    end
  end

  defp keep_card(socket, _row, _decision), do: socket

  # The machine holds the answer for its few seconds. The page shows that at once, and
  # its next snapshot says the same.
  defp put_kept(%{assigns: %{attention: state}} = socket, id, answer) do
    {[row], rows} = Enum.split_with(state.rows, &(&1.id == id))
    hold = %{row.data.hold | answer: answer, answer_at: DateTime.utc_now()}
    row = put_in(row.data.hold, hold)
    state = %{state | rows: rows, answered: [row | state.answered], count: state.count - 1}
    socket |> Shell.put_attention(state) |> load()
  end

  # How an older machine took the owner's words (`Remote.decide_approval/3`).
  @older ~w(older noted note_lost)

  @doc "Why a decision sent to the machine `instance` did not settle, in words."
  @spec remote_refusal(term(), String.t(), String.t()) :: String.t()
  def remote_refusal(reason, decision, instance) do
    case reason do
      :timeout ->
        "#{instance} did not answer. Check the item and try again."

      :offline ->
        "#{Reach.away(instance)} Try again once it is back."

      :updating ->
        "#{instance} is updating to a newer release. Try again in a minute."

      :no_mcpd ->
        "mcpd on #{instance} is not connected. This waits until it is back."

      # Only an older Ontic asks where this page draws no field for it.
      :short_name ->
        "#{instance} wants the target's short name typed. Update Ontic there."

      # A machine on an older Ontic refuses a decision it does not know.
      {:refused, @older_refusal} ->
        if Remote.home_decision?(decision),
          do: "#{instance} can't clear this from here yet. Update Ontic there.",
          else: @older_refusal

      {:refused, text} ->
        text
    end
  end

  @doc """
  What a decision on a row of `kind` did on the machine `instance`, by its `outcome` there:
  in the words of the button that sent it, as this machine's own rows say it.
  """
  @spec remote_text(String.t() | {:retried, String.t()}, String.t(), atom(), String.t()) ::
          String.t()
  def remote_text(outcome, _decision, _kind, instance) when outcome in @older,
    do: remote_text(outcome, instance)

  def remote_text({:retried, login}, _decision, _kind, instance),
    do: "Running it again on #{login}, on #{instance}."

  def remote_text(_outcome, "deny", :routine_proposal, instance),
    do: remote_text("dismiss", instance)

  def remote_text(_outcome, "settle", kind, instance) when kind in [:handover, :proposal],
    do: "Skipped on #{instance}."

  def remote_text(_outcome, "approve", :pm_proposal, instance), do: "Accepted on #{instance}."

  def remote_text(_outcome, "settle", :agent_changed, instance),
    do: "Kept the change on #{instance}."

  def remote_text(_outcome, "allow_session", :tool_hold, instance),
    do: "Allowed in this thread on #{instance}."

  def remote_text(_outcome, "allow_session", _kind, instance),
    do: "Allowed for this session on #{instance}."

  def remote_text(_outcome, decision, _kind, instance), do: remote_text(decision, instance)

  @doc "What a decision sent to the machine `instance` did."
  @spec remote_text(String.t(), String.t()) :: String.t()
  def remote_text("noted", instance),
    do: "#{instance} runs an older Ontic. Your answer went, and your note as a message."

  def remote_text("note_lost", instance),
    do: "Your answer went to #{instance}, but your note did not. Write it in the thread there."

  def remote_text("older", instance),
    do:
      "#{instance} runs an older Ontic. The agent there gets your words, and the card is closed."

  def remote_text("deny", instance), do: "Denied on #{instance}."
  def remote_text("allow_once", instance), do: "Allowed once on #{instance}."
  def remote_text("raise_limit", instance), do: "Allowed, and raised the limit on #{instance}."
  def remote_text("thumbs_up", instance), do: "Thumbs up on #{instance}."
  def remote_text("remove_flag", instance), do: "Your label is off on #{instance}."
  def remote_text("ask_question", instance), do: "Asked the agent on #{instance} what it needs."
  def remote_text("mark_handled", instance), do: "Marked handled on #{instance}."
  def remote_text("clear", instance), do: "Cleared on #{instance}."
  def remote_text("settle", instance), do: "Settled on #{instance}."
  def remote_text("restore", instance), do: "Restored on #{instance}."
  def remote_text("restart", instance), do: "Restart requested on #{instance}."
  def remote_text("confirm", instance), do: "Facts confirmed on #{instance}."
  def remote_text("decide", instance), do: "Decision recorded on #{instance}."
  def remote_text("answer", instance), do: "Answers sent to #{instance}."
  def remote_text("dismiss", instance), do: "Dismissed on #{instance}."
  def remote_text("retry", instance), do: "Retrying it on #{instance}."
  def remote_text("send_again", instance), do: "Sending it again on #{instance}."
  def remote_text("save", instance), do: "Saved on #{instance}."
  def remote_text("skip", instance), do: "Skipped on #{instance}."
  def remote_text("run", instance), do: "Running it now on #{instance}."
  def remote_text("keep_watch", instance), do: "Timer resumed on #{instance}."
  def remote_text("stop_watch", instance), do: "Timer stopped on #{instance}."

  def remote_text(resolve, instance) when resolve in ~w(keep combine),
    do: "Conflict resolved on #{instance}."

  def remote_text(_approve, instance), do: "Approved on #{instance}."

  # Keeps the machine's rows on screen with their buttons off.
  defp mark_down(socket, instance) do
    update(socket, :attention, fn state ->
      rows =
        Enum.map(state.rows, fn
          %Row{source: :peer, data: %{instance: ^instance} = data} = row ->
            %{row | data: %{data | down: true}}

          row ->
            row
        end)

      %{state | rows: rows}
    end)
  end

  # Retry on a quota-ended turn saves the pair they tapped as the thread's
  # pick and runs the turn again there, as the thread page's Retry does
  # (Thread.retry_on/3), so a profile that is off or unknown is refused and
  # nothing starts (ontic.domains.req.retry_list).
  @doc false
  def retry(%Row{data: %{session: session, agent: agent}}, pair) do
    with {harness, profile} <- parse_pair(pair) || {:error, :unknown_pair},
         {:ok, _id} <- Thread.retry_on(agent, session.thread_id, {harness, profile}) do
      {:ok, Thread.pair_label(harness, profile)}
    end
  end

  defp parse_pair(pair) when is_binary(pair) do
    with [h, profile] <- String.split(pair, ":", parts: 2),
         harness when not is_nil(harness) <- Grid.harness(h) do
      {harness, profile}
    else
      _ -> nil
    end
  end

  defp parse_pair(_pair), do: nil

  # A tap that settled something: the page reads the state again at once
  # and hands it to every other page, ahead of the ledger's notice.
  defp settled(socket) do
    :ok = Attention.broadcast(from: self())
    socket |> Shell.put_attention(Attention.state()) |> load()
  end

  # A draft's sign-off shows in a thread's stream and, on Home too, pinned
  # under the header; ThreadLive redraws both from the hold as it reads now.
  defp redraw(socket, ref), do: ThreadLive.put_hold(socket, Holds.get(ref))

  # A card mcpd decided leaves the next poll; run that poll now.
  defp poll(socket) do
    Poller.poll()
    socket
  catch
    :exit, _ -> socket
  end

  # Who mcpd records as deciding: their signed-in user on Ontic.
  defp actor(socket) do
    case socket.assigns[:current_scope] do
      %{user: %{id: id}} -> "ontic-user-#{id}"
      _ -> "ontic-user"
    end
  end

  # The Undo toast stays 8 seconds, as the fact toast does.
  defp toast(socket, text, change_id) do
    Process.send_after(self(), {:att_toast_expired, change_id}, @toast_for)
    assign(socket, home_toast: %{text: text, change_id: change_id})
  end

  defp thumbs_text(:digest, _n), do: "Thumbs up on the digest."
  defp thumbs_text(_report, 0), do: "Thumbs up. No facts to confirm."
  defp thumbs_text(_report, 1), do: "Thumbs up. 1 fact confirmed."
  defp thumbs_text(_report, n), do: "Thumbs up. #{n} facts confirmed."

  defp batch_thumbs_text(n, 0), do: "Thumbs up on #{items_word(n)}."
  defp batch_thumbs_text(n, 1), do: "Thumbs up on #{items_word(n)}. 1 fact confirmed."

  defp batch_thumbs_text(n, confirmed),
    do: "Thumbs up on #{items_word(n)}. #{confirmed} facts confirmed."

  defp batch_ack_text(n), do: "Marked #{items_word(n)} handled."
  defp batch_stale_text(n), do: "Cleared #{stale_items_word(n)}."

  defp items_word(1), do: "1 item"
  defp items_word(n), do: "#{n} items"

  defp stale_items_word(1), do: "1 stale item"
  defp stale_items_word(n), do: "#{n} stale items"

  # A run started by hand tells as a scheduled one does (ontic.command_routines).
  defp started_text(nil), do: "Started. What it has to say waits for you here."
  defp started_text(agent), do: "Started. #{agent} hears the end as at night."

  defp change_text("restore"), do: "Restored."
  defp change_text("confirm"), do: "Confirmed."
  defp change_text("override"), do: "Overridden. Your value is current again."

  @doc "What Approve on a draft did: its card is decided, or mcpd has only just got it."
  @spec approved(:decided | :submitted | Hold.t()) :: String.t()
  def approved(:submitted), do: "mcpd has the draft now. Approve its card here."
  def approved(_decided), do: "Approved."

  @doc """
  What a tap on a draft's Approve says, as `Ontic.Attention.approve_draft/3` takes it: the
  version of the text on their screen, 0 from a page that names none, and their note.
  """
  @spec approval(map()) :: keyword()
  def approval(params) do
    revision =
      case Integer.parse(to_string(params["revision"])) do
        {n, ""} -> n
        _none -> 0
      end

    [
      revision: revision,
      note: Words.clean(params["note"]),
      as_is: params["as_is"] in [true, "true"]
    ]
  end

  @doc "Why a tap on something that waits changed nothing, in words."
  @spec message(term()) :: String.t()
  def message({:refused, text}) when is_binary(text), do: text
  def message({:refused, _code, text}), do: "mcpd refused it: #{text}"
  def message({:failing, text}), do: "mcpd did not answer: #{text}"
  def message(:unavailable), do: "The original delivery server is unavailable."
  def message(:short_name), do: "Type the target's short name first."

  def message(:no_rendering),
    do: "mcpd has not shown this draft yet. Try again in a moment."

  def message(:changed), do: "This changed before your tap. Nothing was sent."

  def message(:words_left),
    do:
      "Your words are not in the draft, so nothing was sent. Edit the text, or send it unchanged and pass them on."

  def message(:card_differs),
    do: "mcpd showed another text than this one, so nothing was sent. Approve again."

  def message(:already_approved), do: "Already approved. Your edit was not saved."
  def message({:blank, _field}), do: "This text can't be empty."
  def message(:no_withdraw), do: "mcpd on this machine can't change a draft yet."
  def message(:in_flight), do: "mcpd still holds this draft. Try again in a moment."
  def message(:not_ready), do: "mcpd is not ready yet. Try again in a moment."
  def message({:decided, status}), do: "Already #{status}. Nothing changed."
  def message(:decided), do: "Already decided elsewhere. Nothing changed."
  def message(:settled), do: "Already settled. Nothing changed."

  def message(:text_changed),
    do: "The instructions changed in the meantime, so nothing was saved or restored."

  def message(:changed_since), do: "It changed after you acted, so Undo did nothing."
  def message(:replaced), do: "It changed since you saw it. Approve the newer list instead."
  def message(:stale_evidence), do: "The source changed or is unavailable. Nothing was added."
  def message(:already_recorded), do: "This note already exists. You can skip this proposal."
  def message(:nothing_to_undo), do: "Nothing to undo."
  def message(:no_pm), do: "There is no PM to ask."
  def message(:asked), do: "You asked for the question already."

  def message({:no_allowed_profile, _domain}),
    do: "No profile on this machine can run this project's manager, so nobody was asked."

  def message(:live), do: "That agent has a live session already. Send it a message instead."
  def message(:not_a_conflict), do: "That item names no conflict. Nothing changed."
  def message(:resolved), do: "That conflict is already resolved. Nothing changed."
  def message(:blank), do: "Write the combined value first, or Cancel."
  def message(:nothing_routine), do: "Those facts were already reviewed. Nothing changed."
  def message(:empty), do: "Nothing left to settle."
  def message(:nothing_to_settle), do: "Already settled. Nothing changed."
  def message(:unsafe_item), do: "That item needs its own decision."

  def message(reason) do
    Logger.warning("home: a tap changed nothing: #{inspect(reason)}")
    "Nothing changed. Open it in its project to see why."
  end

  # The details each object reads, with the Combine editor's text on a
  # conflict whose editor is open.
  defp details(rows, combine) do
    rows
    |> Enum.group_by(& &1.kind)
    |> Enum.reduce(%{}, fn {kind, rows}, details ->
      Map.merge(details, detail_rows(kind, rows))
    end)
    |> Map.new(fn {id, detail} ->
      {id, if(text = combine[id], do: Map.put(detail, :combine, text), else: detail)}
    end)
  end

  defp open_row(socket, row) do
    if open?(row, socket.assigns.home_open), do: socket, else: toggle_detail(socket, row.id)
  end

  # A linked decision's card has an id of its own, so its row stands in.
  defp reveal_row(socket, %Row{id: id}),
    do: push_event(socket, "att_reveal", %{id: "object-" <> id, row: "waiting-row-" <> id})

  defp toggle_detail(socket, id) do
    case Attention.row(socket.assigns.attention, id) do
      %Row{source: :peer} ->
        update(socket, :home_open, &toggle(&1, id))

      %Row{kind: kind} when kind in @handover_link_kinds ->
        update(socket, :home_open, &toggle(&1, id))

      %Row{} = row ->
        open = toggle(socket.assigns.home_open, id)
        socket = assign(socket, home_open: open)

        if open?(row, open) do
          update(
            socket,
            :home_details,
            &Map.merge(&1, details([row], socket.assigns.home_combine))
          )
        else
          update(socket, :home_details, &Map.delete(&1, id))
        end

      nil ->
        socket
    end
  end

  defp put_combine(socket, id, text) do
    socket
    |> update(:home_combine, &if(text, do: Map.put(&1, id, text), else: Map.delete(&1, id)))
    |> update(:home_details, fn details ->
      Map.update(details, id, %{combine: text}, &Map.put(&1, :combine, text))
    end)
  end

  defp toggle(set, id),
    do: if(MapSet.member?(set, id), do: MapSet.delete(set, id), else: MapSet.put(set, id))

  # Objects with a one-tap action on their index row start folded; the
  # rest start open, so their own primary button is one tap away. A note starts
  # open too, since its card is what there is to read.
  defp open?(%Row{} = row, toggled) do
    row.action not in [nil, :got_it] == MapSet.member?(toggled, row.id)
  end

  # An open row draws its object in its own place in the index. A row whose
  # title opens its project's Handover tab never opens here; a peer's
  # handover row has no local path, so it opens in place like the rest.
  defp in_place?(row, toggled, details),
    do: row_path(row, details) == nil and open?(row, toggled)

  ## Render

  @doc "Home's body: the lead line, the index, the objects and Your agents."
  attr :attention, Attention, required: true
  attr :lead, :map, default: nil
  attr :ctx, :map, default: nil
  attr :details, :map, default: %{}
  attr :approving, :list, default: []
  attr :open, :any, required: true
  attr :names, :map, default: %{}
  attr :now, :any, required: true
  attr :sheet, :atom, default: nil, doc: "the failing source whose sheet is open"
  attr :retrying, :any, default: MapSet.new(), doc: "the sources a Retry is reading now"
  attr :retries, :map, required: true
  attr :waiting_limit, :integer, required: true
  attr :agents_limit, :integer, required: true
  attr :waiting_stream, :any, default: nil

  def home(%{lead: nil} = assigns) do
    ~H"""
    <section id="home" class="grid min-w-0 grid-cols-1 gap-4 pb-4"></section>
    """
  end

  def home(assigns) do
    state = assigns.attention
    focus = assigns.lead[:focus]
    rows = state.rows

    group_by = assigns.lead[:group_by] || :action
    row_projects = assigns.lead[:row_projects] || %{}
    batch = batch(state, assigns.now, assigns.lead[:decisions] || %{})

    assigns =
      assign(assigns,
        focus: focus,
        hidden: if(focus, do: MapSet.size(focus.agents), else: 0),
        waits: Enum.count(rows, &Attention.counts?/1),
        agents:
          if(focus,
            do: Enum.reject(state.agents, &MapSet.member?(focus.agents, &1.slug)),
            else: state.agents
          ) ++
            Enum.filter(
              assigns.lead[:remote_agents] || [],
              &Remote.shown?(&1, (focus && focus.focus) || :all)
            ),
        peers_down: assigns.lead[:peers_down] || [],
        silent_there: assigns.lead[:silent_there] || [],
        restarted: assigns.lead[:restarted],
        broken_boards: assigns.lead[:broken_boards] || [],
        peer_sheet: assigns.lead[:peer_sheet],
        rows: rows,
        group_by: group_by,
        row_projects: row_projects,
        batch_thumbs_count: batch_count(batch.thumbs_up),
        batch_ack_count: batch_count(batch.ack),
        batch_notes_count: batch_count(batch.notes),
        batch_stale_count: batch_count(batch.stale),
        batch_older: batch.older,
        check_labels:
          Map.new(state.sources, fn {source, check} ->
            label = Attention.checked_ago(check.checked_at, assigns.now)
            {source, label && String.capitalize(label)}
          end),
        groups:
          rows
          |> visible_rows(assigns.waiting_limit, group_by, row_projects)
          |> grouped_rows(group_by, row_projects),
        failing: Attention.failing(state),
        clear: clear(state, assigns.lead),
        host_problem: Ontic.Compat.HostFile.problem()
      )

    ~H"""
    <section id="home" class="grid min-w-0 grid-cols-1 gap-4 pb-4">
      <ThreadComponents.clock
        id="home-check-clocks"
        targets={check_clocks(@attention, @sheet)}
        clock_event="home_checked"
      />
      <%!-- An index row's tap opens its object on the server, whose patch
           carries att_reveal, so the object is measured open and lands in
           the band between the header and the composer. --%>
      <.reveal id="home-reveal" on="att_reveal" />
      <span id="home-linked" phx-hook=".LinkedRow" hidden></span>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".LinkedRow">
        // /#object-<row> comes from search and from an alert. It opens that row as
        // a tap does, since the browser's own jump runs before Home has its height.
        export default {
          mounted() {
            // No field stands here, so no words typed elsewhere follow them on to New.
            sessionStorage.removeItem("ontic:last-composer")
            this.open = () => {
              const [, row] = location.hash.match(/^#object-(.+)$/) || []
              if (row) this.pushEvent("att_open", {row: decodeURIComponent(row)})
            }
            window.addEventListener("phx:navigate", this.open)
            this.open()
          },
          destroyed() { window.removeEventListener("phx:navigate", this.open) }
        }
      </script>
      <div :if={@focus} class="flex min-w-0 items-start gap-3">
        <.focus_note
          id="home-focus"
          focus={@focus.focus}
          hidden={@hidden}
          noun="agent"
          class="min-w-0 flex-1"
        />
      </div>
      <%!-- Live Operations Strip sits above #home-lead so #home-lead + #waiting-on-you
           keeps its adjacent hero-over-index geometry and shares the lane's left text edge. --%>
      <div :if={@lead && @lead[:live_ops]} class="flex min-w-0 items-start gap-3">
        <HomeOpsComponents.live_ops_strip
          ops={@lead.live_ops}
          working={Enum.count(@agents, &(&1.presence == :working))}
          now={@now}
          class="min-w-0 flex-1"
        />
      </div>
      <div :if={@host_problem} class="flex min-w-0 items-start gap-3">
        <.failure
          id="home-host-file"
          class="min-w-0 flex-1"
          failure={
            %{
              what: "Reading this machine's own settings",
              error: @host_problem,
              modules: ["Ontic.Compat.HostFile"]
            }
          }
        >
          {@host_problem} Fix the file, then restart Ontic.
        </.failure>
      </div>
      <p
        :if={@restarted && !(@clear[:restarted] && @rows == [] && !@lead[:kept?])}
        id="home-restarted"
        class="max-w-(--o-layout-object) text-body-sm text-ink-2"
      >
        {restarted(@restarted)}
      </p>
      <section
        :if={@lead && @rows == [] && !@lead[:kept?]}
        id="home-empty"
        class="flex flex-col items-center gap-3 px-6 pt-10 pb-4 text-center"
      >
        <.lamp kind={@clear.kind} id="home-lamp">{@clear.lamp}</.lamp>
        <p id="home-line" class="text-lead font-medium text-ink-2">{@clear.line}</p>
        <.button
          :if={@clear[:check]}
          id="home-check-agents"
          type="button"
          size="sm"
          intent={:secondary}
          phx-click="home_check_agents"
          disabled={@lead.host.scanning?}
        >
          <.icon name="hero-arrow-path-mini" class="size-4" />
          {if(@lead.host.scanning?, do: "Checking", else: "Check again")}
        </.button>
        <.home_guard_line :if={@lead[:guard] && @lead.guard.total > 0} guard={@lead.guard} now={@now} />
      </section>

      <div
        :if={
          @lead &&
            (@rows != [] or @lead[:kept?] or @failing != [] or @peers_down != [] or
               @silent_there != [] or @broken_boards != [] or is_map(@lead.backlog) or
               @attention.flagged != [] or @attention.notes != [] or @attention.elsewhere != [])
        }
        class="relative flex min-w-0 items-start gap-3"
      >
        <div class="grid min-w-0 flex-1 grid-cols-1 gap-3">
          <%!-- The one bold line in Ontic: the greeting and what waits on
               them, the count in turn ink, right above the one box. The space
               before the words stands in their span, since LiveViewTest's
               render/1 leaves out a space that stands alone between tags. The line
               stays while an answered card does, so nothing under it moves. --%>
          <p
            :if={@waits > 0 or @lead[:kept?]}
            id="home-lead"
            class="text-large font-bold tracking-tight text-ink"
          >
            {if @lead.greeting, do: @lead.greeting <> "."}
            <span id="home-count" class="text-turn-ink">{@waits}</span>
            <span class="text-ink-2">{" " <> things(@waits)}.</span>
          </p>
          <.index
            :if={@rows != [] or @lead[:kept?]}
            decisions={@lead[:decisions] || %{}}
            approving={@approving}
            groups={@groups}
            waiting_stream={@waiting_stream}
            group_by={@group_by}
            row_projects={@row_projects}
            batch_thumbs_count={@batch_thumbs_count}
            batch_ack_count={@batch_ack_count}
            batch_stale_count={@batch_stale_count}
            batch_older={@batch_older}
            batch_kept={if @lead[:kept?], do: @lead[:batch]}
            show_stale_in_index?={is_nil(@lead.backlog)}
            attention={@attention}
            details={@details}
            retries={@retries}
            open={@open}
            names={@names}
            check_labels={@check_labels}
            remaining={length(@rows) + (@lead[:kept_rows] || 0) - @waiting_limit}
          />
          <.elsewhere
            :for={{instance, rows} <- by_instance(@attention.elsewhere)}
            instance={instance}
            rows={rows}
          />
          <.notes
            :if={@attention.notes != []}
            attention={@attention}
            read={@batch_notes_count}
            decisions={@lead[:decisions] || %{}}
            busy={@approving}
          />
          <.flagged
            :if={@attention.flagged != []}
            attention={@attention}
            decisions={@lead[:decisions] || %{}}
            busy={@approving}
          />
          <.snoozed :if={@attention.snoozed != []} rows={@attention.snoozed} />
          <.row_context id="waiting-ctx" ctx={@ctx} close="home_ctx_close" />
          <div :if={@lead.backlog} id="home-backlog-row" class="flex flex-wrap items-center gap-3">
            <p id="home-backlog" class="text-body text-ink">
              {@lead.backlog.n} items{HomeOpsComponents.here(linked_rows?(@attention))} have waited more than 3 days: {ThreadComponents.kinds_line(
                @lead.backlog.by_kind
              )}.
            </p>
            <.button
              :if={@batch_stale_count > 1}
              id="att-batch-stale"
              type="button"
              size="sm"
              intent={:secondary}
              phx-click="att_batch_stale"
            >
              Clear {@batch_stale_count} stale
            </.button>
            <HomeOpsComponents.clears_older machines={@batch_older} />
          </div>
          <%!-- A lamp opens its source's sheet: a popover under the lamp on the
               desk, a bottom sheet on the phone, over the page and never in
               its flow (Surfaces.sheet/1). --%>
          <.broken_board
            :for={board <- @broken_boards}
            board={board}
            move={
              if match?(%{path: path} when path == board.path, @lead[:board_move]),
                do: @lead.board_move
            }
          />
          <p
            :for={{source, words} <- silent_there(@silent_there)}
            id={"home-silent-#{source}"}
            class="max-w-(--o-layout-object) text-body-sm text-ink"
          >
            {words}
            <.link id={"home-silent-#{source}-open"} navigate={~p"/instances"} class="underline">
              Open Instances
            </.link>
          </p>
          <div :if={@failing != [] or @peers_down != []} class="relative grid gap-2">
            <p
              :if={Keyword.has_key?(@failing, :bw)}
              id="home-bw-missing"
              class="max-w-(--o-layout-object) text-body-sm text-ink"
            >
              {bw_missing(@attention, @now)}
            </p>
            <div id="source-lamps" class="flex flex-wrap items-center gap-2">
              <.peer_lamp :for={peer <- @peers_down} peer={peer} open={@peer_sheet == peer.name} />
              <button
                :for={{source, _message} <- @failing}
                id={"lamp-#{source}"}
                type="button"
                phx-click="att_source"
                phx-value-source={source}
                aria-haspopup="dialog"
                aria-expanded={to_string(@sheet == source)}
                aria-controls="source-sheet"
                class={[
                  "group inline-flex h-7 shrink-0 cursor-pointer items-center gap-1.5 rounded-sm pr-2 pl-2.5 text-caption font-semibold whitespace-nowrap text-ink-2 ring-1 ring-line-strong ring-inset",
                  "transition-colors duration-(--o-dur-fast) not-aria-expanded:hover:bg-hover max-desk:h-(--o-hit) max-desk:px-3",
                  "aria-expanded:bg-ink aria-expanded:text-canvas aria-expanded:ring-ink"
                ]}
              >
                <%!-- Open, the dot goes canvas with the text: stuck on ink is under 3:1 at night. --%>
                <i
                  aria-hidden="true"
                  class="size-1.75 shrink-0 rounded-round bg-stuck group-aria-expanded:bg-canvas"
                >
                </i>
                {not_answering(source, Attention.partial?(@attention, source))}
                <.icon
                  name="hero-chevron-down-micro"
                  class={[
                    "size-3.5 transition-transform duration-(--o-dur-fast)",
                    if(@sheet == source, do: "rotate-180", else: "text-icon")
                  ]}
                />
              </button>
              <.button
                :if={Keyword.has_key?(@failing, :bw)}
                id="home-bw-retry"
                type="button"
                size="sm"
                phx-click="att_source_retry"
                phx-value-source="bw"
                disabled={MapSet.member?(@retrying, :bw)}
              >
                <.retry_words name="bw" retrying={MapSet.member?(@retrying, :bw)} />
              </.button>
              <.diagnose
                :if={Keyword.has_key?(@failing, :bw)}
                id="home-bw-operator"
                failure={
                  source_failure(%{
                    source: :bw,
                    message: @failing[:bw],
                    partial: Attention.partial?(@attention, :bw),
                    now: @now
                  })
                }
              />
            </div>

            <.source_sheet
              :if={@sheet && Keyword.has_key?(@failing, @sheet)}
              source={@sheet}
              message={Keyword.fetch!(@failing, @sheet)}
              answered={@attention.sources[@sheet][:checked_at]}
              partial={Attention.partial?(@attention, @sheet)}
              now={@now}
              retrying={MapSet.member?(@retrying, @sheet)}
            />
            <.peer_sheet
              :if={peer = @peer_sheet && Enum.find(@peers_down, &(&1.name == @peer_sheet))}
              peer={peer}
              now={@now}
            />
          </div>
        </div>
      </div>

      <div :if={@agents != []} class="flex min-w-0 items-start gap-3">
        <div class="grid min-w-0 flex-1 grid-cols-1 gap-2">
          <.your_agents agents={@agents} limit={@agents_limit} />
          <.home_guard_line
            :if={(@rows != [] or @lead[:kept?]) && @lead[:guard] && @lead.guard.total > 0}
            guard={@lead.guard}
            now={@now}
          />
        </div>
      </div>
    </section>
    """
  end

  # The backlog counts this machine's rows alone.
  defp linked_rows?(attention), do: Enum.any?(attention.rows, &(&1.source == :peer))

  attr :groups, :list, required: true
  attr :waiting_stream, :any, default: nil
  attr :group_by, :atom, default: :action
  attr :row_projects, :map, default: %{}
  attr :batch_thumbs_count, :integer, default: 0
  attr :batch_ack_count, :integer, default: 0
  attr :batch_stale_count, :integer, default: 0
  attr :batch_older, :list, default: []
  attr :batch_kept, :list, default: nil
  attr :show_stale_in_index?, :boolean, default: false
  attr :attention, Attention, required: true
  attr :details, :map, required: true
  attr :retries, :map, required: true
  attr :approving, :list, default: []
  attr :open, :any, required: true
  attr :names, :map, required: true
  attr :check_labels, :map, required: true
  attr :remaining, :integer, required: true
  attr :decisions, :map, required: true

  # Each row lines up in columns: the verb (or project), the mark and title,
  # the machine's tag, then one end slot for the row's action or its chevron.
  # While any row has an action, every end slot is as wide as one, so the
  # tags stay in one column beside a Thumbs up. An open row draws its
  # object in its place, after the verb, and the object's title folds it
  # back: each item shows once on Home.
  defp index(assigns) do
    assigns =
      assign(
        assigns,
        :wide_end,
        Enum.any?(assigns.groups, fn {_key, _label, rows} -> Enum.any?(rows, & &1.action) end)
      )

    ~H"""
    <section
      id="waiting-on-you"
      data-group-by={@group_by}
      class="mt-1 max-w-(--o-layout-object) overflow-hidden rounded-obj border border-line-strong bg-raised shadow-raise max-desk:overflow-visible max-desk:rounded-none max-desk:border-0 max-desk:bg-transparent max-desk:shadow-none"
    >
      <%!-- On the phone the index sits on the canvas, so an open object is
           the only card (docs/design/STYLE.md, Phone rows). --%>
      <header class="flex flex-wrap items-center gap-2 border-b border-line bg-tray px-4 py-2.5 max-desk:bg-transparent max-desk:px-0">
        <.icon name="hero-queue-list-micro" class="size-4 text-icon" />
        <b class="flex-1 text-meta font-semibold">Waiting on you</b>
        <.segmented
          id="waiting-group-by"
          size="sm"
          label="Group waiting items"
          value={@group_by}
          name="by"
          on_pick="att_group_by"
          options={[
            %{value: :action, label: "By action"},
            %{value: :project, label: "By project"}
          ]}
        />
      </header>
      <HomeOpsComponents.batch_triage_controls
        thumbs_up_count={@batch_thumbs_count}
        ack_count={@batch_ack_count}
        stale_count={@batch_stale_count}
        show_stale?={@show_stale_in_index?}
        kept={@batch_kept}
        older={@batch_older}
      />
      <.row_menus id="waiting-menus" rows="#waiting-index > [id^=waiting-row-]">
        <script :type={Phoenix.LiveView.ColocatedHook} name=".RemoteDecision">
          export default {
            // The cards move up as answered ones leave. A tap already on its
            // way was meant for what stood there before, so it does nothing.
            updated() {
              const was = this.kept || 0
              this.kept = this.el.querySelectorAll("[data-answered]").length
              if (this.kept >= was) return
              clearTimeout(this.still)
              this.js().setAttribute(this.el, "inert", "")
              this.still = setTimeout(() => this.js().removeAttribute(this.el, "inert"), 400)
            },
            mounted() {
              this.el.addEventListener("phx:push", ({target, detail}) => {
                if (!["att_remote", "att_approve", "att_deny", "att_thumbs"].includes(detail.event)) return
                const row = target.closest("[data-peer-row]")
                if (!row) return
                // Cover the round trip until Home renders the pending state.
                row.querySelectorAll("button[phx-value-row]:enabled").forEach(button => {
                  if (button.matches('[phx-click="att_toggle"], [phx-click="att_open"]')) return
                  button.disabled = true
                })
              })
            }
          }
        </script>
        <HoldStill.watch id="waiting-hold" list="waiting-index" />
        <%!-- Waiting rows open their object cards in place; they carry no row context menu. --%>
        <ul
          :if={@waiting_stream}
          id="waiting-index"
          phx-update="stream"
          data-no-menu
          phx-hook=".RemoteDecision"
          class="grid grid-cols-1 px-2 py-1.5 max-desk:px-0 desk:px-3"
        >
          <li
            :for={{dom_id, item} <- @waiting_stream}
            id={dom_id}
            data-peer-row={item.row.source == :peer}
            data-group={item.group_key}
            data-kind={item.row.kind}
            data-answered={item.answered != nil}
            data-open={to_string(in_place?(item.row, @open, details_of(item, @details)))}
            class={[
              "relative flex min-w-0 scroll-mt-24 flex-col rounded-md px-2 max-desk:px-0",
              item.group_index > 0 && item.row_index == 0 && "mt-1 border-t border-line pt-2"
            ]}
          >
            <span
              :if={item.row_index == 0}
              class="pb-1 text-caption font-semibold tracking-snug wrap-anywhere text-graphite desk:hidden"
            >
              {item.group_label}
            </span>
            <div
              inert={
                item.answered != nil and not in_place?(item.row, @open, details_of(item, @details))
              }
              class={[
                "relative flex min-w-0 gap-2.5",
                item.answered && not in_place?(item.row, @open, details_of(item, @details)) &&
                  "[&_[data-intent]]:invisible [&_[data-lamp]]:invisible",
                if(in_place?(item.row, @open, details_of(item, @details)),
                  do: "items-start py-1.5",
                  else: ["min-h-(--o-row) items-center py-1", action_below(item.row)]
                )
              ]}
            >
              <.group_label
                label={item.group_label}
                group_by={@group_by}
                first={item.row_index == 0}
                open={in_place?(item.row, @open, details_of(item, @details))}
              />
              <%= if in_place?(item.row, @open, details_of(item, @details)) do %>
                <%!-- Only what became of it takes a tap in an answered card. --%>
                <div class="relative min-w-0 flex-1">
                  <div
                    inert={item.answered != nil}
                    class={
                      item.answered &&
                        [
                          "[&_[data-answer-kept]]:invisible [&_[data-intent]]:invisible",
                          # One that waits for its machine says so in its lamp.
                          item.answered[:waits?] != true && "[&_[data-lamp]]:invisible",
                          # What Ontic does on the answer can take long, so its card holds no room for a note.
                          if(item.answered[:acts?],
                            do: "[&_.o-card-chat]:hidden [&_.o-own-words]:hidden",
                            else: "[&_.o-own-words]:invisible"
                          )
                        ]
                    }
                  >
                    <.home_object
                      row={item.row}
                      chat={CardChat.for_row(item.row)}
                      decision={
                        if is_reference(@decisions[item.row.id]),
                          do: :sending,
                          else: @decisions[item.row.id]
                      }
                      detail={row_detail(item.row, details_of(item, @details), @retries)}
                      project={
                        if(@group_by == :action, do: row_project_name(@row_projects, item.row.id))
                      }
                      fold
                      name={@names[item.row.id]}
                      down={Attention.down?(@attention, item.row) or item.row.id in @approving}
                      checked={@check_labels[item.row.source]}
                      now={nil}
                    />
                  </div>
                  <.answered
                    :if={item.answered}
                    id={dom_id <> "-answered"}
                    answered={item.answered}
                    card?
                  />
                </div>
              <% else %>
                <.row_who who={item.row.who} />
                <.row_open
                  row={item.row}
                  path={row_path(item.row, details_of(item, @details))}
                  wide_end={@wide_end}
                />
                <.row_action
                  :if={item.row.action}
                  row={item.row}
                  down={Attention.down?(@attention, item.row) or locked?(@decisions[item.row.id])}
                  detail={row_detail(item.row, details_of(item, @details), @retries)}
                  class={@wide_end && "min-w-11 sm:min-w-32"}
                />
              <% end %>
              <.row_menu_button
                :if={item.answered == nil}
                id={"waiting-more-" <> item.row.id}
                class={more_class(in_place?(item.row, @open, details_of(item, @details)))}
              />
            </div>
            <.answered
              :if={item.answered && not in_place?(item.row, @open, details_of(item, @details))}
              id={dom_id <> "-answered"}
              answered={item.answered}
              card?={false}
            />
          </li>
        </ul>
        <ul
          :if={!@waiting_stream}
          id="waiting-index"
          phx-hook=".RemoteDecision"
          class="grid grid-cols-1 px-2 py-1.5 max-desk:px-0 desk:px-3"
        >
          <%= for {{group_key, group_label, rows}, g} <- Enum.with_index(@groups) do %>
            <li
              :if={g > 0}
              role="presentation"
              aria-hidden="true"
              class="mx-2 my-1 border-t border-line"
            >
            </li>
            <li
              role="presentation"
              class="px-2 pt-1 text-caption font-semibold tracking-snug wrap-anywhere text-graphite desk:hidden"
            >
              {group_label}
            </li>
            <li
              :for={{row, i} <- Enum.with_index(rows)}
              id={"waiting-row-" <> row.id}
              data-peer-row={row.source == :peer}
              data-group={group_key}
              data-kind={row.kind}
              data-open={to_string(in_place?(row, @open, @details))}
              class={[
                "relative flex min-w-0 scroll-mt-24 gap-2.5 rounded-md px-2 max-desk:px-0",
                if(in_place?(row, @open, @details),
                  do: "items-start py-1.5",
                  else: ["min-h-(--o-row) items-center py-1", action_below(row)]
                )
              ]}
            >
              <.group_label
                label={group_label}
                group_by={@group_by}
                first={i == 0}
                open={in_place?(row, @open, @details)}
              />
              <%= if in_place?(row, @open, @details) do %>
                <div class="min-w-0 flex-1">
                  <.home_object
                    row={row}
                    chat={CardChat.for_row(row)}
                    decision={
                      if is_reference(@decisions[row.id]), do: :sending, else: @decisions[row.id]
                    }
                    detail={row_detail(row, @details, @retries)}
                    project={if(@group_by == :action, do: row_project_name(@row_projects, row.id))}
                    fold
                    name={@names[row.id]}
                    down={Attention.down?(@attention, row) or row.id in @approving}
                    checked={@check_labels[row.source]}
                    now={nil}
                  />
                </div>
              <% else %>
                <.row_who who={row.who} />
                <.row_open row={row} path={row_path(row, @details)} wide_end={@wide_end} />
                <.row_action
                  :if={row.action}
                  row={row}
                  down={Attention.down?(@attention, row) or locked?(@decisions[row.id])}
                  detail={row_detail(row, @details, @retries)}
                  class={@wide_end && "min-w-11 sm:min-w-32"}
                />
              <% end %>
              <.row_menu_button
                id={"waiting-more-" <> row.id}
                class={more_class(in_place?(row, @open, @details))}
              />
            </li>
          <% end %>
        </ul>
      </.row_menus>
      <.page_more list="waiting" noun="item" remaining={@remaining} />
    </section>
    """
  end

  attr :label, :string, required: true
  attr :group_by, :atom, required: true
  attr :first, :boolean, required: true
  attr :open, :boolean, required: true

  defp group_label(assigns) do
    ~H"""
    <span
      title={@first && @label}
      class={[
        "shrink-0 text-meta font-semibold text-graphite max-desk:hidden",
        if(@group_by == :project, do: "w-28 wrap-anywhere panel:w-44", else: "w-24 truncate"),
        @open && "pt-3"
      ]}
    >
      <%= if @first do %>
        <%= for part <- String.split(@label, ~r{(?<=/)}) do %>
          {part}<wbr />
        <% end %>
      <% end %>
    </span>
    """
  end

  # The line of a quiet list under the index, which opens it.
  attr :id, :string, required: true
  attr :icon, :string, required: true
  slot :inner_block, required: true

  defp quiet_line(assigns) do
    ~H"""
    <summary
      id={@id}
      class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-1.5 px-4 font-semibold text-graphite hover:text-ink max-desk:px-0 desk:min-h-(--o-control-sm)"
    >
      <.icon name={@icon} class="size-4 shrink-0 text-icon" />
      <span>{render_slot(@inner_block)}</span>
      <.icon
        name="hero-chevron-right-micro"
        class="size-3.5 transition-transform group-open/quiet:rotate-90"
      />
    </summary>
    """
  end

  defp by_instance(rows),
    do: rows |> Enum.group_by(& &1.data.instance) |> Enum.sort_by(&elem(&1, 0))

  # Questions of a linked machine that takes no answer from here (ontic.attention.notes_line).
  # That machine counts them and alerts, so this one does neither.
  attr :instance, :string, required: true
  attr :rows, :list, required: true

  defp elsewhere(assigns) do
    ~H"""
    <details
      id={"waiting-there-" <> Row.dom_id([@instance])}
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group/quiet max-w-(--o-layout-object) text-meta"
    >
      <.quiet_line
        id={"waiting-there-" <> Row.dom_id([@instance]) <> "-line"}
        icon="hero-computer-desktop-micro"
      >
        {length(@rows)} to answer on {@instance}
      </.quiet_line>
      <div class="grid grid-cols-1 gap-3 px-4 py-2 max-desk:px-0">
        <.home_object
          :for={row <- @rows}
          :key={:erlang.phash2(row)}
          row={row}
          now={nil}
          down={row.data.down}
        />
        <.button
          id={"waiting-there-" <> Row.dom_id([@instance]) <> "-open"}
          size="sm"
          navigate={Remote.thread_path(@instance)}
          class="justify-self-start"
        >
          Open {@instance}
        </.button>
      </div>
    </details>
    """
  end

  # What only tells something, on one quiet line (ontic.attention.notes_line).
  attr :attention, Attention, required: true
  attr :read, :integer, required: true, doc: "how many of them one button reads"
  attr :decisions, :map, required: true
  attr :busy, :list, required: true, doc: "the rows whose tap still runs"

  defp notes(assigns) do
    assigns = assign(assigns, count: length(assigns.attention.notes))

    ~H"""
    <details
      id="waiting-notes"
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group/quiet max-w-(--o-layout-object) text-meta"
    >
      <.quiet_line id="waiting-notes-line" icon="hero-information-circle-micro">
        {@count} {if(@count == 1, do: "note", else: "notes")}
      </.quiet_line>
      <div class="grid grid-cols-1 gap-3 px-4 py-2 max-desk:px-0">
        <%!-- Keyed by what it says, so a card that changed is drawn whole, its buttons' words too. --%>
        <.home_object
          :for={row <- @attention.notes}
          :key={:erlang.phash2(row)}
          row={row}
          decision={@decisions[row.id]}
          down={Attention.down?(@attention, row) or row.id in @busy or locked?(@decisions[row.id])}
          now={nil}
        />
      </div>
      <div :if={@read > 1} class="px-2 py-2 max-desk:px-0">
        <.button
          id="att-batch-notes"
          type="button"
          size="sm"
          intent={:tertiary}
          phx-click="att_batch_notes"
        >
          <.icon name="hero-check-mini" class="size-4" /> Got it, all {@read}
        </.button>
      </div>
    </details>
    """
  end

  # Labeled tickets with nothing to answer in place, on one quiet line that opens them
  # (ontic.attention.flagged_list). They wait on nobody's answer, so they count nowhere.
  attr :attention, Attention, required: true
  attr :decisions, :map, required: true
  attr :busy, :list, required: true, doc: "the rows whose tap still runs"

  defp flagged(assigns) do
    assigns = assign(assigns, count: length(assigns.attention.flagged))

    ~H"""
    <details
      id="waiting-flagged"
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group/flagged max-w-(--o-layout-object) text-meta"
    >
      <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-1.5 px-4 font-semibold text-graphite hover:text-ink max-desk:px-0 desk:min-h-(--o-control-sm)">
        <.icon name="hero-flag-micro" class="size-4 shrink-0 text-icon" />
        <span>
          <span id="waiting-flagged-count">{@count}</span>
          {if(@count == 1, do: "ticket", else: "tickets")} {flagged_words(@attention.flagged)}
        </span>
        <.icon
          name="hero-chevron-right-micro"
          class="size-3.5 transition-transform group-open/flagged:rotate-90"
        />
      </summary>
      <ul class="grid grid-cols-1 px-2 max-desk:px-0">
        <.flagged_row
          :for={row <- @attention.flagged}
          row={row}
          decision={@decisions[row.id]}
          down={Attention.down?(@attention, row) or row.id in @busy or locked?(@decisions[row.id])}
        />
      </ul>
    </details>
    """
  end

  # What the tickets of the line have. An older release there does not say whether one holds a
  # question, so of that the line claims nothing.
  defp flagged_words(rows) do
    questions = Enum.map(rows, &question/1)
    asking = Enum.count(questions, &(&1 not in [nil, ""]))
    have = if length(rows) == 1, do: "has", else: "have"

    cond do
      asking == length(rows) -> "#{have} a question for you"
      asking > 0 -> "have your label, #{asking} with a question"
      nil in questions -> "#{have} your label"
      true -> "#{have} your label but no question"
    end
  end

  defp question(%Row{source: :peer, data: %{meta: meta}}), do: meta[:question]
  defp question(%Row{data: %{ticket: ticket}}), do: ticket.question || ""

  attr :row, Row, required: true
  attr :decision, :any, required: true, doc: "what became of a tap for a linked machine"
  attr :down, :boolean, required: true

  defp flagged_row(assigns) do
    assigns = assign(assigns, flag_of(assigns.row))

    ~H"""
    <li
      id={"flagged-" <> @row.id}
      class="flex min-h-(--o-row) min-w-0 items-start gap-2.5 border-t border-line px-2 py-2 first:border-t-0 max-desk:px-0 desk:items-center"
    >
      <.row_who who={@row.who} />
      <div class="flex min-w-0 flex-1 flex-col gap-2 desk:flex-row desk:items-center">
        <div class="grid min-w-0 flex-1 gap-0.5">
          <p class="wrap-anywhere text-body-sm text-ink">
            {index_title(@row)} <.ref_after :if={@ref} ref={@ref} />
          </p>
          <p :if={@asked not in [nil, ""]} class="wrap-anywhere text-meta text-ink-2">{@asked}</p>
          <p :if={@asked_at} id={"flagged-" <> @row.id <> "-asked"} class="text-graphite">
            You asked its agent {Stamp.at(@asked_at)}.
          </p>
          <p :if={is_binary(@decision)} class="text-meta text-ink">{@decision}</p>
          <.instance_tag
            :if={@row.source == :peer}
            name={@row.data.instance}
            class="justify-self-start"
          />
        </div>
        <div class="flex shrink-0 flex-wrap items-center gap-x-0.5 gap-y-2 desk:gap-2">
          <.button
            :if={@open}
            id={"flagged-" <> @row.id <> "-open"}
            size="sm"
            class="max-desk:px-2"
            {@open}
          >
            Open ticket
          </.button>
          <.button
            :for={{what, label} <- @acts}
            id={"flagged-" <> @row.id <> "-" <> what}
            type="button"
            size="sm"
            class="max-desk:px-2"
            intent={:tertiary}
            phx-click={if(@row.source == :peer, do: "att_remote", else: "att_flag")}
            phx-value-row={@row.id}
            phx-value-decision={what}
            disabled={@down}
          >
            {label}
          </.button>
        </div>
      </div>
    </li>
    """
  end

  @flag_acts [
    {"ask_question", "Ask its agent what it needs"},
    {"remove_flag", "Take my label off"}
  ]

  # What a flagged ticket's row reads and offers, for one of this machine and for a linked one.
  defp flag_of(%Row{source: :peer, data: %{meta: meta}} = row) do
    offered = Remote.offered(row)

    %{
      ref: meta[:ref],
      asked: question(row),
      asked_at: meta[:asked_at],
      open: if(meta[:link], do: %{href: meta.link, target: "_blank", rel: "noopener noreferrer"}),
      acts: Enum.filter(@flag_acts, fn {what, _label} -> what in offered end)
    }
  end

  defp flag_of(%Row{data: %{ticket: ticket} = data} = row) do
    board = Ontic.Bw.Store.board(ticket.board)
    ask? = data.ask? and data.asked_at == nil

    %{
      ref: ticket.id,
      asked: question(row),
      asked_at: data.asked_at,
      open: if(board, do: %{navigate: ~p"/tickets/#{board.slug}/#{ticket.id}"}),
      acts:
        for(
          {what, _} = act <- @flag_acts,
          what == "remove_flag" or (what == "ask_question" and ask?),
          do: act
        )
    }
  end

  # What the owner put away, on one quiet line that opens it.
  attr :rows, :list, required: true

  defp snoozed(assigns) do
    ~H"""
    <details
      id="waiting-snoozed"
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group/snoozed max-w-(--o-layout-object) text-meta"
    >
      <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-1.5 px-4 font-semibold text-graphite hover:text-ink max-desk:px-0 desk:min-h-(--o-control-sm)">
        <.icon name={Ontic.Icons.of(:snooze)} class="size-4 shrink-0 text-icon" />
        {length(@rows)} snoozed
        <.icon
          name="hero-chevron-right-micro"
          class="size-3.5 transition-transform group-open/snoozed:rotate-90"
        />
      </summary>
      <ul class="grid grid-cols-1 px-2 max-desk:px-0">
        <li
          :for={row <- @rows}
          id={"snoozed-" <> row.id}
          class="flex min-h-(--o-row) min-w-0 items-center gap-2.5 px-2 py-1 max-desk:px-0"
        >
          <.row_who who={row.who} />
          <span class="flex min-w-0 flex-1 flex-col desk:flex-row desk:items-center desk:gap-2">
            <button
              id={"snoozed-" <> row.id <> "-open"}
              type="button"
              aria-haspopup="dialog"
              phx-click={QuickAct.open_snoozed(row.id, "snoozed-" <> row.id <> "-open")}
              class="max-w-full min-w-0 cursor-pointer truncate text-left text-body-sm text-ink hover:underline max-desk:min-h-(--o-hit)"
            >
              {index_title(row)}
            </button>
            <span class="shrink-0 text-caption text-graphite">
              until {Stamp.stamp(SnoozeMenu.until(row), DateTime.utc_now())}
            </span>
          </span>
          <.instance_tag :if={row.source == :peer} name={row.data.instance} class="shrink-0" />
          <SnoozeMenu.bring_back
            :if={named = SnoozeMenu.token(row)}
            id={"snoozed-" <> row.id <> "-back"}
            names={named}
            name={index_title(row)}
          />
        </li>
      </ul>
    </details>
    """
  end

  defp details_of(%{answered: %{details: details}}, _details), do: details
  defp details_of(_item, details), do: details

  # On the phone the "…" of an open card sits in its head, which keeps the room for it.
  defp more_class(true), do: "absolute top-1.5 right-1 desk:hidden"
  defp more_class(false), do: "desk:hidden"

  # What became of an answered card, in the place of its buttons. Undo shows
  # only for what the server can reverse.
  attr :id, :string, required: true
  attr :answered, :map, required: true
  attr :card?, :boolean, required: true, doc: "whether the row shows its whole card"

  defp answered(assigns) do
    ~H"""
    <div
      id={@id}
      class={[
        "absolute flex flex-wrap items-center gap-2 bg-raised text-body text-ink",
        if(@card?,
          do: "right-4 bottom-3 left-4 pt-2",
          else: "inset-y-0 right-0 pl-2 max-desk:bg-canvas desk:right-2"
        )
      ]}
    >
      <div
        :if={@card? and @answered[:words] != nil and @answered.undo != nil}
        class="w-full"
      >
        <.own_words
          id={@id}
          hold={@answered.words.hold}
          remote={@answered.undo[:row]}
          thread={@answered.words.row.data[:thread]}
          after?
        />
      </div>
      <.spinner :if={@answered[:acts?]} size="lg" />
      <.icon
        :if={!@answered[:acts?]}
        name={
          if @answered[:waits?],
            do: Ontic.Icons.of(:queued, :mini),
            else: "hero-check-circle-mini"
        }
        class="size-4.5 shrink-0 text-icon"
      />
      <span class="min-w-0 flex-1 font-semibold wrap-anywhere">{@answered.text}</span>
      <.button
        :if={@answered.undo}
        id={@id <> "-undo"}
        type="button"
        intent={:recovery}
        phx-click="shell_undo_decision"
        phx-value-id={@answered.undo[:id]}
        phx-value-row={@answered.undo[:row]}
      >
        {@answered[:undo_word] || "Undo"}
      </.button>
      <.button
        :if={@answered.change_id}
        id={@id <> "-undo"}
        type="button"
        intent={:recovery}
        phx-click="att_undo"
        phx-value-change={@answered.change_id}
      >
        Undo
      </.button>
    </div>
    """
  end

  defp row_detail(%Row{kind: :quota} = row, _details, retries),
    do: %{retry: retries[turn_id(row)]}

  defp row_detail(row, details, _retries), do: Map.get(details, row.id, %{})

  # A turn that ended early is named by its thread. On the phone its action stands
  # under that name, which would keep two short words beside "Retry on Antigravity".
  defp action_below(%Row{kind: kind}) when kind in [:quota, :stuck_session],
    do: "max-desk:flex-wrap max-desk:*:data-intent:order-last max-desk:*:data-intent:basis-full"

  defp action_below(_row), do: nil

  # A row's title. A handover step or grade run opens its project's
  # Handover tab at the item, but one that proposes sources opens here, where
  # they are approved; every other row opens its object here, scrolled
  # into view with a brief highlight. A folded row with an action shows a
  # down chevron after its title, the one its open object turns up.
  attr :row, Row, required: true
  attr :path, :string, default: nil
  attr :wide_end, :boolean, default: false

  defp row_open(%{path: path} = assigns) when is_binary(path) do
    ~H"""
    <.link
      id={"waiting-row-" <> @row.id <> "-open"}
      navigate={@path}
      class={row_open_class()}
    >
      <span class={title_class(@row)}>
        {index_title(@row)} <.ref_after :if={ref = row_ref(@row)} ref={ref} />
      </span>
      <.icon name="hero-chevron-right-mini" class={chevron_class(@wide_end)} />
    </.link>
    """
  end

  defp row_open(assigns) do
    ~H"""
    <button
      id={"waiting-row-" <> @row.id <> "-open"}
      type="button"
      phx-click="att_open"
      phx-value-row={@row.id}
      class={row_open_class()}
    >
      <%!-- On the phone the machine stands under the title, as in Threads, so
           the title keeps the width. --%>
      <span class="flex min-w-0 flex-1 items-center gap-1.5 max-desk:flex-col max-desk:items-start max-desk:gap-0.5">
        <%!-- The space that does not break keeps the arrow beside the last word. --%>
        <span class={[title_class(@row), "max-desk:flex-none"]} phx-no-format>{index_title(@row)}<span :if={ref = row_ref(@row)}> <.ref_after ref={ref} /></span><span :if={@row.action} class="whitespace-nowrap">&nbsp;<.icon name="hero-chevron-down-micro" class="inline-block size-3.5 align-middle text-icon group-hover:text-ink" /></span></span>
        <span
          :if={@row.data[:thread][:name]}
          class="max-w-48 truncate text-caption text-graphite max-desk:hidden"
        >
          {@row.data.thread.name}
        </span>
        <.instance_tag :if={@row.source == :peer} name={@row.data.instance} class="desk:shrink-0" />
      </span>
      <.icon
        :if={@row.action == nil}
        name="hero-chevron-right-mini"
        class={chevron_class(@wide_end)}
      />
    </button>
    """
  end

  defp row_open_class,
    do:
      "group flex min-h-(--o-control) min-w-0 flex-1 cursor-pointer items-center gap-1.5 text-left max-desk:min-h-(--o-hit)"

  # A held call with no class is titled by its raw command, which reads in
  # mono like any command.
  defp title_class(row) do
    [
      "line-clamp-2 min-w-0 flex-1 break-words wrap-anywhere text-ink",
      if(command_title?(row), do: "font-mono text-code", else: "text-body-sm")
    ]
  end

  defp command_title?(%Row{kind: :tool_hold, data: %{hold: %{class: nil}}}), do: true
  defp command_title?(_row), do: false

  # Index rows read as labels, as Sign off and Allow rows do, so a Write
  # or Import title stored as a sentence drops its closing period. A
  # trailing period immediately before an ellipsis collapses cleanly into "…".
  defp index_title(%Row{group: group, title: title}) when group in [:write, :import] do
    title
    |> normalize_ellipsis()
    |> String.replace(~r/(?<!\.)\.$/, "")
  end

  defp index_title(%Row{title: title}), do: normalize_ellipsis(title)

  defp normalize_ellipsis(title) when is_binary(title) do
    title
    |> String.replace(~r/\.+…$/, "…")
    |> String.replace(~r/\.{4,}$/, "…")
  end

  defp normalize_ellipsis(other), do: other

  # The chevron ends the row, as far from the title or the machine's tag
  # as an action would. While any row has an action, each action is at
  # least 44 px wide on the phone (an icon button) and 128 px from sm up,
  # and the chevron sits at the right end of that span: its margin plus
  # the 6 px gap and its own 16 px make the span and the row's 10 px gap.
  defp chevron_class(wide?) do
    [
      "size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5",
      if(wide?, do: "ml-8 sm:ml-29", else: "ml-1")
    ]
  end

  # Draw a ticket's ref muted after the words that name it. A hold's h- ref
  # stays on its object right below the index, so its row leaves it out.
  defp row_ref(_row), do: nil

  defp row_path(%Row{kind: :handover, id: id}, details),
    do: if(details[id][:sources] == nil, do: details[id][:path])

  defp row_path(_row, _details), do: nil

  # A machine out of reach: a calm toggle beside the source lamps, its dot a
  # hollow ring, since nothing here broke. It opens the machine's popover.
  attr :peer, :map, required: true
  attr :open, :boolean, default: false

  defp peer_lamp(assigns) do
    ~H"""
    <button
      id={"lamp-peer-" <> @peer.name}
      type="button"
      phx-click="att_peer"
      phx-value-peer={@peer.name}
      aria-haspopup="dialog"
      aria-expanded={to_string(@open)}
      aria-controls="peer-sheet"
      class={[
        "group inline-flex h-7 shrink-0 cursor-pointer items-center gap-1.5 rounded-sm pr-2 pl-2.5 text-caption font-semibold whitespace-nowrap text-ink-2 ring-1 ring-line-strong ring-inset",
        "transition-colors duration-(--o-dur-fast) not-aria-expanded:hover:bg-hover max-desk:h-(--o-hit) max-desk:px-3",
        "aria-expanded:bg-ink aria-expanded:text-canvas aria-expanded:ring-ink"
      ]}
    >
      <i
        aria-hidden="true"
        class="size-1.75 shrink-0 rounded-round ring-1 ring-graphite ring-inset group-aria-expanded:ring-canvas"
      >
      </i>
      {@peer.name} {String.downcase(InstancesComponents.status_word(@peer))}
      <.icon
        name="hero-chevron-down-micro"
        class={[
          "size-3.5 transition-transform duration-(--o-dur-fast)",
          if(@open, do: "rotate-180", else: "text-icon")
        ]}
      />
    </button>
    """
  end

  attr :peer, :map, required: true
  attr :now, :any, required: true

  defp peer_sheet(assigns) do
    assigns = assign(assigns, :restarting?, Restarting.now?(assigns.peer))

    ~H"""
    <.sheet
      id="peer-sheet"
      close="att_peer_close"
      keep="#source-lamps button"
      anchor={"#lamp-peer-" <> @peer.name}
      align={:start}
      pad={false}
      data-peer={@peer.name}
      role="dialog"
      aria-label={@peer.name <> ", " <> String.downcase(InstancesComponents.status_word(@peer))}
    >
      <header class="flex items-center gap-2 border-b border-line bg-tray py-1.5 pr-1.5 pl-4">
        <.instance_tag name={@peer.name} />
        <b class="flex-1 text-meta font-semibold">{InstancesComponents.status_word(@peer)}</b>
        <.icon_button
          id="peer-sheet-close"
          icon="hero-x-mark-mini"
          label="Close"
          size="sm"
          phx-click="att_peer_close"
        />
      </header>
      <div class="grid gap-2 px-4 py-3.5">
        <p id="peer-sheet-words" class="text-body-sm text-ink">
          <%= if @restarting? do %>
            {@peer.name} should be back shortly, by itself. Its items stay here until then.
          <% else %>
            {@peer.name}'s items stay here. You can act on them once {@peer.name} answers.
          <% end %>
        </p>
        <p
          :if={@peer[:error] && !@restarting?}
          id="peer-sheet-error"
          class="font-mono text-caption break-words text-graphite"
        >
          {@peer.error}
        </p>
        <p id="peer-sheet-seen" class="text-meta text-graphite">
          <%= if @peer.last_seen_at do %>
            Last seen {Stamp.at(@peer.last_seen_at, @now)}.
          <% else %>
            Not reached since Ontic started.
          <% end %>
        </p>
      </div>
      <div class="flex items-center justify-end gap-2 border-t border-line px-4 py-3">
        <.button
          id="peer-sheet-retry"
          type="button"
          size="sm"
          phx-click="att_peer_retry"
          phx-value-peer={@peer.name}
        >
          <.icon name="hero-arrow-path-mini" class="size-4" /> Retry {@peer.name}
        </.button>
        <.diagnose
          :if={!@restarting?}
          id="peer-sheet-diagnose"
          failure={
            %{
              what: "Reaching #{@peer.name}",
              error: @peer[:error] || "#{@peer.name} is offline.",
              host: @peer.name,
              modules: ["Ontic.Fleet.Peer", "Ontic.Fleet.Transport"]
            }
          }
        />
      </div>
    </.sheet>
    """
  end

  attr :source, :atom, required: true
  attr :message, :string, required: true
  attr :answered, :any, default: nil
  attr :partial, :boolean, default: false, doc: "some of the source's boards answered"
  attr :now, :any, required: true
  attr :retrying, :boolean, default: false

  defp source_sheet(assigns) do
    assigns =
      assign(assigns,
        name: source_name(assigns.source),
        headline: headline(assigns.source, assigns.partial),
        words: words(assigns)
      )

    ~H"""
    <.sheet
      id="source-sheet"
      close="att_source_close"
      keep="#source-lamps button"
      anchor={"#lamp-#{@source}"}
      align={:start}
      pad={false}
      data-source={@source}
      role="dialog"
      aria-label={@headline}
    >
      <header class="flex items-center gap-2 border-b border-line bg-tray py-1.5 pr-1.5 pl-4">
        <i aria-hidden="true" class="size-1.75 shrink-0 rounded-round bg-stuck"></i>
        <b class="flex-1 text-meta font-semibold">{@headline}</b>
        <.icon_button
          id="source-sheet-close"
          icon="hero-x-mark-mini"
          label="Close"
          size="sm"
          phx-click="att_source_close"
        />
      </header>
      <div class="grid gap-2 px-4 py-3.5">
        <p id="source-sheet-words" class="text-body-sm text-ink">{@words}</p>
        <p
          :if={@words != @message}
          id="source-sheet-error"
          class="font-mono text-caption break-words text-graphite"
        >
          {@message}
        </p>
        <p :if={@source != :records} id="source-sheet-answered" class="text-meta text-graphite">
          <%= if @answered do %>
            Last answered {Stamp.at(@answered, @now)}, <span id="source-sheet-age">{Attention.age(@answered, @now)}</span>.
          <% else %>
            It has not answered since Ontic started.
          <% end %>
        </p>
      </div>
      <div class="flex items-center justify-end gap-2 border-t border-line px-4 py-3">
        <.button
          id="source-sheet-retry"
          type="button"
          size="sm"
          phx-click="att_source_retry"
          phx-value-source={@source}
          disabled={@retrying}
        >
          <.retry_words name={@name} retrying={@retrying} />
        </.button>
        <.diagnose id="source-sheet-diagnose" failure={source_failure(assigns)} />
      </div>
    </.sheet>
    """
  end

  attr :name, :string, required: true
  attr :retrying, :boolean, required: true

  defp retry_words(assigns) do
    ~H"""
    <.spinner :if={@retrying} size="md" />
    <.icon :if={!@retrying} name="hero-arrow-path-mini" class="size-4" />
    {if(@retrying, do: "Asking #{@name}", else: "Retry #{@name}")}
    """
  end

  # What the list may lack while bw does not answer, in part or in whole.
  defp bw_missing(attention, now) do
    since =
      case Attention.failing_since(attention, :bw) do
        nil -> ""
        at -> " It began #{Stamp.at(at, now)}."
      end

    if Attention.partial?(attention, :bw) do
      names = Enum.join(Attention.Bw.failed(), " and ")
      "Ontic cannot read the board #{names}, so its tickets may be missing here.#{since}"
    else
      "Ontic cannot read your boards, so new tickets may be missing here. The tickets shown are from the last good check.#{since}"
    end
  end

  attr :board, :map, required: true, doc: "an `Ontic.Attention.Bw.broken/0`"
  attr :move, :map, default: nil, doc: "the folder they type, and why it was refused"

  # A board that no retry can read, with what ends it.
  defp broken_board(assigns) do
    assigns = assign(assigns, id: "home-board-" <> Row.dom_id([assigns.board.path]))

    ~H"""
    <section
      id={@id}
      class="grid max-w-(--o-layout-object) gap-2.5 rounded-lg border border-line px-4 py-3"
    >
      <div class="grid gap-0.5">
        <p class="text-body-sm text-ink">
          <b class="font-semibold">Ontic cannot read the board {@board.name}.</b> {@board.why}
        </p>
        <p class="font-mono text-caption wrap-anywhere text-graphite">{@board.path}</p>
        <p :if={@board.configured?} class="text-meta text-graphite">
          Take it out of Ontic's configuration on this machine.
        </p>
      </div>
      <form
        :if={@move}
        id={@id <> "-form"}
        phx-submit="att_board_folder"
        class="grid gap-2"
      >
        <input type="hidden" name="path" value={@board.path} />
        <.input
          id={@id <> "-folder"}
          name="folder"
          value={@move.folder}
          label="Its folder now"
          placeholder="/src/my-project"
          required
        />
        <.refusal :if={@move.error} id={@id <> "-refusal"}>{@move.error}</.refusal>
        <div class="flex flex-wrap gap-2">
          <.button type="submit" id={@id <> "-save"} size="sm" phx-disable-with="Checking folder">
            Use this folder
          </.button>
          <.button
            id={@id <> "-cancel"}
            type="button"
            size="sm"
            intent={:tertiary}
            phx-click="att_board_move"
            phx-value-path=""
          >
            Cancel
          </.button>
        </div>
      </form>
      <div :if={!@move and !@board.configured?} class="flex flex-wrap gap-2">
        <.button
          id={@id <> "-stop"}
          type="button"
          size="sm"
          phx-click="att_board_stop"
          phx-value-path={@board.path}
        >
          Stop watching this board
        </.button>
        <.button
          id={@id <> "-move"}
          type="button"
          size="sm"
          intent={:tertiary}
          phx-click="att_board_move"
          phx-value-path={@board.path}
        >
          Choose its new folder
        </.button>
      </div>
    </section>
    """
  end

  # What Ask Operator sends, from the sheet and from the note about the boards.
  defp source_failure(%{source: source, message: message, now: now} = failing) do
    %{
      what: "Home's #{source_name(source)} refresh",
      error: "#{words(failing)} #{message}",
      at: now,
      records: [{"source", to_string(source)}],
      modules: ["Ontic.Attention", source_module(source), "Ontic.Jobs.AttentionRefresh"]
    }
  end

  defp source_module(:bw), do: "Ontic.Attention.Bw"
  defp source_module(:records), do: "Ontic.Repo"
  defp source_module(_mcpd), do: "Ontic.Mcpd.Poller"

  # The error in words: what broke and what to do, with mcpd's or bw's own
  # message under it when that says more.
  defp words(%{source: :bw, partial: true}),
    do:
      "That board's tickets are missing until bw can read it. Tickets from the other boards still show."

  defp words(%{source: :bw, message: message}) do
    cond do
      message =~ ~r/did not (finish|answer)/ ->
        "bw took too long on a board, so Ontic stopped it."

      message =~ "not on PATH" ->
        "Ontic cannot find the bw command."

      true ->
        "bw failed with an error."
    end
  end

  defp words(%{source: :mcpd}),
    do: "Ontic cannot read mcpd's approval cards. Start mcpd on this machine."

  defp words(%{source: :records}),
    do: "Ontic could not read its own timers, routines and proposals, so none of them show here."

  attr :row, Row, required: true
  attr :down, :boolean, default: false
  attr :detail, :map, default: %{}
  attr :class, :any, default: nil

  # An index row's one-tap action draws bordered: the item's object below
  # carries its one orange action, so the screen shows one per item
  # (ontic.web.shell.req.one_orange).
  defp row_action(%{row: %Row{action: :approve}} = assigns) do
    ~H"""
    <.button
      id={"waiting-row-" <> @row.id <> "-approve"}
      type="button"
      size="sm"
      phx-click="att_approve"
      phx-value-row={@row.id}
      disabled={@down}
      class={@class}
    >
      Approve
    </.button>
    """
  end

  # The folded row of an agent's question links to its thread. Its card takes the answer
  # (ontic.web.threads.req.question_card).
  defp row_action(%{row: %Row{action: :answer}} = assigns) do
    assigns = assign(assigns, link: OnticWeb.ObjectComponents.question_link(assigns.row))

    ~H"""
    <.button
      :if={@link}
      id={"waiting-row-" <> @row.id <> "-answer"}
      navigate={@link}
      size="sm"
      class={@class}
    >
      Answer
    </.button>
    """
  end

  defp row_action(%{row: %Row{action: :thumbs_up}} = assigns) do
    ~H"""
    <.button
      id={"waiting-row-" <> @row.id <> "-thumbs"}
      type="button"
      size="sm"
      phx-click="att_thumbs"
      phx-value-row={@row.id}
      disabled={@down}
      class={@class}
      aria-label="Thumbs up"
    >
      <.icon name="hero-hand-thumb-up-mini" class="size-4" />
      <span class="max-sm:hidden">Thumbs up</span>
    </.button>
    """
  end

  defp row_action(%{row: %Row{kind: :failed_commitment, action: :retry}} = assigns) do
    ~H"""
    <.button
      id={"waiting-row-" <> @row.id <> "-retry"}
      type="button"
      size="sm"
      phx-click="att_retry"
      phx-value-row={@row.id}
      disabled={@down}
      class={@class}
    >
      Retry
    </.button>
    """
  end

  defp row_action(%{row: %Row{action: :skip}} = assigns) do
    ~H"""
    <.button
      id={"waiting-row-" <> @row.id <> "-skip"}
      type="button"
      size="sm"
      phx-click={if(@row.source == :peer, do: "att_remote", else: "att_settle")}
      phx-value-row={@row.id}
      phx-value-decision={if(@row.source == :peer, do: "settle")}
      disabled={@down}
      class={@class}
    >
      Skip
    </.button>
    """
  end

  defp row_action(%{row: %Row{action: :got_it}} = assigns) do
    ~H"""
    <.button
      id={"waiting-row-" <> @row.id <> "-settle"}
      type="button"
      size="sm"
      phx-click={if(@row.source == :peer, do: "att_remote", else: "att_settle")}
      phx-value-row={@row.id}
      phx-value-decision={if(@row.source == :peer, do: "settle")}
      disabled={@down}
      class={@class}
    >
      Got it
    </.button>
    """
  end

  defp row_action(%{row: %Row{action: :dismiss}} = assigns) do
    ~H"""
    <.button
      id={"waiting-row-" <> @row.id <> "-dismiss"}
      type="button"
      size="sm"
      phx-click="att_deny"
      phx-value-row={@row.id}
      disabled={@down}
      class={@class}
    >
      Dismiss
    </.button>
    """
  end

  defp row_action(%{row: %Row{kind: kind, action: :retry}} = assigns)
       when kind in [:failed_routine, :failed_command] do
    ~H"""
    <.button
      id={"waiting-row-" <> @row.id <> "-retry"}
      type="button"
      size="sm"
      phx-click="att_retry"
      phx-value-row={@row.id}
      disabled={@down}
      class={@class}
    >
      Run now
    </.button>
    """
  end

  defp row_action(%{row: %Row{kind: :stuck_session, action: :retry, data: data}} = assigns) do
    assigns =
      assign(assigns,
        path: data[:path] || (data[:thread] && data.thread.path),
        start?: starter(assigns.row) != nil
      )

    ~H"""
    <.button
      :if={@start?}
      id={"waiting-row-" <> @row.id <> "-start"}
      type="button"
      size="sm"
      phx-click="att_retry"
      phx-value-row={@row.id}
      disabled={@down}
      class={@class}
    >
      Start it again
    </.button>
    <.button
      :if={@path && not @start?}
      id={"waiting-row-" <> @row.id <> "-retry"}
      navigate={@path}
      size="sm"
      class={@class}
    >
      Open thread
    </.button>
    """
  end

  defp row_action(%{row: %Row{action: :retry}} = assigns) do
    best =
      case assigns.detail[:retry] do
        %{allowed: [best | _]} -> best
        _ -> nil
      end

    assigns = assign(assigns, best: best)

    ~H"""
    <.button
      :if={@best}
      id={"waiting-row-" <> @row.id <> "-retry"}
      type="button"
      size="sm"
      phx-click="att_retry"
      phx-value-row={@row.id}
      phx-value-pair={"#{@best.harness}:#{@best.profile}"}
      disabled={@down}
      class={@class}
    >
      <.icon name="hero-arrow-path-mini" class="size-4" /> Retry on {@best.label}
    </.button>
    """
  end

  attr :agents, :list, required: true
  attr :limit, :integer, required: true

  # Your agents: each live row draws the mark with its presence ring and
  # harness badge, and the presence word the rail and the thread header
  # read (ontic.web.shell.req.presence_words). Older project managers fold away as in Quiet, and All agents
  # opens the full list on /agents.
  defp your_agents(assigns) do
    {agents, older} = Presence.fold(assigns.agents)
    # What works now first, where Working agents in the strip above leads.
    agents = Enum.sort_by(agents, &(&1.presence != :working))

    assigns =
      assign(assigns,
        agents: agents,
        folded?: older != [],
        working: Enum.count(agents, &(&1.presence == :working))
      )

    ~H"""
    <section
      id="your-agents"
      class="scroll-mt-24 max-w-(--o-layout-object) overflow-hidden rounded-obj border border-line bg-raised"
    >
      <header class="flex items-center gap-2 border-b border-line bg-tray px-4 py-2.5">
        <.icon name="hero-user-group-micro" class="size-4 text-icon" />
        <b class="flex-1 text-meta font-semibold">Your agents</b>
        <.lamp :if={@working > 0} kind="live">
          {@working} {Presence.word(:working) |> String.downcase()}
        </.lamp>
      </header>
      <ul class="grid px-2 py-1.5">
        <li
          :for={agent <- Enum.take(@agents, @limit)}
          id={"agent-state-" <> Row.dom_id([agent.slug])}
          data-presence={agent.presence}
          class="flex min-h-(--o-row) items-center gap-3 rounded-md px-2 py-1.5"
        >
          <.agent_mark
            mark={agent.mark}
            size={32}
            presence={agent.presence}
            harness={agent.harness}
            label={agent.name}
          />
          <span class="grid min-w-0 flex-1">
            <span class="flex min-w-0 items-baseline gap-1.5">
              <b class="truncate text-body-sm font-semibold text-ink">{agent.name}</b>
              <.instance_tag :if={agent[:instance]} name={agent.instance} class="shrink-0" />
              <span
                :if={agent.ref && agent.ref != agent.name}
                class="shrink-0 font-mono text-caption text-graphite"
              >
                {agent.ref}
              </span>
            </span>
            <span class="truncate text-meta text-graphite" data-word>
              {agent_word(agent)}{agent_extra(agent)}
            </span>
          </span>
          <.button
            navigate={agent.path}
            intent={:tertiary}
            size="sm"
            aria-label={
              "Open #{agent.name}'s thread" <> if(agent[:instance], do: " on #{agent.instance}", else: "")
            }
          >
            Open thread
          </.button>
        </li>
      </ul>
      <.page_more list="agents" noun="agent" remaining={length(@agents) - @limit} />
      <div :if={@folded?} class="px-4 pb-3">
        <.button id="your-agents-all" navigate={~p"/agents"} intent={:tertiary}>
          All agents
        </.button>
      </div>
    </section>
    """
  end

  attr :list, :string, required: true

  attr :noun, :string, required: true
  attr :remaining, :integer, required: true

  defp page_more(assigns) do
    assigns = assign(assigns, :label, page_label(assigns.remaining, assigns.noun))

    ~H"""
    <div :if={@remaining > 0} class="px-4 pb-3">
      <.button
        id={"home-more-" <> @list}
        type="button"
        intent={:secondary}
        phx-click="home_more"
        phx-value-list={@list}
        class="w-full desk:w-auto"
      >
        {@label}
      </.button>
    </div>
    """
  end

  defp page_label(1, noun), do: "Show 1 more #{noun}"
  defp page_label(n, noun) when n > @page_size, do: "Show #{@page_size} of #{n} more #{noun}s"
  defp page_label(n, noun), do: "Show #{n} more #{noun}s"

  @doc """
  The toast a thumbs up, a conflict resolution or a kind approval raises,
  with Undo on the safe tokens.
  """
  attr :toast, :map, default: nil

  def att_toast(assigns) do
    ~H"""
    <.toast
      :if={@toast}
      id="att-toast"
      undo={@toast[:change_id] && "att_undo"}
      undo_value={%{change: @toast[:change_id]}}
      dismiss="att_dismiss"
    >
      {@toast.text}
    </.toast>
    """
  end

  defp agent_word(%{presence: presence, unread?: true} = agent) when presence in [:idle, :off],
    do: Presence.no_reply(agent) || Presence.word(presence)

  defp agent_word(agent), do: Presence.word(agent.presence)

  defp agent_extra(agent) do
    workers = agent[:delegated_count] || 0
    helpers = agent[:helpers_count] || 0

    parts =
      [
        if(workers > 0, do: "#{workers} #{if workers == 1, do: "worker", else: "workers"}"),
        if(helpers > 0, do: "#{helpers} #{if helpers == 1, do: "helper", else: "helpers"}")
      ]
      |> Enum.reject(&is_nil/1)

    if parts == [], do: "", else: " · " <> Enum.join(parts, ", ")
  end

  attr :guard, :map, required: true
  attr :now, :any, required: true

  defp home_guard_line(assigns) do
    g = assigns.guard

    other_parts =
      [
        if(g.watches > 0, do: "#{g.watches} #{if g.watches == 1, do: "timer", else: "timers"}"),
        if(g.routines > 0,
          do: "#{g.routines} #{if g.routines == 1, do: "routine", else: "routines"}"
        ),
        if(g.workers > 0, do: "#{g.workers} #{if g.workers == 1, do: "worker", else: "workers"}")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    pr_label =
      if g.pr_watches > 0,
        do: "#{g.pr_watches} #{if g.pr_watches == 1, do: "PR", else: "PRs"}"

    assigns = assign(assigns, other_parts: other_parts, pr_label: pr_label)

    ~H"""
    <p id="home-guard" class="flex flex-wrap items-center gap-1.5 px-1 text-meta text-graphite">
      <.icon name={Ontic.Icons.of(:wakes)} class="size-3.5 shrink-0 text-icon" />
      <span>
        Wakes agents<span :if={@guard.next_run_at}>, next {Stamp.at(@guard.next_run_at, @now)} (<ThreadComponents.clock
            id="home-guard-countdown"
            until={@guard.next_run_at}
          />)</span> ·
      </span>
      <.link
        :if={@other_parts != ""}
        navigate="/schedules"
        class="hover:text-ink hover:underline"
      >
        {@other_parts}
      </.link>
      <span :if={@other_parts != "" && @pr_label} aria-hidden="true">·</span>
      <.link
        :if={@pr_label}
        id="home-guard-prs"
        navigate="/prs"
        class="hover:text-ink hover:underline"
      >
        {@pr_label}
      </.link>
    </p>
    """
  end

  # What holds up an agent stands before every group, and in By project first in its own.
  # What is new while the list is in use stands after them.
  defp grouped_rows(rows, group_by, row_projects) do
    {new, rows} = Enum.split_with(rows, &(&1.shelf == :new))

    {first, rows} =
      if group_by == :project, do: {[], rows}, else: Enum.split_with(rows, &(&1.shelf == :agents))

    for {_key, _label, [_ | _]} = group <-
          [{:agents, "Agent waits", first}] ++
            by_group(rows, group_by, row_projects) ++ [{:new, "New", new}],
        do: group
  end

  defp by_group(rows, :project, row_projects) do
    rows
    |> Enum.group_by(fn row ->
      case Map.get(row_projects, row.id) do
        %{key: key, name: name} -> {key, name}
        _ -> {"general", "General"}
      end
    end)
    |> Enum.sort_by(fn {{key, name}, _rows} ->
      {if(key == "general", do: 1, else: 0), String.downcase(name)}
    end)
    |> Enum.map(fn {{key, name}, matched} -> {key, name, matched} end)
  end

  defp by_group(rows, _action, _row_projects) do
    for {group, matched} <- grouped(rows), do: {group, verb(group), matched}
  end

  defp row_project_name(row_projects, id) do
    case Map.get(row_projects, id) do
      %{name: name} -> name
      _ -> nil
    end
  end

  defp grouped(rows) do
    known = Row.groups() |> Enum.map(&elem(&1, 0))
    extras = rows |> Enum.map(& &1.group) |> Enum.uniq() |> Kernel.--(known)

    for group <- known ++ extras,
        matched = Enum.filter(rows, &(&1.group == group)),
        matched != [],
        do: {group, matched}
  end

  defp verb(group) do
    Keyword.get(Row.groups(), group) ||
      group |> to_string() |> String.replace("_", " ") |> String.capitalize()
  end

  defp check_clocks(attention, sheet) do
    clocks =
      for row <- attention.rows, at = checked(attention, row) do
        id = "object-" <> row.id
        base = %{since: iso(at), source: row.source}

        [
          Map.merge(base, %{id: id <> "-checked", format: "checked"}),
          Map.merge(base, %{
            id: id <> "-body",
            selector: ":scope > p.sm\\:hidden",
            format: "checked_phone"
          })
        ]
      end

    with source when not is_nil(source) <- sheet,
         %{checked_at: %DateTime{} = at} <- attention.sources[source] do
      [
        %{id: "source-sheet-age", since: iso(at), source: source, format: "age"}
        | List.flatten(clocks)
      ]
    else
      _ -> List.flatten(clocks)
    end
  end

  defp checked(%Attention{sources: sources}, %Row{source: source})
       when source in [:mcpd, :bw],
       do: sources[source] && sources[source].checked_at

  defp checked(_state, _row), do: nil

  # The words after the hero's count: "6 things need you".
  defp things(1), do: "thing needs you"
  defp things(_n), do: "things need you"

  defp source_key("bw"), do: :bw
  defp source_key("mcpd"), do: :mcpd
  defp source_key("records"), do: :records
  defp source_key(_source), do: nil

  # A bw check where some boards answered names the board, not all of bw.
  defp not_answering(source, true), do: "#{source_name(source)} board not answering"
  defp not_answering(source, false), do: "#{source_name(source)} not answering"

  defp headline(source, true), do: "A #{source_name(source)} board is not answering"
  defp headline(source, false), do: "#{source_name(source)} is not answering"

  defp source_name(:mcpd), do: "mcpd"
  defp source_name(:bw), do: "bw"
  defp source_name(:records), do: "Database"
end
