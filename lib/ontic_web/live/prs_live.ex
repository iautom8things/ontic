defmodule OnticWeb.PrsLive do
  @moduledoc """
  /prs (ontic.web.shell.req.prs_page): cross-project pull request working list
  under the current domain and space focus.

  First paint runs zero queries (`start_async/3`). Watches are deduplicated
  by `{repo_slug, pr_number}` via `OnticWeb.PrWatchView`, streamed into
  mutually exclusive attention bands with cursor pagination (`LIMIT 30`) and
  stripped check payloads (`include_details: false`). Individual PR check
  details load lazily via `PrWatchView.load_detail/1` only when opening the
  drawer; Ended PRs load lazily when toggling the Ended section; Watch PR
  sheet options load lazily on open; PubSub bursts coalesce across 150 ms.
  """
  use OnticWeb, :live_view

  import Ecto.Query, only: [from: 2, subquery: 1, where: 3]
  import OnticWeb.ShellComponents, only: [badge: 1, page: 1, page_head: 1]
  import OnticWeb.AskPage, only: [page_ask_button: 1]
  import OnticWeb.Components.PrComponents

  alias Ontic.{PrWatcher, Repo, Stamp}
  alias Ontic.Fleet.Remote
  alias Ontic.PrWatcher.Watch
  alias OnticWeb.Components.WatchPrSheet
  alias OnticWeb.{AskPage, DomainFocus, LeftOut, LinkedAsk, LinkedPullRequests}
  alias OnticWeb.PrWatchView
  alias Phoenix.LiveView.AsyncResult

  @page_limit 30
  @coalesce_ms 150
  @ask_again_ms to_timeout(second: 30)
  @ended_window_seconds 7 * 86_400

  @band_streams %{
    attention: :pr_attention,
    in_progress: :pr_in_progress,
    ready: :pr_ready,
    draft: :pr_draft,
    ended: :pr_ended
  }

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(
        filters: PrWatchView.default_filters(),
        selected_id: nil,
        selected_group: nil,
        reveal_item: nil,
        reveal_target: nil,
        reveal_key: 0,
        checking?: false,
        asked: MapSet.new(),
        unsaid: %{},
        ended_open?: false,
        ended_loading?: false,
        ended_has_more?: false,
        ended_next_cursor: nil,
        loading_more?: false,
        watch_sheet: nil,
        watch_there: nil,
        watch_anchor: "#pr-watch-new",
        wake_sheet: nil,
        ctx: nil,
        page: AsyncResult.loading()
      )
      |> put_private(:pr_groups, %{})
      |> put_private(:pr_by_watch_id, %{})
      |> put_private(:pr_refresh_timer, nil)
      |> put_private(:pr_skip_broadcast, nil)
      # What each linked machine told of its pull requests, which ones did not answer and when,
      # and which ones are asked now.
      |> put_private(:pr_said, %{})
      |> put_private(:pr_unsaid, %{})
      |> put_private(:pr_asking, MapSet.new())
      |> configure_pr_streams()

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, PrWatcher.topic())
    end

    {:ok, socket}
  end

  defp configure_pr_streams(socket) do
    Enum.reduce(Map.values(@band_streams), socket, fn stream_name, acc ->
      acc
      |> stream_configure(stream_name, dom_id: &("pr-row-" <> &1.id))
      |> stream(stream_name, [])
    end)
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    filters = PrWatchView.parse_filters(params)
    item = non_empty(Map.get(params, "item"))
    ended_open? = filters["state"] == "ended"

    socket =
      socket
      |> assign(
        filters: filters,
        ended_open?: ended_open?,
        ended_loading?: false,
        ended_has_more?: false,
        ended_next_cursor: nil,
        loading_more?: false
      )
      |> maybe_set_reveal(item)

    if connected?(socket) do
      {:noreply, load(socket)}
    else
      {:noreply, socket}
    end
  end

  defp maybe_set_reveal(socket, nil), do: assign(socket, reveal_item: nil, reveal_target: nil)

  defp maybe_set_reveal(socket, item) do
    if item != socket.assigns.reveal_item do
      assign(socket, reveal_item: item, reveal_key: socket.assigns.reveal_key + 1)
    else
      socket
    end
  end

  defp load(socket) do
    focus = Map.get(socket.assigns, :domain_focus, :all)
    filters = socket.assigns.filters
    ended_open? = socket.assigns.ended_open? or filters["state"] == "ended"
    reveal_item = socket.assigns.reveal_item
    selected_id = socket.assigns.selected_id
    selected_watch_id = selected_watch_id(socket)
    said = said(socket)

    start_async(socket, :load_board, fn ->
      now = DateTime.utc_now()
      all_ended_filter? = filters["state"] == "ended"

      board =
        PrWatchView.load_board(focus, filters, now,
          include_details: false,
          include_ended: all_ended_filter?,
          keep: reveal_item,
          limit: @page_limit,
          said: said
        )

      {ended_groups, ended_has_more?, ended_next_cursor, ended_count, auto_open_ended?} =
        load_ended_summary(focus, filters, now, board, ended_open?, {reveal_item, said})

      refreshed_selected =
        refresh_selected_detail(selected_id, selected_watch_id, board, ended_groups, now)

      %{
        board: board,
        ended_groups: ended_groups,
        ended_has_more?: ended_has_more?,
        ended_next_cursor: ended_next_cursor,
        ended_count: ended_count,
        auto_open_ended?: auto_open_ended?,
        refreshed_selected: refreshed_selected,
        seen: LinkedPullRequests.seen(focus)
      }
    end)
  end

  defp load_ended_summary(_focus, %{"state" => "ended"}, _now, board, _ended_open?, _shown) do
    {board.ended, board.has_more?, board.next_cursor, length(board.ended), true}
  end

  defp load_ended_summary(focus, filters, now, board, ended_open?, {reveal_item, said}) do
    reveal_in_live? =
      is_binary(reveal_item) and Map.has_key?(board.by_watch_id, reveal_item)

    need_ended? = ended_open? or (is_binary(reveal_item) and not reveal_in_live?)

    if need_ended? do
      ended_board =
        PrWatchView.load_board(focus, Map.put(filters, "state", "ended"), now,
          include_details: false,
          include_ended: true,
          keep: reveal_item,
          limit: @page_limit,
          said: said
        )

      recent_ended = filter_recent_ended(ended_board.ended, now)

      reveal_in_ended? =
        is_binary(reveal_item) and
          Enum.any?(recent_ended, fn g ->
            g.id == reveal_item or Enum.any?(g.watchers, &(&1.watch_id == reveal_item))
          end)

      {recent_ended, ended_board.has_more? and length(recent_ended) == @page_limit,
       ended_board.next_cursor,
       max(length(recent_ended), count_recent_ended(focus, filters, now, board)),
       ended_open? or reveal_in_ended?}
    else
      count = count_recent_ended(focus, filters, now, board)
      {[], false, nil, count, false}
    end
  end

  defp filter_recent_ended(groups, now) do
    Enum.filter(groups, fn g ->
      ended_at = g.state_changed_at || g.primary_watch.updated_at || g.primary_watch.inserted_at
      is_nil(ended_at) or DateTime.diff(now, ended_at, :second) <= @ended_window_seconds
    end)
  end

  # A pull request of several machines counts once, and not while one of them still watches it.
  defp count_recent_ended(focus, filters, now, board) do
    cutoff = DateTime.add(now, -@ended_window_seconds, :second)
    domain_wall = DomainFocus.wall(focus)
    instance = filters["instance"] || ""

    here =
      if instance not in ["", "all", "local"] and instance != Ontic.Instances.name() do
        []
      else
        base =
          from w in Watch,
            where: w.status in [:merged, :closed, :stopped],
            where: coalesce(w.state_changed_at, coalesce(w.updated_at, w.inserted_at)) >= ^cutoff,
            distinct: true,
            select: %{repo: fragment("lower(?)", w.repo_slug), number: w.pr_number}

        base =
          case domain_wall do
            wall when wall in [:work, :personal] -> where(base, [w], w.domain == ^wall)
            _ -> base
          end

        Repo.all(from pr in subquery(base), select: {pr.repo, pr.number})
      end

    there =
      if instance == "local" do
        []
      else
        for rw <- Remote.pr_watches(),
            Remote.in_focus?(rw.domain, focus),
            rw.status in [:merged, :closed, :stopped],
            instance in ["", "all"] or rw.instance == instance,
            do: {String.downcase(rw.repo_slug), rw.pr_number}
      end

    live = for %{band: band, key: key} when band != :ended <- board.all_groups, do: key
    (here ++ there) |> Enum.uniq() |> Kernel.--(live) |> length()
  end

  defp refresh_selected_detail(nil, _watch_id, _board, _ended_groups, _now), do: nil

  defp refresh_selected_detail(selected_id, watch_id, board, ended_groups, now) do
    in_loaded =
      Map.get(board.by_watch_id, selected_id) ||
        Enum.find(ended_groups, &(&1.id == selected_id))

    cond do
      in_loaded ->
        PrWatchView.whole(in_loaded, now)

      is_binary(watch_id) ->
        case PrWatchView.load_detail(watch_id, now: now) do
          {:ok, %{group: full_group}} -> full_group
          _ -> nil
        end

      true ->
        case PrWatchView.load_detail(selected_id, now: now) do
          {:ok, %{group: full_group}} -> full_group
          _ -> nil
        end
    end
  end

  defp selected_watch_id(%{assigns: %{selected_group: %{primary_watch: %{id: id}}}})
       when is_binary(id),
       do: id

  defp selected_watch_id(%{assigns: %{selected_id: id}}), do: id

  @doc false
  def read(focus, filters \\ PrWatchView.default_filters()),
    do: PrWatchView.load_board(focus, filters)

  ## Async callbacks

  @impl Phoenix.LiveView
  def handle_async(:load_board, {:ok, payload}, socket) do
    %{
      board: board,
      ended_groups: ended_groups,
      ended_has_more?: ended_has_more?,
      ended_next_cursor: ended_next_cursor,
      ended_count: ended_count,
      auto_open_ended?: auto_open_ended?,
      refreshed_selected: refreshed_selected,
      seen: seen
    } = payload

    band_counts = %{
      attention: length(board.bands.attention),
      in_progress: length(board.bands.in_progress),
      ready: length(board.bands.ready),
      draft: length(board.bands.draft)
    }

    loaded_groups =
      board.bands.attention ++
        board.bands.in_progress ++
        board.bands.ready ++ board.bands.draft ++ ended_groups

    {groups_by_id, by_watch_id} = build_group_indices(loaded_groups)

    visible_live =
      band_counts.attention + band_counts.in_progress + band_counts.ready + band_counts.draft

    ended_loaded_count = length(ended_groups)
    visible_count = visible_live + ended_loaded_count

    page_meta = %{
      band_counts: band_counts,
      ended_count: ended_count,
      ended_loaded_count: ended_loaded_count,
      active_pr_count: board.active_pr_count,
      total_unfiltered: board.active_pr_count + ended_count,
      visible_count: visible_count,
      has_more?: board.has_more? and socket.assigns.filters["state"] != "ended",
      next_cursor: if(socket.assigns.filters["state"] != "ended", do: board.next_cursor),
      projects: board.projects,
      watcher_options: board.watcher_options,
      target_scope_label: board.target_scope_label,
      freshness: board.freshness,
      rate_limits: board.rate_limits,
      local_instance: board.local_instance,
      peer_instances: board.peer_instances,
      machine_options: board.machine_options,
      left_out: board.left_out
    }

    reveal_target =
      case socket.assigns.reveal_item do
        nil ->
          nil

        item ->
          case Map.get(by_watch_id, item) || Map.get(groups_by_id, item) do
            %{id: gid} -> "pr-row-" <> gid
            nil -> nil
          end
      end

    selected_group =
      if socket.assigns.selected_id do
        refreshed_selected || Map.get(groups_by_id, socket.assigns.selected_id)
      else
        nil
      end

    selected_id = selected_group && selected_group.id

    socket =
      socket
      |> put_private(:pr_groups, groups_by_id)
      |> put_private(:pr_by_watch_id, by_watch_id)
      |> assign(
        page: AsyncResult.ok(page_meta),
        ended_open?: auto_open_ended?,
        ended_loading?: false,
        ended_has_more?: ended_has_more?,
        ended_next_cursor: ended_next_cursor,
        loading_more?: false,
        reveal_target: reveal_target,
        selected_id: selected_id,
        selected_group: selected_group
      )
      |> stream(:pr_attention, board.bands.attention, reset: true)
      |> stream(:pr_in_progress, board.bands.in_progress, reset: true)
      |> stream(:pr_ready, board.bands.ready, reset: true)
      |> stream(:pr_draft, board.bands.draft, reset: true)
      |> stream(:pr_ended, ended_groups, reset: true)
      |> ask_said(seen)

    {:noreply, socket}
  end

  def handle_async(:load_board, {:exit, reason}, socket) do
    {:noreply, assign(socket, page: AsyncResult.failed(socket.assigns.page, reason))}
  end

  # The rows stand already. What the machine tells of them comes in with the next read.
  def handle_async({:said, name, mark}, result, socket) do
    socket = put_private(socket, :pr_asking, MapSet.delete(socket.private.pr_asking, name))

    case result do
      {:ok, {:ok, said}} ->
        told = Map.put(socket.private.pr_said, name, {mark, said})
        {:noreply, socket |> put_private(:pr_said, told) |> note(name, nil) |> load()}

      {:ok, {:gone, why}} ->
        told = Map.delete(socket.private.pr_said, name)
        {:noreply, socket |> put_private(:pr_said, told) |> unsaid(name, mark, why) |> load()}

      {:ok, {:error, why}} ->
        {:noreply, unsaid(socket, name, mark, why)}

      {:exit, _reason} ->
        {:noreply, unsaid(socket, name, mark, "Ontic could not ask #{name}.")}
    end
  end

  def handle_async({:asked, id, instance, action}, result, socket) do
    socket = update(socket, :asked, &MapSet.delete(&1, {id, action}))

    case result do
      {:ok, {:ok, _answer}} ->
        {:noreply, answered(socket, id, instance, action)}

      _not_done ->
        reason = with {:ok, {:error, reason}} <- result, do: reason
        {:noreply, not_done(socket, id, action, remote_pr_error(instance, reason))}
    end
  end

  def handle_async({:asked_all, here}, result, socket) do
    socket = update(socket, :asked, &MapSet.delete(&1, {:all, :check_now}))

    case result do
      {:ok, there} ->
        {:noreply, said_all(socket, here, there)}

      {:exit, _reason} ->
        {:noreply, put_flash(socket, :error, "The linked machines were not asked. Try again.")}
    end
  end

  def handle_async(:ask_page, {:ok, rows}, socket) do
    AskPage.open("prs-ask", %{
      name: "Pull requests",
      hint: "What needs me here?",
      rows: rows
    })

    {:noreply, socket}
  end

  def handle_async(:ask_page, {:exit, _reason}, socket),
    do:
      {:noreply, put_flash(socket, :error, "The rows of this page could not be read. Try again.")}

  def handle_async(:load_more_board, {:ok, board}, socket) do
    case loaded(socket) do
      nil ->
        {:noreply, assign(socket, loading_more?: false)}

      meta ->
        new_groups =
          board.bands.attention ++
            board.bands.in_progress ++ board.bands.ready ++ board.bands.draft

        {next_groups, next_by_watch} =
          merge_group_indices(
            socket.private[:pr_groups],
            socket.private[:pr_by_watch_id],
            new_groups
          )

        band_counts = %{
          attention: meta.band_counts.attention + length(board.bands.attention),
          in_progress: meta.band_counts.in_progress + length(board.bands.in_progress),
          ready: meta.band_counts.ready + length(board.bands.ready),
          draft: meta.band_counts.draft + length(board.bands.draft)
        }

        visible_count =
          band_counts.attention + band_counts.in_progress + band_counts.ready +
            band_counts.draft + meta.ended_loaded_count

        next_meta = %{
          meta
          | band_counts: band_counts,
            visible_count: visible_count,
            has_more?: board.has_more?,
            next_cursor: board.next_cursor
        }

        socket =
          socket
          |> put_private(:pr_groups, next_groups)
          |> put_private(:pr_by_watch_id, next_by_watch)
          |> assign(page: AsyncResult.ok(next_meta), loading_more?: false)
          |> append_band(:pr_attention, board.bands.attention)
          |> append_band(:pr_in_progress, board.bands.in_progress)
          |> append_band(:pr_ready, board.bands.ready)
          |> append_band(:pr_draft, board.bands.draft)

        {:noreply, socket}
    end
  end

  def handle_async(:load_more_board, {:exit, _reason}, socket) do
    {:noreply, assign(socket, loading_more?: false)}
  end

  def handle_async(:load_ended, {:ok, {ended_groups, has_more?, next_cursor, append?}}, socket) do
    case loaded(socket) do
      nil ->
        {:noreply, assign(socket, ended_loading?: false)}

      meta ->
        {next_groups, next_by_watch} =
          merge_group_indices(
            socket.private[:pr_groups],
            socket.private[:pr_by_watch_id],
            ended_groups
          )

        ended_loaded_count =
          if append?,
            do: meta.ended_loaded_count + length(ended_groups),
            else: length(ended_groups)

        visible_live =
          meta.band_counts.attention + meta.band_counts.in_progress +
            meta.band_counts.ready + meta.band_counts.draft

        next_meta = %{
          meta
          | ended_loaded_count: ended_loaded_count,
            ended_count: max(meta.ended_count, ended_loaded_count),
            visible_count: visible_live + ended_loaded_count
        }

        socket =
          socket
          |> put_private(:pr_groups, next_groups)
          |> put_private(:pr_by_watch_id, next_by_watch)
          |> assign(
            page: AsyncResult.ok(next_meta),
            ended_loading?: false,
            ended_has_more?: has_more?,
            ended_next_cursor: next_cursor
          )
          |> then(fn s ->
            if append?,
              do: append_band(s, :pr_ended, ended_groups),
              else: stream(s, :pr_ended, ended_groups, reset: true)
          end)

        {:noreply, socket}
    end
  end

  def handle_async(:load_ended, {:exit, _reason}, socket) do
    {:noreply, assign(socket, ended_loading?: false)}
  end

  ## Filtering & navigation events

  @impl Phoenix.LiveView
  def handle_event("filter", params, socket) do
    current = socket.assigns.filters

    filters = %{
      "q" => Map.get(params, "q", current["q"] || ""),
      "project" => Map.get(params, "project", current["project"] || ""),
      "state" => Map.get(params, "state", current["state"] || ""),
      "watcher" => Map.get(params, "watcher", current["watcher"] || ""),
      "target" => current["target"] || "",
      "instance" => current["instance"] || ""
    }

    {:noreply, push_patch(socket, to: filter_path(filters))}
  end

  def handle_event("filter_instance", %{"instance" => instance}, socket) do
    current = socket.assigns.filters
    next = if instance in ["all", ""], do: "", else: instance
    filters = Map.put(current, "instance", next)
    {:noreply, push_patch(socket, to: filter_path(filters))}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply, push_patch(socket, to: "/prs")}
  end

  ## Pagination & Lazy Ended PRs

  # Read afresh and whole, so the count of what is left out is right before Show more.
  def handle_event("ask_page", _params, socket) do
    focus = Map.get(socket.assigns, :domain_focus, :all)
    %{filters: filters, ended_open?: ended?} = socket.assigns

    {:noreply,
     start_async(socket, :ask_page, fn ->
       board =
         PrWatchView.load_board(focus, filters, DateTime.utc_now(),
           include_details: false,
           include_ended: ended?
         )

       bands = board.bands

       Enum.map(
         bands.attention ++ bands.in_progress ++ bands.ready ++ bands.draft ++ board.ended,
         &{"pr-row-" <> &1.id, PrWatchView.row_text(&1)}
       )
     end)}
  end

  def handle_event("load_more", _params, socket) do
    with %{has_more?: true, next_cursor: cursor} when not is_nil(cursor) <- loaded(socket),
         false <- socket.assigns.loading_more? do
      said = said(socket)
      focus = Map.get(socket.assigns, :domain_focus, :all)
      filters = socket.assigns.filters

      socket =
        socket
        |> assign(loading_more?: true)
        |> start_async(:load_more_board, fn ->
          PrWatchView.load_board(focus, filters,
            include_details: false,
            include_ended: false,
            limit: @page_limit,
            cursor: cursor,
            said: said
          )
        end)

      {:noreply, socket}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("toggle_ended", _params, socket) do
    if socket.assigns.ended_open? do
      {:noreply, assign(socket, ended_open?: false)}
    else
      focus = Map.get(socket.assigns, :domain_focus, :all)
      filters = socket.assigns.filters
      all_ended? = filters["state"] == "ended"
      said = said(socket)

      socket =
        socket
        |> assign(ended_open?: true, ended_loading?: true)
        |> start_async(:load_ended, fn ->
          now = DateTime.utc_now()

          board =
            PrWatchView.load_board(focus, Map.put(filters, "state", "ended"), now,
              include_details: false,
              include_ended: true,
              limit: @page_limit,
              said: said
            )

          groups = if all_ended?, do: board.ended, else: filter_recent_ended(board.ended, now)
          has_more? = board.has_more? and (all_ended? or length(groups) == @page_limit)
          {groups, has_more?, board.next_cursor, false}
        end)

      {:noreply, socket}
    end
  end

  def handle_event("load_more_ended", _params, socket) do
    cursor = socket.assigns.ended_next_cursor

    if socket.assigns.ended_has_more? and not is_nil(cursor) and not socket.assigns.ended_loading? do
      focus = Map.get(socket.assigns, :domain_focus, :all)
      filters = socket.assigns.filters
      all_ended? = filters["state"] == "ended"
      said = said(socket)

      socket =
        socket
        |> assign(ended_loading?: true)
        |> start_async(:load_ended, fn ->
          now = DateTime.utc_now()

          board =
            PrWatchView.load_board(focus, Map.put(filters, "state", "ended"), now,
              include_details: false,
              include_ended: true,
              limit: @page_limit,
              cursor: cursor,
              said: said
            )

          groups = if all_ended?, do: board.ended, else: filter_recent_ended(board.ended, now)
          has_more? = board.has_more? and (all_ended? or length(groups) == @page_limit)
          {groups, has_more?, board.next_cursor, true}
        end)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  ## Details drawer (lazy single-PR load_detail/1)

  def handle_event("open_details", %{"id" => id}, socket) do
    prev_id = socket.assigns.selected_id
    group = resolve_detail_group(socket, id)
    next_id = group && group.id

    socket =
      socket
      |> assign(selected_id: next_id, selected_group: group, ctx: nil)
      |> restream_row(prev_id)
      |> restream_row(next_id)

    {:noreply, socket}
  end

  def handle_event("close_details", _params, socket) do
    prev_id = socket.assigns.selected_id

    socket =
      socket
      |> assign(selected_id: nil, selected_group: nil)
      |> restream_row(prev_id)

    {:noreply, socket}
  end

  ## Polling & stop actions

  def handle_event("check_now_all", _params, socket) do
    here = check_here(DomainFocus.wall(socket.assigns[:domain_focus] || :all))
    there = watched_there(socket.assigns[:domain_focus] || :all)
    socket = if here == :queued, do: assign(socket, checking?: true), else: socket

    cond do
      there == [] ->
        {:noreply, said(socket, here)}

      {:all, :check_now} in socket.assigns.asked ->
        {:noreply, socket}

      true ->
        {:noreply,
         socket
         |> update(:asked, &MapSet.put(&1, {:all, :check_now}))
         |> start_async({:asked_all, here}, fn -> check_there(there) end)}
    end
  end

  def handle_event("check_now_watch", %{"id" => id}, socket) do
    case find_watcher(socket, id) do
      {_group, %{remote?: true, instance: instance, remote_id: remote_id}} ->
        {:noreply,
         socket
         |> assign(ctx: nil)
         |> ask_there(id, instance, :check_now, %{"watch_id" => remote_id})}

      _ ->
        now = DateTime.utc_now()
        watch = find_watch(socket, id)
        account = watch && PrWatcher.account(watch.domain)

        case PrWatchView.account_exhausted?(account, now) do
          {true, reset_at} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               "GitHub API budget exhausted for #{account}. Resets at #{Stamp.stamp(reset_at, now)}."
             )}

          false ->
            case PrWatcher.check_now_watch(id) do
              :ok ->
                {:noreply,
                 socket
                 |> assign(checking?: true, ctx: nil)
                 |> put_flash(:info, "Check queued.")}

              {:error, :not_active} ->
                {:noreply,
                 socket
                 |> assign(ctx: nil)
                 |> load()
                 |> put_flash(:error, "That pull request watch is no longer active.")}

              {:error, :no_account} ->
                {:noreply,
                 socket
                 |> assign(ctx: nil)
                 |> put_flash(:error, "No GitHub account is set for that domain.")}

              {:error, reason} ->
                {:noreply,
                 socket
                 |> assign(ctx: nil)
                 |> put_flash(
                   :error,
                   "The check was not queued. " <> Ontic.Reason.words(reason, "A PR check")
                 )}
            end
        end
    end
  end

  def handle_event("stop_pr_watch", %{"id" => id}, socket) do
    case find_watcher(socket, id) do
      {_group, %{remote?: true, instance: instance, remote_id: remote_id}} ->
        {:noreply,
         socket |> assign(ctx: nil) |> ask_there(id, instance, :stop, %{"watch_id" => remote_id})}

      _ ->
        case PrWatcher.stop(id) do
          {:ok, watch} ->
            {:noreply,
             socket
             |> assign(ctx: nil)
             |> put_private(:pr_skip_broadcast, {watch.target_kind, watch.target_ref})
             |> cancel_refresh_timer()
             |> load()
             |> put_flash(:info, "Stopped watching.")}

          {:error, :not_found} ->
            {:noreply,
             socket
             |> assign(ctx: nil)
             |> load()
             |> put_flash(:error, "That pull request watch is already gone.")}

          {:error, reason} ->
            {:noreply,
             socket
             |> assign(ctx: nil)
             |> put_flash(
               :error,
               "Ontic still watches it. " <> Ontic.Reason.words(reason, "Ending a PR watch")
             )}
        end
    end
  end

  ## Watch PR sheet (options loaded lazily ONLY on open_watch_sheet / open_add_watcher)

  def handle_event("open_watch_sheet", _params, socket) do
    {:noreply,
     socket
     |> assign(watch_there: nil, watch_anchor: "#pr-watch-new", wake_sheet: nil, ctx: nil)
     |> watch_here()}
  end

  def handle_event("open_add_watcher", %{"repo" => repo, "number" => number} = params, socket) do
    socket = assign(socket, watch_there: nil, watch_anchor: nil, wake_sheet: nil, ctx: nil)

    case params["machine"] do
      name when name in [nil, ""] ->
        {:noreply, watch_here(socket, default_repo: repo, pr_number: number, locked_pr?: true)}

      name ->
        last =
          case find_watcher(socket, params["ended"]) do
            {_group, watcher} ->
              %{
                target: "#{watcher.target_kind}:#{watcher.target_ref}",
                name: watcher.name,
                mark: watcher.mark,
                kind: watcher.target_kind
              }

            nil ->
              %{}
          end

        pr = %{repo: repo, number: number}
        {:noreply, watch_there(socket, name, Map.put(last, :pr, pr))}
    end
  end

  def handle_event("close_watch_sheet", _params, socket),
    do: {:noreply, assign(socket, watch_sheet: nil)}

  def handle_event("watch_mode", %{"mode" => mode}, socket) when mode in ["link", "repo"] do
    case socket.assigns.watch_sheet do
      %{} = sheet ->
        {:noreply, assign(socket, watch_sheet: WatchPrSheet.switch_mode(sheet, mode))}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event(
        "validate_watch",
        %{"watch" => %{"machine" => "" <> _ = name} = incoming},
        %{assigns: %{watch_sheet: %{locked_pr?: locked?, params: params} = sheet}} = socket
      )
      when name != "" do
    pr = if locked?, do: %{repo: params["repo"], number: params["number"]}
    typed = WatchPrSheet.typed(sheet, incoming)
    {:noreply, watch_there(socket, name, Map.put(typed, :pr, pr))}
  end

  def handle_event("validate_watch", %{"watch" => incoming}, socket) do
    case socket.assigns.watch_sheet do
      %{} = sheet ->
        {:noreply, assign(socket, watch_sheet: validate_here(socket, sheet, incoming))}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("save_watch", %{"watch" => incoming}, socket) do
    case socket.assigns.watch_sheet do
      %{} = sheet ->
        case WatchPrSheet.submit_sheet(sheet, incoming) do
          {:ok, watch, renew?} ->
            verb = if renew?, do: "Renewed watch on", else: "Watching"

            {:noreply,
             socket
             |> assign(watch_sheet: nil, checking?: true)
             |> put_private(:pr_skip_broadcast, {watch.target_kind, watch.target_ref})
             |> cancel_refresh_timer()
             |> load()
             |> put_flash(:info, "#{verb} #{watch.repo_slug} ##{watch.pr_number}.")}

          {:error, next_sheet} ->
            {:noreply, assign(socket, watch_sheet: next_sheet)}
        end

      nil ->
        {:noreply, socket}
    end
  end

  ## Edit wake triggers sheet

  def handle_event("edit_wake_on", %{"id" => id}, socket) do
    case find_watcher(socket, id) do
      {group, watcher} ->
        sheet = %{
          watch_id: watcher.watch_id,
          ref: group.ref,
          target_name: watcher.name,
          target_kind: watcher.target_kind,
          wake_on: watcher.wake_on,
          on: if(watcher[:remote?], do: {watcher.instance, watcher.remote_id}),
          error: nil
        }

        {:noreply, assign(socket, wake_sheet: sheet, watch_sheet: nil, ctx: nil)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("close_wake_sheet", _params, socket),
    do: {:noreply, assign(socket, wake_sheet: nil)}

  def handle_event("validate_wake_on", params, socket) do
    case socket.assigns.wake_sheet do
      %{} = sheet ->
        wake_on =
          if Map.has_key?(params, "wake_on_present"),
            do: Map.get(params, "wake_on", []) |> List.wrap(),
            else: sheet.wake_on

        {:noreply, assign(socket, wake_sheet: %{sheet | wake_on: wake_on, error: nil})}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("restore_wake_defaults", _params, socket) do
    case socket.assigns.wake_sheet do
      %{} = sheet ->
        {:noreply,
         assign(socket,
           wake_sheet: %{sheet | wake_on: PrWatchView.default_wake_on(), error: nil}
         )}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("save_wake_on", params, socket) do
    case socket.assigns.wake_sheet do
      %{on: {instance, remote_id}, watch_id: id} = sheet ->
        wake_on = Map.get(params, "wake_on", []) |> List.wrap()
        body = %{"watch_id" => remote_id, "wake_on" => wake_on}

        {:noreply,
         socket
         |> assign(wake_sheet: %{sheet | wake_on: wake_on, error: nil})
         |> ask_there(id, instance, :wake_on, body)}

      %{watch_id: id} = sheet ->
        wake_on =
          if Map.has_key?(params, "wake_on_present"),
            do: Map.get(params, "wake_on", []) |> List.wrap(),
            else: sheet.wake_on

        case PrWatcher.update_wake_on(id, wake_on) do
          {:ok, watch} ->
            {:noreply,
             socket
             |> assign(wake_sheet: nil)
             |> put_private(:pr_skip_broadcast, {watch.target_kind, watch.target_ref})
             |> cancel_refresh_timer()
             |> load()
             |> put_flash(:info, "Saved wake settings.")}

          {:error, :not_active} ->
            {:noreply,
             socket
             |> assign(
               wake_sheet: %{
                 sheet
                 | wake_on: wake_on,
                   error: "This pull request watch is no longer active."
               }
             )
             |> load()}

          {:error, message} when is_binary(message) ->
            {:noreply, assign(socket, wake_sheet: %{sheet | wake_on: wake_on, error: message})}
        end

      nil ->
        {:noreply, socket}
    end
  end

  ## Row context menu (open -> act -> copy -> danger)

  def handle_event("ctx_open", %{"row" => "pr-row-" <> id} = params, socket) do
    ctx =
      case find_group(socket, id) do
        %{} = group ->
          active_watchers = Enum.filter(group.watchers, &(&1.watch.status == :active))
          single_active = match?([_], active_watchers) && hd(active_watchers)
          primary = group.primary_watcher

          open_items =
            [
              %{
                label: "Open checks and details",
                icon: "hero-list-bullet-mini",
                group: :open,
                on_pick: JS.push("open_details", value: %{id: group.id})
              },
              %{
                label: "Open pull request",
                icon: "hero-arrow-top-right-on-square-mini",
                href: group.href,
                group: :open
              }
            ] ++
              if(primary.path,
                do: [
                  %{
                    label: "Open #{primary.name}",
                    icon: "hero-arrow-right-mini",
                    navigate: primary.path,
                    group: :open
                  }
                ],
                else: []
              )

          act_items =
            cond do
              group[:remote?] and group[:down] ->
                []

              group[:remote?] and active_watchers != [] ->
                check_watch = reachable(active_watchers)

                [
                  %{
                    label: "Check now",
                    icon: "hero-arrow-path-mini",
                    group: :act,
                    on_pick: JS.push("check_now_watch", value: %{id: check_watch.watch_id})
                  }
                ] ++
                  cond do
                    !single_active -> [manage_watchers(group)]
                    single_active.can_edit_wake? -> [edit_triggers(single_active)]
                    true -> []
                  end ++ [add_watcher("Add watcher", group)]

              active_watchers != [] ->
                check_watch = reachable(active_watchers)

                [
                  %{
                    label: "Check now",
                    icon: "hero-arrow-path-mini",
                    group: :act,
                    on_pick: JS.push("check_now_watch", value: %{id: check_watch.watch_id})
                  },
                  if(single_active && PrWatchView.editable?(single_active),
                    do: edit_triggers(single_active),
                    else: manage_watchers(group)
                  ),
                  add_watcher("Add watcher", group)
                ]

              true ->
                [add_watcher("Watch again", group)]
            end

          copy_items = [
            %{
              label: "Copy PR link",
              icon: "hero-document-duplicate-mini",
              copy: group.href,
              group: :copy
            }
          ]

          danger_items =
            if single_active && not (single_active[:down] == true) do
              [
                %{
                  label: "Stop watching",
                  icon: "hero-stop-mini",
                  group: :danger,
                  on_pick: JS.push("stop_pr_watch", value: %{id: single_active.watch_id})
                }
              ]
            else
              []
            end

          row_context(params, group.title, open_items ++ act_items ++ copy_items ++ danger_items)

        nil ->
          nil
      end

    {:noreply, assign(socket, ctx: ctx)}
  end

  def handle_event("ctx_open", _params, socket), do: {:noreply, assign(socket, ctx: nil)}
  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, ctx: nil)}

  ## PubSub updates (150ms leading + trailing coalesce)

  @impl Phoenix.LiveView
  def handle_info({:pr_watch, target}, socket) do
    if socket.private[:pr_skip_broadcast] == target do
      {:noreply, put_private(socket, :pr_skip_broadcast, nil)}
    else
      {:noreply, socket |> assign(checking?: false) |> coalesce_refresh()}
    end
  end

  def handle_info({:pr_watch_polled, _account, _at}, socket) do
    {:noreply, socket |> assign(checking?: false) |> coalesce_refresh()}
  end

  # From the sheet of a linked machine: they picked another one, closed it, or it watches now.
  def handle_info({:watch_pr_machine, "", typed}, %{assigns: %{watch_there: %{}}} = socket) do
    pr = socket.assigns.watch_there[:pr]
    opts = if pr, do: [default_repo: pr.repo, pr_number: pr.number, locked_pr?: true], else: []
    socket = socket |> assign(watch_there: nil) |> watch_here(opts)

    link =
      if pr || typed.draft == "", do: %{}, else: %{"mode" => "link", "pr_url" => typed.draft}

    kept = Map.merge(link, %{"wake_on_present" => "1", "wake_on" => typed.wake_on})
    sheet = validate_here(socket, socket.assigns.watch_sheet, kept)
    {:noreply, assign(socket, watch_sheet: sheet)}
  end

  def handle_info({:watch_pr_machine, name, typed}, %{assigns: %{watch_there: %{}}} = socket) do
    pr = socket.assigns.watch_there[:pr]
    {:noreply, watch_there(socket, name, Map.put(typed, :pr, pr))}
  end

  def handle_info(:watch_pr_closed, socket), do: {:noreply, assign(socket, watch_there: nil)}

  def handle_info({:watch_pr_started, watch, renew?}, %{assigns: %{watch_there: %{}}} = socket) do
    verb = if renew?, do: "Renewed watch on", else: "Watching"

    said =
      "#{verb} #{watch.repo_slug} ##{watch.pr_number} on #{socket.assigns.watch_there.instance}."

    {:noreply, socket |> assign(watch_there: nil) |> load() |> put_flash(:info, said)}
  end

  def handle_info(:fleet_refreshed, socket) do
    {:noreply, coalesce_refresh(socket)}
  end

  def handle_info({:domain_focus_changed, _focus}, socket) do
    socket = cancel_refresh_timer(socket)
    {:noreply, load(socket)}
  end

  def handle_info({:flush_pr_refresh, token}, socket) do
    case socket.private[:pr_refresh_timer] do
      {^token, _timer, true} ->
        {:noreply, socket |> put_private(:pr_refresh_timer, nil) |> load()}

      {^token, _timer, false} ->
        {:noreply, put_private(socket, :pr_refresh_timer, nil)}

      _stale ->
        {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp coalesce_refresh(socket) do
    case socket.private[:pr_refresh_timer] do
      nil ->
        token = make_ref()
        timer = Process.send_after(self(), {:flush_pr_refresh, token}, @coalesce_ms)

        socket
        |> put_private(:pr_refresh_timer, {token, timer, false})
        |> load()

      {token, timer, _dirty?} ->
        put_private(socket, :pr_refresh_timer, {token, timer, true})
    end
  end

  defp cancel_refresh_timer(socket) do
    case socket.private[:pr_refresh_timer] do
      {_token, timer, _dirty?} -> Process.cancel_timer(timer)
      nil -> :ok
    end

    put_private(socket, :pr_refresh_timer, nil)
  end

  ## Helpers

  defp build_group_indices(groups) do
    groups_by_id = Map.new(groups, &{&1.id, &1})

    by_watch_id =
      Enum.reduce(groups, %{}, fn g, acc ->
        acc = Map.put(acc, g.id, g)
        Enum.reduce(g.watchers, acc, fn w, inner -> Map.put(inner, w.watch_id, g) end)
      end)

    {groups_by_id, by_watch_id}
  end

  defp merge_group_indices(existing_groups, existing_by_watch, new_groups) do
    {new_by_id, new_by_watch} = build_group_indices(new_groups)

    {Map.merge(existing_groups || %{}, new_by_id),
     Map.merge(existing_by_watch || %{}, new_by_watch)}
  end

  defp append_band(socket, _stream_name, []), do: socket

  defp append_band(socket, stream_name, groups) do
    Enum.reduce(groups, socket, fn group, acc -> stream_insert(acc, stream_name, group) end)
  end

  defp restream_row(socket, nil), do: socket

  defp restream_row(socket, id) do
    case find_group(socket, id) do
      %{band: band} = group ->
        case Map.get(@band_streams, band) do
          nil -> socket
          stream_name -> stream_insert(socket, stream_name, group)
        end

      _ ->
        socket
    end
  end

  defp resolve_detail_group(socket, id) do
    case find_group(socket, id) do
      %{} = group ->
        PrWatchView.whole(group)

      nil ->
        case PrWatchView.load_detail(id) do
          {:ok, %{group: group}} -> group
          _gone -> nil
        end
    end
  end

  ## What linked machines tell of their pull requests

  defp said(socket),
    do: for({_name, {_mark, said}} <- socket.private.pr_said, watch <- said, into: %{}, do: watch)

  # A machine is asked again when what it watches changed since. One that did not answer is asked
  # again after a while too, as the board loads.
  defp ask_said(socket, seen) do
    %{pr_said: told, pr_unsaid: unsaid, pr_asking: asking} = socket.private
    now = System.monotonic_time(:millisecond)
    waits? = fn name, mark -> match?({^mark, at} when now - at < @ask_again_ms, unsaid[name]) end

    names =
      for {name, mark} <- seen,
          name not in asking,
          not match?({^mark, _said}, told[name]),
          not waits?.(name, mark),
          do: name

    for name <- names,
        reduce: put_private(socket, :pr_asking, MapSet.union(asking, MapSet.new(names))) do
      socket ->
        start_async(socket, {:said, name, seen[name]}, fn -> LinkedPullRequests.read(name) end)
    end
  end

  defp unsaid(socket, name, mark, why) do
    at = {mark, System.monotonic_time(:millisecond)}

    socket
    |> put_private(:pr_unsaid, Map.put(socket.private.pr_unsaid, name, at))
    |> note(name, why)
  end

  defp note(socket, name, nil), do: update(socket, :unsaid, &Map.delete(&1, name))
  defp note(socket, name, why), do: update(socket, :unsaid, &Map.put(&1, name, why))

  defp filter_path(filters) do
    query =
      filters
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> URI.encode_query()

    if query == "", do: "/prs", else: "/prs?" <> query
  end

  defp manage_watchers(group) do
    %{
      label: "Manage watchers",
      icon: "hero-users-mini",
      group: :act,
      on_pick: JS.push("open_details", value: %{id: group.id})
    }
  end

  # On the machine that watches it. A watch that ended there starts with the one it woke.
  defp add_watcher(label, group) do
    at =
      if group[:remote?] do
        ended = if group.band == :ended, do: group.primary_watcher.watch_id
        %{machine: group.instance, ended: ended}
      else
        %{}
      end

    %{
      label: label,
      icon: "hero-plus-mini",
      group: :act,
      on_pick:
        JS.push("open_add_watcher",
          value: Map.merge(at, %{repo: group.repo_slug, number: group.pr_number})
        )
    }
  end

  # Of several machines, one that answers now.
  defp reachable(watchers), do: Enum.find(watchers, hd(watchers), &(&1[:down] != true))

  defp edit_triggers(watcher) do
    %{
      label: "Edit triggers",
      icon: "hero-bell-mini",
      group: :act,
      on_pick: JS.push("edit_wake_on", value: %{id: watcher.watch_id})
    }
  end

  # Queues a check of this machine's watches under `focus`, unless every account it would ask
  # with has used up GitHub's budget.
  defp check_here(focus) do
    now = DateTime.utc_now()
    domains = if focus in [:work, :personal], do: [focus], else: [:work, :personal]

    resets =
      for account <- domains |> Enum.map(&PrWatcher.account/1) |> Enum.uniq(), account != nil do
        case PrWatchView.account_exhausted?(account, now) do
          {true, reset_at} -> reset_at
          _left -> nil
        end
      end

    cond do
      resets != [] and Enum.all?(resets) -> {:exhausted, Stamp.stamp(hd(resets), now)}
      PrWatcher.check_now_all(focus) > 0 -> :queued
      true -> :none
    end
  end

  # Each linked machine that shows active watches under `focus`, with one of them for each
  # domain. A machine reads all of a domain's pull requests at once, so one is enough.
  defp watched_there(focus) do
    watches =
      for group <- Remote.pr_watches(),
          %{status: :active} = watch <- group.watches,
          Remote.in_focus?(watch.domain, focus),
          do: watch

    watches
    |> Enum.uniq_by(&{&1.instance, &1.domain})
    |> Enum.group_by(& &1.instance, & &1.remote_id)
    |> Enum.sort()
  end

  # What went wrong on each machine, nil where the check is queued.
  defp check_there(watched) do
    ask = fn {instance, ids} ->
      Enum.find_value(ids, fn id ->
        case Remote.operate_pr_watch(instance, :check_now, %{"watch_id" => id}) do
          {:ok, _queued} -> nil
          {:error, reason} -> remote_pr_error(instance, reason)
        end
      end)
    end

    watched
    |> Task.async_stream(ask, timeout: :infinity)
    |> Enum.zip_with(watched, fn {:ok, error}, {instance, _ids} -> {instance, error} end)
  end

  defp said(socket, :queued), do: put_flash(socket, :info, "Check queued.")

  defp said(socket, {:exhausted, reset}),
    do: put_flash(socket, :error, "GitHub API budget exhausted. Resets at #{reset}.")

  defp said(socket, :none),
    do: put_flash(socket, :info, "No active pull request watches to check.")

  defp said_all(socket, here, there) do
    queued = for {instance, nil} <- there, do: instance
    errors = for {_instance, error} when error != nil <- there, do: error

    socket =
      case {here, queued} do
        {:queued, []} -> said(socket, :queued)
        {:queued, _} -> put_flash(socket, :info, "Check queued here and on #{listed(queued)}.")
        {_none, []} -> socket
        {_none, _} -> put_flash(socket, :info, "Check queued on #{listed(queued)}.")
      end

    case {here, errors} do
      {{:exhausted, _reset}, _} -> said(socket, here)
      {_here, []} -> socket
      _failed -> put_flash(socket, :error, Enum.join(errors, " "))
    end
  end

  defp listed([one]), do: one
  defp listed(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  # The machine that has the watch does it. The page goes on meanwhile and says that it waits.
  defp ask_there(socket, id, instance, action, body) do
    if {id, action} in socket.assigns.asked do
      socket
    else
      socket
      |> update(:asked, &MapSet.put(&1, {id, action}))
      |> start_async({:asked, id, instance, action}, fn ->
        Remote.operate_pr_watch(instance, action, body)
      end)
    end
  end

  defp answered(socket, _id, instance, :check_now),
    do: put_flash(socket, :info, "Check queued on #{instance}.")

  defp answered(socket, _id, instance, :stop),
    do: socket |> load() |> put_flash(:info, "Stopped watching on #{instance}.")

  defp answered(socket, id, instance, :wake_on) do
    socket = if wakes?(socket, id), do: assign(socket, wake_sheet: nil), else: socket
    socket |> load() |> put_flash(:info, "Saved wake settings on #{instance}.")
  end

  defp not_done(socket, id, :wake_on, error) do
    if wakes?(socket, id),
      do: update(socket, :wake_sheet, &%{&1 | error: error}),
      else: put_flash(socket, :error, error)
  end

  defp not_done(socket, _id, _action, error), do: put_flash(socket, :error, error)

  # They can close the sheet, or open another one, before the machine answers.
  defp wakes?(socket, id), do: match?(%{watch_id: ^id}, socket.assigns.wake_sheet)

  defp remote_pr_error(instance, :offline), do: "#{instance} is out of reach right now."
  defp remote_pr_error(instance, :timeout), do: "#{instance} did not answer in time."

  defp remote_pr_error(instance, :updating),
    do: "#{instance} does not support remote PR actions yet."

  defp remote_pr_error(_instance, :gone), do: "That pull request watch is already gone."
  defp remote_pr_error(_instance, {:refused, msg}) when is_binary(msg), do: msg
  defp remote_pr_error(instance, _reason), do: "Could not reach #{instance}. Try again."

  defp validate_here(socket, sheet, incoming) do
    WatchPrSheet.validate_sheet(sheet, incoming,
      focus: Map.get(socket.assigns, :domain_focus, :all),
      find_existing: &find_existing_active_watch(socket, &1, &2, &3)
    )
  end

  defp watch_here(socket, opts \\ []) do
    focus = Map.get(socket.assigns, :domain_focus, :all)
    repos = WatchPrSheet.load_repos(focus)
    selected_project = socket.assigns.filters["project"]

    default_repo =
      case Enum.find(repos, &(&1.project_slug == selected_project)) do
        %{slug: slug} -> slug
        nil -> ""
      end

    sheet =
      [focus: focus, repos: repos, default_repo: default_repo]
      |> Keyword.merge(opts)
      |> WatchPrSheet.init_sheet()
      |> Map.merge(%{machine: "", machines: watch_machines()})

    assign(socket, watch_sheet: sheet)
  end

  # The sheet of the machine `name`, which says who can wake there.
  defp watch_there(socket, name, linked) do
    linked =
      Map.merge(
        %{
          instance: name,
          machines: watch_machines(),
          target: "",
          name: nil,
          mark: nil,
          kind: nil
        },
        linked
      )

    assign(socket, watch_sheet: nil, watch_there: linked)
  end

  defp watch_machines, do: LinkedAsk.machines("pr_watch_form", "agents", "agents")

  defp find_existing_active_watch(_socket, "", _num, _target), do: nil
  defp find_existing_active_watch(_socket, _repo, nil, _target), do: nil
  defp find_existing_active_watch(_socket, _repo, "", _target), do: nil
  defp find_existing_active_watch(_socket, _repo, _num, ""), do: nil

  defp find_existing_active_watch(socket, repo, num, target_key) do
    with {pr_num, ""} <- Integer.parse(to_string(num)) do
      down = String.downcase(repo)

      in_memory =
        (socket.private[:pr_groups] || %{})
        |> Map.values()
        |> Enum.find_value(fn g ->
          if String.downcase(g.repo_slug) == down and g.pr_number == pr_num do
            case Enum.find(
                   g.watchers,
                   &(&1.target_key == target_key and &1.watch.status == :active)
                 ) do
              %{watch: w} -> w
              nil -> nil
            end
          end
        end)

      in_memory || find_existing_active_watch_in_db(down, pr_num, target_key)
    else
      _ -> nil
    end
  end

  defp find_existing_active_watch_in_db(down_repo, pr_num, target_key) do
    with {kind, ref} <- parse_target_key(target_key) do
      Repo.one(
        from w in Watch,
          where:
            fragment("lower(?)", w.repo_slug) == ^down_repo and w.pr_number == ^pr_num and
              w.target_kind == ^kind and w.target_ref == ^ref and w.status == :active,
          limit: 1
      )
    else
      _ -> nil
    end
  end

  defp parse_target_key("agent:" <> id) when id != "", do: {:agent, id}
  defp parse_target_key("thread:" <> id) when id != "", do: {:thread, id}
  defp parse_target_key("worker:" <> ref) when ref != "", do: {:worker, ref}
  defp parse_target_key(_), do: nil

  defp find_group(socket, id) do
    Map.get(socket.private[:pr_by_watch_id] || %{}, id) ||
      Map.get(socket.private[:pr_groups] || %{}, id) ||
      if(socket.assigns.selected_group && socket.assigns.selected_group.id == id,
        do: socket.assigns.selected_group
      )
  end

  defp find_watch(socket, watch_id) do
    case find_watcher(socket, watch_id) do
      {_group, watcher} -> watcher.watch
      nil -> nil
    end
  end

  defp find_watcher(socket, watch_id) do
    case find_group(socket, watch_id) do
      %{} = group ->
        case Enum.find(group.watchers, &(&1.watch_id == watch_id)) do
          %{} = watcher -> {group, watcher}
          nil -> nil
        end

      nil ->
        nil
    end
  end

  defp loaded(socket) do
    case socket.assigns.page do
      %AsyncResult{ok?: true, result: page} -> page
      _ -> nil
    end
  end

  defp non_empty(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty(_), do: nil

  defp empty?(page, filters),
    do: page.total_unfiltered == 0 and !PrWatchView.filters_active?(filters)

  defp freshness_line(page, checking?, now) do
    f = page.freshness

    cond do
      checking? ->
        "Check queued."

      f.count == 0 ->
        "Watch a pull request here or open one with a worker."

      f.waiting_first? ->
        "Watching #{pr_count_words(f.count)}. Waiting for the first check."

      f.stale? && f.last_checked_at ->
        "Watching #{pr_count_words(f.count)}. Last checked #{Stamp.at(f.last_checked_at, now)}."

      f.last_checked_at ->
        "Watching #{pr_count_words(f.count)}. Checked #{Stamp.at(f.last_checked_at, now)}."

      true ->
        "Watching #{pr_count_words(f.count)}."
    end
  end

  defp pr_count_words(1), do: "1 pull request"
  defp pr_count_words(n), do: "#{n} pull requests"

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    now = DateTime.utc_now()

    page_data =
      case assigns.page do
        %AsyncResult{ok?: true, result: p} -> p
        _ -> nil
      end

    selected_group = assigns.selected_group

    drawer_exhausted =
      if selected_group do
        selected_group.domain |> PrWatcher.account() |> PrWatchView.account_exhausted?(now)
      else
        false
      end

    show_ended_section? =
      page_data != nil and
        ((assigns.filters["state"] == "ended" and page_data.ended_loaded_count > 0) or
           (assigns.filters["state"] == "" and page_data.ended_count > 0))

    assigns =
      assign(assigns,
        now: now,
        asks?: Enum.any?(assigns.asked, &match?({_id, :check_now}, &1)),
        show_domain?: DomainFocus.wall(Map.get(assigns, :domain_focus, :all)) == :all,
        page_data: page_data,
        drawer_exhausted: drawer_exhausted,
        show_ended_section?: show_ended_section?,
        # On the phone the empty list says the line and has the button of the head.
        empty?: page_data != nil and empty?(page_data, assigns.filters)
      )

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page id="prs-page" width={:work}>
        <.page_head title="Pull requests" crumbs={@crumbs}>
          <:description :if={@page_data}>
            <span
              id="prs-freshness"
              class={[
                "inline-flex items-center gap-1.5 tabular-nums",
                (@empty? and !@checking? and !@asks?) && "max-desk:hidden"
              ]}
            >
              <.spinner :if={@checking? or @asks?} />
              <span>
                {if @asks?,
                  do: "Asking for a check.",
                  else: freshness_line(@page_data, @checking?, @now)}
              </span>
            </span>
          </:description>
          <:actions>
            <.page_ask_button id="prs-ask" />
            <.button
              id="prs-check-all"
              type="button"
              intent={:tertiary}
              phx-click="check_now_all"
              phx-disable-with="Checking"
            >
              <.icon name="hero-arrow-path-mini" class="size-4" /> Check now
            </.button>
            <.button
              id="pr-watch-new"
              type="button"
              intent={:primary}
              phx-click="open_watch_sheet"
              class={@empty? && "max-desk:hidden"}
            >
              Watch PR
            </.button>
          </:actions>
        </.page_head>

        <.async_result :let={page} assign={@page}>
          <:loading>
            <p id="prs-loading" class="flex items-center gap-2 px-1 text-body-sm text-graphite">
              <.spinner /> Reading pull requests
            </p>
          </:loading>
          <:failed :let={reason}>
            <.failure id="prs-failed" failure={problem(reason)}>
              Could not read pull requests.
            </.failure>
          </:failed>

          <div
            :if={@filters["target"] != ""}
            id="prs-target-scope"
            class="mb-4 flex flex-wrap items-center justify-between gap-2 rounded-md border border-line bg-raised px-3 py-2 text-meta text-ink-2"
          >
            <span>
              Showing pull requests watched by
              <span class="font-semibold text-ink">
                {page.target_scope_label || @filters["target"]}
              </span>
            </span>
            <.button
              id="prs-clear-target-scope"
              type="button"
              intent={:tertiary}
              size="xs"
              phx-click="clear_filters"
            >
              Show all
            </.button>
          </div>

          <div :if={page.machine_options != []} id="prs-machine-filter" class="mb-3">
            <.segmented
              id="prs-instance-filter"
              label="Machine"
              size="sm"
              wrap
              value={machine_filter_value(@filters["instance"], page.local_instance)}
              name="instance"
              on_pick="filter_instance"
              options={page.machine_options}
            />
          </div>

          <.filter_bar
            id="prs-filters"
            form={to_form(@filters, as: nil)}
            search="Search pull requests"
            source={page.total_unfiltered > 0 or PrWatchView.filters_active?(@filters)}
            clear={JS.push("clear_filters")}
            phx-change="filter"
          >
            <:filter
              :if={page.projects != []}
              field={:project}
              label="Project"
              options={[
                {"Every project", ""}
                | Enum.map(page.projects, &{&1.name, &1.slug})
              ]}
            />
            <:filter
              field={:state}
              label="State"
              options={[
                {"All", ""},
                {"Needs attention", "attention"},
                {"In progress", "in_progress"},
                {"Ready to merge", "ready"},
                {"Drafts", "draft"},
                {"Ended", "ended"}
              ]}
            />
            <:filter
              :if={page.watcher_options != []}
              field={:watcher}
              label="Watching"
              options={[{"Everyone", ""} | page.watcher_options]}
            />
          </.filter_bar>

          <%= cond do %>
            <% empty?(page, @filters) -> %>
              <.empty_state id="prs-empty" icon="hero-code-bracket-square">
                Watch a pull request here or open one with a worker.
                <:action>
                  <.button
                    id="prs-empty-watch"
                    type="button"
                    intent={:secondary}
                    phx-click="open_watch_sheet"
                  >
                    Watch PR
                  </.button>
                </:action>
              </.empty_state>
            <% page.visible_count == 0 && not @show_ended_section? -> %>
              <.empty_state id="prs-filtered-empty" icon="hero-funnel">
                No pull requests match these filters.
                <:action>
                  <.button
                    id="prs-filtered-clear"
                    type="button"
                    intent={:secondary}
                    phx-click="clear_filters"
                  >
                    Clear filters
                  </.button>
                </:action>
              </.empty_state>
            <% true -> %>
              <.row_menus id="prs-menus" rows="li[id^=pr-row-]" class="grid gap-6">
                <.band_section
                  :if={page.band_counts.attention > 0}
                  id="prs-attention"
                  list_id="prs-attention-list"
                  heading="Needs attention"
                  count={page.band_counts.attention}
                  rows={@streams.pr_attention}
                  show_domain={@show_domain?}
                  selected_id={@selected_id}
                />

                <.band_section
                  :if={page.band_counts.in_progress > 0}
                  id="prs-in-progress"
                  list_id="prs-in-progress-list"
                  heading="In progress"
                  count={page.band_counts.in_progress}
                  rows={@streams.pr_in_progress}
                  show_domain={@show_domain?}
                  selected_id={@selected_id}
                />

                <.band_section
                  :if={page.band_counts.ready > 0}
                  id="prs-ready"
                  list_id="prs-ready-list"
                  heading="Ready to merge"
                  count={page.band_counts.ready}
                  rows={@streams.pr_ready}
                  show_domain={@show_domain?}
                  selected_id={@selected_id}
                />

                <.band_section
                  :if={page.band_counts.draft > 0}
                  id="prs-drafts"
                  list_id="prs-drafts-list"
                  heading="Drafts"
                  count={page.band_counts.draft}
                  rows={@streams.pr_draft}
                  show_domain={@show_domain?}
                  selected_id={@selected_id}
                />

                <div :if={page.has_more?} class="flex justify-center">
                  <.button
                    id="prs-load-more"
                    type="button"
                    intent={:secondary}
                    size="sm"
                    disabled={@loading_more?}
                    phx-click="load_more"
                  >
                    <.spinner :if={@loading_more?} />
                    {if @loading_more?, do: "Loading", else: "Load more"}
                  </.button>
                </div>

                <section :if={@show_ended_section?} id="prs-ended" class="grid gap-2">
                  <%= if @filters["state"] == "ended" do %>
                    <h2 class="flex items-center gap-2 text-meta font-semibold text-graphite">
                      Ended
                      <.badge tone={:quiet}>{page.ended_loaded_count}</.badge>
                    </h2>
                    <ul
                      id="prs-ended-list"
                      phx-update="stream"
                      data-rows
                      class="divide-y divide-line border-t border-line"
                    >
                      <.pr_row
                        :for={{dom_id, group} <- @streams.pr_ended}
                        id={dom_id}
                        group={group}
                        surface={:canvas}
                        show_domain={@show_domain?}
                        selected={@selected_id == group.id}
                      />
                    </ul>
                  <% else %>
                    <.button
                      id="prs-ended-toggle"
                      type="button"
                      intent={:tertiary}
                      size="xs"
                      aria-expanded={to_string(@ended_open?)}
                      aria-controls="prs-ended-list"
                      phx-click="toggle_ended"
                      class="group -ml-2 justify-start"
                    >
                      <.icon
                        name="hero-chevron-right-micro"
                        class="size-3.5 text-icon transition-transform duration-(--o-dur-fast) group-aria-expanded:rotate-90"
                      />
                      <span>Ended in the last 7 days</span>
                      <.badge tone={:quiet}>{page.ended_count}</.badge>
                    </.button>

                    <p
                      :if={@ended_open? && @ended_loading? && page.ended_loaded_count == 0}
                      id="prs-ended-loading"
                      class="flex items-center gap-2 px-1 text-body-sm text-graphite"
                    >
                      <.spinner /> Reading ended pull requests
                    </p>

                    <ul
                      :if={@ended_open?}
                      id="prs-ended-list"
                      phx-update="stream"
                      data-rows
                      class="divide-y divide-line border-t border-line"
                    >
                      <.pr_row
                        :for={{dom_id, group} <- @streams.pr_ended}
                        id={dom_id}
                        group={group}
                        surface={:canvas}
                        show_domain={@show_domain?}
                        selected={@selected_id == group.id}
                      />
                    </ul>
                  <% end %>

                  <div :if={@ended_open? && @ended_has_more?} class="flex justify-center pt-1">
                    <.button
                      id="prs-ended-load-more"
                      type="button"
                      intent={:secondary}
                      size="sm"
                      disabled={@ended_loading?}
                      phx-click="load_more_ended"
                    >
                      <.spinner :if={@ended_loading?} />
                      {if @ended_loading?, do: "Loading", else: "Load more ended"}
                    </.button>
                  </div>
                </section>
              </.row_menus>
          <% end %>

          <p
            :for={{name, why} <- Enum.sort(@unsaid)}
            :if={@filters["instance"] in ["", "all", name]}
            id={"prs-unsaid-" <> name}
            role="status"
            class="mt-4 px-1 text-body-sm text-graphite"
          >
            {why}
          </p>

          <LeftOut.left_out
            :if={@filters["instance"] != "local"}
            id="prs-left-out"
            lists={["pr_watches"]}
            left_out={page.left_out}
            instance={if(@filters["instance"] not in ["", "all"], do: @filters["instance"])}
            class="mt-4 px-1"
          />

          <.github_usage_disclosure rate_limits={page.rate_limits} now={@now} />
        </.async_result>
      </.page>

      <.reveal id="prs-reveal" target={@reveal_target} key={@reveal_key} />
      <.row_context id="prs-ctx" ctx={@ctx} />
      <.pr_details_drawer
        :if={@selected_group}
        group={@selected_group}
        now={@now}
        on_add_watcher="open_add_watcher"
        account_exhausted={@drawer_exhausted}
        asked={@asked}
      />
      <.watch_pr_sheet
        :if={@watch_sheet}
        sheet={@watch_sheet}
        anchor={@watch_anchor}
        desk={if(@watch_anchor, do: :popover, else: :dialog)}
      />
      <.live_component
        :if={@watch_there}
        module={WatchPrSheet}
        id={"watch-pr-on-" <> @watch_there.instance}
        show_trigger={false}
        anchor={@watch_anchor}
        desk={if(@watch_anchor, do: :popover, else: :dialog)}
        linked={@watch_there}
      />
      <.wake_on_sheet
        :if={@wake_sheet}
        sheet={@wake_sheet}
        saving?={{@wake_sheet.watch_id, :wake_on} in @asked}
      />
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :list_id, :string, required: true
  attr :heading, :string, required: true
  attr :count, :integer, required: true
  attr :rows, :any, required: true
  attr :show_domain, :boolean, required: true
  attr :selected_id, :string, default: nil

  defp band_section(assigns) do
    ~H"""
    <section id={@id} class="grid gap-2">
      <h2 class="flex items-center gap-2 px-1 text-meta font-semibold text-graphite">
        {@heading}
        <.badge tone={:quiet}>{@count}</.badge>
      </h2>
      <ul
        id={@list_id}
        phx-update="stream"
        data-rows
        class="divide-y divide-line rounded-xl border border-line bg-raised"
      >
        <.pr_row
          :for={{dom_id, group} <- @rows}
          id={dom_id}
          group={group}
          surface={:raised}
          show_domain={@show_domain}
          selected={@selected_id == group.id}
        />
      </ul>
    </section>
    """
  end

  defp machine_filter_value("", _local), do: "all"
  defp machine_filter_value("all", _local), do: "all"
  defp machine_filter_value("local", _local), do: "local"
  defp machine_filter_value(local, local), do: "local"
  defp machine_filter_value(other, _local), do: other

  defp problem(reason) do
    Ontic.Diagnose.failure(
      what: "Reading pull requests",
      error: if(is_binary(reason), do: reason, else: inspect(reason)),
      at: DateTime.utc_now(),
      modules: ["Ontic.PrWatcher", "OnticWeb.PrsLive"],
      page: "/prs"
    )
  end
end
