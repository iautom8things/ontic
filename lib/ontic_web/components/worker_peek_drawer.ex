defmodule OnticWeb.Components.WorkerPeekDrawer do
  @moduledoc """
  Live 360 px worker output peek drawer (`<.sheet desk={:drawer}>`) opened from
  a worker card or Inspector
  `Work` tab without shifting or leaving the PM conversation.

  On open, reads the worker's live ring via `Ontic.Runtime.info/1` and
  subscribes to `Ontic.Runtime.Session.topic(session_id)` while open, streaming
  tool calls (1-line expandable), live prose tail, 5-stop track, inline pending
  holds, `Open full thread`, and `Stop`.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1]

  alias Ontic.{Activity, Diagnose, Runtime}
  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.Fleet.Remote
  alias OnticWeb.{ThreadComponents, ThreadGuard, WorkerComponents}
  alias OnticWeb.Components.ThreadTrustComponents
  alias OnticWeb.ThreadLive.Entries

  @call_limit 10
  @prose_tail_chars 2_400
  @detail_chars 4_000
  @statuses [:running, :completed, :failed, :denied, :waiting, :held]

  ## State lifecycle (called from ThreadLive)

  @doc """
  Opens a peek state map for `ticket_ref` by loading its worker view and
  replaying the live session ring via `Ontic.Runtime.info/1` when running.
  Returns `nil` if no worker exists for `ticket_ref`.
  """
  @spec open(String.t(), keyword()) :: map() | nil
  def open(ticket_ref, opts \\ []) when is_binary(ticket_ref) do
    case ThreadGuard.worker_view_by_ref(ticket_ref) do
      nil ->
        nil

      view ->
        session_id = resolve_session_id(view)
        instance = Keyword.get(opts, :instance)

        {state, calls, prose, stderr, summaries, live_status, turn_at, live_process?} =
          read_live_ring(session_id, view)

        %{
          ref: ticket_ref,
          session_id: session_id,
          instance: instance,
          view: view,
          entries_state: state,
          calls: calls,
          summaries: summaries,
          prose: prose,
          stderr: stderr,
          live_status: live_status,
          turn_at: turn_at,
          live_process?: live_process?
        }
    end
  end

  @doc "Applies one live stamped session event to the open peek drawer state."
  @spec apply_event(map(), map()) :: map()
  def apply_event(%{entries_state: state} = peek, stamped_event) do
    summaries = record_summary(Map.get(peek, :summaries, %{}), stamped_event)
    {next_state, changed} = Entries.step(state, stamped_event)
    calls = extract_calls(next_state, changed, peek.calls, summaries)
    prose = extract_prose(next_state, changed, peek.prose)

    %{
      peek
      | entries_state: next_state,
        calls: calls,
        summaries: summaries,
        prose: prose,
        live_process?: true
    }
  end

  @doc "Updates peek drawer status and refreshes its worker view and pending holds."
  @spec apply_status(map(), atom()) :: map()
  def apply_status(%{ref: ref} = peek, status) do
    view = ThreadGuard.worker_view_by_ref(ref) || peek.view

    %{
      peek
      | view: view,
        live_status: status,
        live_process?: status != :ended
    }
  end

  @doc "Refreshes the worker view and pending holds while preserving streamed ring state."
  @spec refresh(map() | nil) :: map() | nil
  def refresh(nil), do: nil

  def refresh(%{ref: ref} = peek) do
    case ThreadGuard.worker_view_by_ref(ref) do
      nil ->
        peek

      view ->
        next_sid = resolve_session_id(view)

        if next_sid && next_sid != peek.session_id do
          {state, calls, prose, stderr, summaries, live_status, turn_at, live_process?} =
            read_live_ring(next_sid, view)

          %{
            peek
            | session_id: next_sid,
              view: view,
              entries_state: state,
              calls: calls,
              summaries: summaries,
              prose: prose,
              stderr: stderr,
              live_status: live_status,
              turn_at: turn_at,
              live_process?: live_process?
          }
        else
          %{peek | view: view}
        end
    end
  end

  ## A worker of a linked machine

  @doc "What another machine needs to draw `peek` with `linked/2`."
  @spec json(map()) :: map()
  def json(%{view: view} = peek) do
    %{
      "calls" =>
        for call <- peek.calls do
          detail = call_detail_text(call)

          %{
            "id" => to_string(call[:call_id]),
            "at" => call[:started_at],
            "status" => call[:status] || :completed,
            "label" => call_label(call),
            "detail" => detail && String.slice(detail, 0, @detail_chars),
            "took" => call_duration(call)
          }
        end,
      "prose" => peek.prose,
      "stderr" => peek.stderr,
      "error" => view.worker.error,
      "setup_problem" => WorkerComponents.setup_problem(view.worker),
      "since" => view[:turn_start] || peek.turn_at,
      "last" => fallback_last_line(view),
      "live" => peek.live_process?
    }
  end

  @doc """
  The peek of `worker`, a row of `Ontic.Fleet.Remote.workers/1`, with what its machine answered
  (`json/1`): nil until it did, or the words for why it did not, which then stand alone.
  """
  @spec linked(map(), map() | String.t() | nil) :: map()
  def linked(%{instance: instance, ref: ref} = worker, read) do
    told = if is_map(read), do: read, else: %{}
    refused? = is_binary(read)
    state = WorkerComponents.remote_state(worker)
    broke? = state in [:failed, :ended_early]
    acts? = not worker.down and worker[:shared?] != true

    %{
      ref: ref,
      instance: instance,
      linked: %{
        thread: worker.session_id && Remote.thread_path(instance, ref),
        stop?: acts?,
        dismiss?: acts? and worker[:failure] != nil and worker.failure.dismiss?
      },
      failure: broke? && WorkerComponents.remote_failure(worker, state),
      setup_problem: text(told["setup_problem"]),
      note:
        case read do
          nil -> "Asking #{instance}."
          "" <> words -> words
          _told -> nil
        end,
      view: %{
        state: state,
        mark: worker.mark,
        runs_on: worker[:runs_on] || %{harness: worker.harness},
        last: if(!refused?, do: text(told["last"]) || worker.last_action),
        worker: %{
          title: worker.title,
          pr_number: worker[:pr_number],
          stage: worker[:stage],
          started_at: nil,
          error:
            if(!refused?, do: text(told["error"]) || (worker[:failure] && worker.failure.error))
        }
      },
      calls:
        for(%{"label" => "" <> label} = call <- List.wrap(told["calls"]), do: call(call, label)),
      prose: text(told["prose"]),
      stderr: text(told["stderr"]),
      turn_at: time(told["since"]),
      live_process?: told["live"] == true
    }
  end

  defp call(json, label),
    do: %{
      call_id: text(json["id"]),
      started_at: text(json["at"]),
      status: Enum.find(@statuses, :completed, &(to_string(&1) == json["status"])),
      label: label,
      detail: text(json["detail"]),
      took: text(json["took"])
    }

  defp text(value), do: if(is_binary(value) and value != "", do: value)

  defp time(value) do
    with "" <> _ <- value,
         {:ok, at, _offset} <- DateTime.from_iso8601(value),
         do: at,
         else: (_none -> nil)
  end

  ## Drawer component

  @doc """
  360 px overlay drawer (`desk={:drawer}`) showing live worker progress,
  compact 5-stop track, pending holds, 1-line expandable tool calls, live prose
  tail, `Open full thread`, and `Stop`, or `Dismiss` once its turn ended early.
  """
  attr :peek, :map, required: true
  attr :now, :any, default: nil
  attr :close, :any, default: "close_worker_peek"

  def drawer(assigns) do
    peek = assigns.peek
    linked = peek[:linked]
    view = peek.view
    w = view.worker
    now = assigns.now || DateTime.utc_now()
    mark = view[:mark] || Icon.mark_for(w)
    runs = WorkerComponents.worker_runs(view)
    pending_holds = view[:pending_holds] || []
    waiting? = view.state == :waiting or (view[:holds] || []) != [] or pending_holds != []
    failed? = view.state in [:failed, :ended_early, :crashed]
    idle? = view.state == :idle and not waiting?
    live? = view.state in [:queued, :starting, :running, :idle, :waiting] or peek.live_process?
    working? = view.state in [:queued, :starting, :running] or (peek.live_process? and not idle?)
    presence = worker_presence(view.state, waiting?)

    since =
      view[:turn_start] || peek.turn_at || w.started_at ||
        (view[:session] && view[:session].started_at)

    assigns =
      assign(assigns,
        w: w,
        linked: linked,
        thread: if(linked, do: linked.thread, else: "/chat/" <> peek.ref),
        dismiss?: if(linked, do: linked.dismiss?, else: WorkerComponents.dismissable?(view)),
        now: now,
        mark: mark,
        runs: runs,
        pending_holds: pending_holds,
        waiting?: waiting?,
        failed?: failed?,
        idle?: idle?,
        live?: live?,
        presence: presence,
        since: if(view.state != :queued and working? and not waiting?, do: since),
        last_line: fallback_last_line(view)
      )

    ~H"""
    <.sheet
      id="worker-peek-drawer"
      desk={:drawer}
      pad={false}
      detents={[:large]}
      close={@close}
      role="dialog"
      aria-label={"Worker peek: #{@w.title || @peek.ref}"}
    >
      <header class="flex shrink-0 items-start gap-2.5 border-b border-line px-4 py-3">
        <.agent_mark
          id={"worker-peek-mark-" <> @peek.ref}
          mark={@mark}
          size={32}
          presence={@presence}
          harness={@runs.harness}
        />
        <div class="min-w-0 flex-1">
          <h2
            id="worker-peek-title"
            class="line-clamp-2 text-body font-semibold text-ink wrap-anywhere"
          >
            {@w.title || @peek.ref}
          </h2>
          <p class="truncate font-mono text-caption text-graphite">{@peek.ref}</p>
        </div>
        <.icon_button
          id="worker-peek-close"
          label="Close"
          icon="hero-x-mark"
          phx-click={@close}
          data-overlay-close
        />
      </header>

      <div
        id="worker-peek-body"
        class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto px-4 py-3 pb-safe-sheet"
      >
        <%!-- Status, machine and elapsed clock, then where it runs in full --%>
        <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-caption text-graphite">
          <%= cond do %>
            <% @waiting? -> %>
              <.lamp kind="turn" variant={:text}>{Presence.word(:waiting)}</.lamp>
            <% @failed? -> %>
              <.lamp kind="stuck" variant={:text}>{Presence.word(:stuck)}</.lamp>
            <% @idle? or @peek.view.state in [:queued, :starting] -> %>
              <.lamp kind="quiet" variant={:text}>
                {ThreadTrustComponents.worker_word(@peek.view)}
              </.lamp>
            <% @live? -> %>
              <.lamp kind="live" variant={:text}>{Presence.word(:working)}</.lamp>
            <% true -> %>
              <.lamp kind="done" variant={:text}>{done_word(@peek.view.state)}</.lamp>
          <% end %>
          <.instance_tag :if={@peek.instance} name={@peek.instance} />
          <ThreadComponents.clock
            :if={@since}
            id={"worker-peek-clock-" <> @peek.ref}
            since={@since}
            class="ml-auto font-semibold text-live-ink"
          />
        </div>
        <p
          :if={@runs.harness}
          id={"worker-peek-runs-" <> @peek.ref}
          class="-mt-2 text-meta text-graphite"
        >
          <.runs_on {@runs} period />
        </p>

        <%!-- Compact 5-stop worker track --%>
        <WorkerComponents.track
          :if={@w.pr_number}
          id={"worker-peek-track-" <> @peek.ref}
          stage={@w.stage || :started}
          live?={@live?}
          waiting?={@waiting?}
          compact={true}
        />

        <%!-- Inline pending holds unblock strip --%>
        <ThreadTrustComponents.inline_hold_strip
          :if={@pending_holds != []}
          id={"worker-peek-holds-" <> @peek.ref}
          holds={@pending_holds}
          worker_path={"/chat/" <> @peek.ref}
          now={@now}
        />

        <%!-- Failure with Diagnose when broken --%>
        <.failure
          :if={@failed? && @w.error}
          id={"worker-peek-failure-" <> @peek.ref}
          failure={@peek[:failure] || peek_failure(@w)}
        >
          {@w.error}
        </.failure>

        <%!-- What the worktree's setup said went wrong --%>
        <p
          :if={note = @peek[:setup_problem] || WorkerComponents.setup_problem(@w)}
          id={"worker-peek-setup-problem-" <> @peek.ref}
          class="rounded-md bg-well px-3 py-2 text-caption text-graphite"
        >
          {note}
        </p>

        <%!-- Latest tool calls (1-line expandable) --%>
        <section id="worker-peek-calls" class="grid min-w-0 grid-cols-1 gap-2">
          <h3 class="flex items-center gap-2 text-meta font-semibold text-graphite">
            Latest calls
            <.badge :if={@peek.calls != []} tone={:quiet}>{length(@peek.calls)}</.badge>
          </h3>
          <%= if @peek.calls == [] do %>
            <p class="text-caption text-graphite">
              {@peek[:note] || @last_line || "No live calls recorded yet."}
            </p>
          <% else %>
            <ul class="grid min-w-0 grid-cols-1 divide-y divide-line rounded-lg border border-line bg-canvas px-2.5">
              <li
                :for={{key, call} <- keyed_calls(@peek.calls, @peek.ref)}
                :key={key}
                id={"worker-peek-call-row-" <> key}
                class="min-w-0 py-1.5 text-caption"
              >
                <%= if detail = call_detail_text(call) do %>
                  <details
                    id={"worker-peek-call-detail-" <> key}
                    phx-mounted={JS.ignore_attributes("open")}
                    class="group/call min-w-0"
                  >
                    <summary class="flex min-w-0 cursor-pointer list-none items-center gap-1.5 text-ink hover:text-ink [&::-webkit-details-marker]:hidden">
                      <.call_icon status={call[:status] || :completed} />
                      <span class="min-w-0 flex-1 truncate font-medium">
                        {call_label(call)}
                      </span>
                      <span
                        :if={dur = call_duration(call)}
                        class="shrink-0 text-graphite tabular-nums"
                      >
                        {dur}
                      </span>
                      <.icon
                        name="hero-chevron-right-micro"
                        class="size-3.5 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-open/call:rotate-90"
                      />
                    </summary>
                    <div
                      class="mt-1.5 max-h-32 min-w-0 overflow-y-auto rounded-md bg-well px-2 py-1.5 font-mono text-code break-all whitespace-pre-wrap text-ink"
                      phx-no-format
                    >{detail}</div>
                  </details>
                <% else %>
                  <div class="flex min-w-0 items-center gap-1.5 text-ink">
                    <.call_icon status={call[:status] || :completed} />
                    <span class="min-w-0 flex-1 truncate font-medium">
                      {call_label(call)}
                    </span>
                    <span :if={dur = call_duration(call)} class="shrink-0 text-graphite tabular-nums">
                      {dur}
                    </span>
                  </div>
                <% end %>
              </li>
            </ul>
          <% end %>
        </section>

        <%!-- Live prose tail --%>
        <section id="worker-peek-prose" class="grid min-w-0 grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">Live output</h3>
          <%= if is_binary(@peek.prose) and String.trim(@peek.prose) != "" do %>
            <div
              id="worker-peek-prose-text"
              class="max-h-60 min-w-0 overflow-y-auto rounded-lg border border-line bg-canvas px-3 py-2 text-body-sm whitespace-pre-wrap break-words text-ink"
              phx-no-format
            >{@peek.prose}</div>
          <% else %>
            <p id="worker-peek-prose-empty" class="text-caption text-graphite">
              {if @live?,
                do: "Streaming updates appear here as the worker writes.",
                else: "Open the full thread to read earlier replies."}
            </p>
          <% end %>
        </section>

        <%!-- Expandable stderr tail when reported by Runtime.info/1 --%>
        <details
          :if={is_binary(@peek[:stderr]) and String.trim(@peek.stderr) != ""}
          id={"worker-peek-stderr-" <> @peek.ref}
          phx-mounted={JS.ignore_attributes("open")}
          class="min-w-0 text-caption text-graphite"
        >
          <summary class="cursor-pointer font-semibold text-ink-2 hover:text-ink">
            Process output
          </summary>
          <div
            class="mt-1.5 max-h-40 min-w-0 overflow-y-auto rounded-md bg-well px-2.5 py-1.5 font-mono text-code break-all whitespace-pre-wrap text-ink"
            phx-no-format
          >{@peek.stderr}</div>
        </details>
      </div>

      <footer class="flex shrink-0 flex-wrap items-center justify-between gap-2 border-t border-line bg-raised px-4 py-2.5 pb-safe-sheet desk:pb-2.5">
        <.button
          :if={@thread}
          id="worker-peek-open-thread"
          size="sm"
          intent={:secondary}
          navigate={@thread}
        >
          Open full thread
        </.button>
        <.button
          :if={@live? && (!@linked || @linked.stop?)}
          id="worker-peek-stop"
          type="button"
          size="sm"
          intent={:tertiary}
          phx-click={if @linked, do: "remote_stop", else: "stop_delegated_worker"}
          phx-value-instance={@peek.instance}
          phx-value-ticket={@peek.ref}
        >
          Stop
        </.button>
        <.button
          :if={!@live? && @dismiss?}
          id="worker-peek-dismiss"
          type="button"
          size="sm"
          intent={:tertiary}
          phx-click={if @linked, do: "remote_dismiss", else: "dismiss_delegated_worker"}
          phx-value-instance={@peek.instance}
          phx-value-ticket={@peek.ref}
        >
          Dismiss
        </.button>
      </footer>
    </.sheet>
    """
  end

  attr :status, :atom, default: :running

  defp call_icon(%{status: :running} = assigns) do
    ~H"""
    <span class="inline-flex size-3.5 shrink-0 items-center justify-center" aria-hidden="true">
      <span class="o-live-dot size-2 rounded-round bg-live shadow-glow-live" />
    </span>
    """
  end

  defp call_icon(%{status: :completed} = assigns) do
    ~H"""
    <.icon name="hero-check-micro" class="size-3.5 shrink-0 text-live-ink" />
    """
  end

  defp call_icon(%{status: s} = assigns) when s in [:failed, :denied] do
    ~H"""
    <.icon name="hero-x-mark-micro" class="size-3.5 shrink-0 text-stuck-ink" />
    """
  end

  defp call_icon(%{status: s} = assigns) when s in [:waiting, :held] do
    ~H"""
    <span aria-hidden="true" class="inline-block size-2 shrink-0 rotate-45 bg-turn" />
    """
  end

  defp call_icon(assigns) do
    ~H"""
    <span class="inline-flex size-3.5 shrink-0 items-center justify-center" aria-hidden="true">
      <span class="size-2 rounded-round border-[1.5px] border-graphite" />
    </span>
    """
  end

  ## Private helpers

  defp resolve_session_id(%{worker: w} = view) do
    (view[:session] && view.session.id) || w.session_id
  end

  defp read_live_ring(session_id, view) when is_binary(session_id) do
    case Runtime.info(session_id) do
      %{ring: ring} = info when is_list(ring) ->
        replay_ring_info(ring, info)

      {:ok, %{ring: ring} = info} when is_list(ring) ->
        replay_ring_info(ring, info)

      _ ->
        {Entries.new(), [], nil, nil, %{}, view[:session] && view.session.status, nil, false}
    end
  end

  defp read_live_ring(_session_id, view) do
    {Entries.new(), [], nil, nil, %{}, view[:session] && view.session.status, nil, false}
  end

  defp replay_ring_info(ring, info) do
    {state, changed, summaries} =
      Enum.reduce(ring, {Entries.new(), [], %{}}, fn ev, {st, acc, sums} ->
        {next_st, ch} = Entries.step(st, ev)
        {next_st, acc ++ ch, record_summary(sums, ev)}
      end)

    ring_calls = extract_calls(state, changed, [], summaries)

    calls =
      if ring_calls != [], do: ring_calls, else: fallback_recent_calls(info[:recent_calls])

    prose = extract_prose(state, changed, nil)
    stderr = format_stderr(info[:stderr])
    turn_at = info[:current_turn] && info.current_turn[:started_at]
    {state, calls, prose, stderr, summaries, info[:status], turn_at, info[:status] != :ended}
  end

  defp record_summary(summaries, %{event: {kind, %{call_id: id, summary: text}}})
       when kind in [:tool_started, :tool_updated] and is_binary(id) and is_binary(text) do
    case String.trim(text) do
      "" -> summaries
      clean -> Map.put(summaries, id, clean)
    end
  end

  defp record_summary(summaries, _ev), do: summaries

  defp fallback_recent_calls(list) when is_list(list) do
    list
    |> Enum.filter(&is_map/1)
    |> Enum.take(-@call_limit)
    |> Enum.map(&normalize_fallback_call/1)
  end

  defp fallback_recent_calls(_), do: []

  defp normalize_fallback_call(call) do
    described =
      if is_binary(call[:verb]) and is_binary(call[:running]) do
        %{}
      else
        Activity.call(call[:name] || call[:tool], fallback_call_input(call))
      end

    merged =
      described
      |> Map.merge(call)
      |> Map.put_new(:status, :completed)

    verb = non_blank(merged[:verb]) || fallback_verb(merged)
    running = non_blank(merged[:running]) || fallback_running(merged)

    merged
    |> Map.put(:verb, verb)
    |> Map.put(:running, running)
    |> maybe_put_fallback_summary()
  end

  defp fallback_call_input(%{input: %{} = input}), do: input

  defp fallback_call_input(%{args: args} = call) when is_binary(args) do
    case non_blank(args) do
      nil ->
        %{}

      trimmed ->
        case to_string(call[:name] || call[:tool] || "") do
          name when name in ["Bash", "shell", "run_command"] ->
            %{"command" => trimmed}

          name
          when name in [
                 "Read",
                 "Write",
                 "Edit",
                 "MultiEdit",
                 "read_file",
                 "write_file",
                 "edit_file"
               ] ->
            %{"file_path" => trimmed}

          name when name in ["Grep", "grep_search", "Glob", "find_by_name"] ->
            %{"pattern" => trimmed}

          _ ->
            %{"path" => trimmed}
        end
    end
  end

  defp fallback_call_input(_), do: %{}

  defp maybe_put_fallback_summary(call) do
    if blank?(call[:target]) and blank?(call[:summary]) and not blank?(call[:args]) do
      Map.put(call, :summary, String.trim(call[:args]))
    else
      call
    end
  end

  defp fallback_verb(call) do
    case non_blank(call[:name] || call[:tool]) do
      nil -> "Ran tool"
      name -> "Ran #{name}"
    end
  end

  defp fallback_running(call) do
    case non_blank(call[:name] || call[:tool]) do
      nil -> "Running tool"
      name -> "Running #{name}"
    end
  end

  defp non_blank(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      clean -> clean
    end
  end

  defp non_blank(_), do: nil

  defp format_stderr(lines) when is_list(lines) do
    lines
    |> Enum.map(&to_string/1)
    |> Enum.join("\n")
    |> format_stderr()
  end

  defp format_stderr(text) when is_binary(text) do
    trimmed = String.trim(text)
    if trimmed == "", do: nil, else: tail_text(trimmed)
  end

  defp format_stderr(_), do: nil

  defp extract_calls(state, changed, prev_calls, summaries) do
    run =
      Entries.open_run(state) ||
        Enum.find(Enum.reverse(changed), &(&1[:type] == :run)) ||
        (state.last_run_id && Map.get(state.runs, state.last_run_id))

    case run do
      %{calls: _} = r ->
        %{r | calls: number_starts(r.calls)}
        |> Entries.visible_calls()
        |> Enum.take(-@call_limit)
        |> Enum.map(&attach_summary(&1, summaries))

      _ ->
        prev_calls
    end
  end

  # A program can start the same call id twice. Each start gets its number among those that
  # look the same, counted over the whole run, so it keeps it when older calls leave the list.
  defp number_starts(calls) do
    {calls, _seen} =
      Enum.map_reduce(calls, %{}, fn call, seen ->
        start = {to_string(call[:call_id]), call[:started_at]}
        n = Map.get(seen, start, 0) + 1
        {Map.put_new(call, :start_n, n), Map.put(seen, start, n)}
      end)

    calls
  end

  # Each call with a key that is its own on the page and fit for a DOM id. It holds the
  # worker's ref, so a fold opened on one worker does not open on the next.
  defp keyed_calls(calls, ref) do
    for call <- number_starts(calls) do
      parts = [ref, call[:call_id], call[:started_at], call.start_n]
      {Enum.map_join(parts, "__", &id_part/1), call}
    end
  end

  # Every byte but a letter, a digit or a hyphen becomes _ and its two hex digits, so two
  # different values never read the same and none holds the "__" between them.
  defp id_part(%DateTime{} = at), do: at |> DateTime.to_unix(:microsecond) |> id_part()

  defp id_part(value) do
    Regex.replace(~r/[^A-Za-z0-9-]/, to_string(value), fn byte -> "_" <> Base.encode16(byte) end)
  end

  defp attach_summary(%{call_id: id} = call, summaries) do
    case Map.get(summaries, id) do
      nil -> call
      summary -> Map.put_new(call, :summary, summary)
    end
  end

  defp attach_summary(call, _summaries), do: call

  defp extract_prose(state, changed, prev_prose) do
    from_changed =
      changed
      |> Enum.reverse()
      |> Enum.find_value(fn
        %{type: :agent, text: text} when is_binary(text) ->
          trimmed = String.trim(text)
          if trimmed != "", do: tail_text(trimmed)

        _ ->
          nil
      end)

    from_changed || latest_state_prose(state) || prev_prose
  end

  defp latest_state_prose(%{texts: texts}) when is_list(texts) and texts != [] do
    texts
    |> Enum.reverse()
    |> Enum.find_value(fn
      text when is_binary(text) ->
        trimmed = String.trim(text)
        if trimmed != "", do: tail_text(trimmed)

      _ ->
        nil
    end)
  end

  defp latest_state_prose(_), do: nil

  defp tail_text(text) when byte_size(text) <= @prose_tail_chars, do: text

  defp tail_text(text) do
    "…" <> String.slice(text, -@prose_tail_chars, @prose_tail_chars)
  end

  # Another machine sent the words with its call.
  defp call_label(%{label: label}), do: label

  defp call_label(call) do
    mode = if call[:status] == :running, do: :running, else: :done

    words =
      if is_binary(call[:verb]) and (mode != :running or is_binary(call[:running])) do
        Activity.words(call, mode)
      else
        call |> normalize_fallback_call() |> Activity.words(mode)
      end

    if blank?(call[:target]) and is_binary(call[:summary]) and String.trim(call[:summary]) != "" do
      "#{words} #{String.trim(call[:summary])}"
    else
      words
    end
  end

  defp blank?(nil), do: true
  defp blank?(s) when is_binary(s), do: String.trim(s) == ""
  defp blank?(_), do: false

  defp call_detail_text(call) do
    primary =
      non_blank(call[:detail]) || non_blank(call[:command]) || non_blank(call[:file]) ||
        non_blank(call[:args]) || non_blank(call[:summary])

    secondary = non_blank(call[:output]) || non_blank(call[:error])

    [primary, secondary]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> case do
      [] -> nil
      parts -> Enum.join(parts, "\n\n")
    end
  end

  defp call_duration(%{took: took}), do: took

  defp call_duration(%{started_at: %DateTime{} = a, ended_at: %DateTime{} = b}) do
    Activity.duration(max(DateTime.diff(b, a, :millisecond), 0))
  end

  defp call_duration(_), do: nil

  defp worker_presence(_state, true), do: :waiting
  defp worker_presence(:running, _), do: :working
  defp worker_presence(:starting, _), do: :working
  defp worker_presence(:queued, _), do: :idle
  defp worker_presence(:failed, _), do: :stuck
  defp worker_presence(:crashed, _), do: :stuck
  defp worker_presence(:ended_early, _), do: :stuck
  defp worker_presence(:idle, _), do: :idle
  defp worker_presence(_, _), do: :off

  defp done_word(:merged), do: "Merged"
  defp done_word(:stopped), do: "Stopped"
  defp done_word(_), do: "Finished"

  defp fallback_last_line(%{last_action: %{text: t}}) when is_binary(t) and t != "", do: t
  defp fallback_last_line(%{last_action: t}) when is_binary(t) and t != "", do: t
  defp fallback_last_line(%{last: %{text: t}}) when is_binary(t) and t != "", do: t

  defp fallback_last_line(%{last: {verb, detail}}) when is_binary(verb) and is_binary(detail) do
    case String.trim(detail) do
      "" -> verb
      clean -> "#{verb} #{clean}"
    end
  end

  defp fallback_last_line(%{last: t}) when is_binary(t) and t != "", do: t
  defp fallback_last_line(_), do: nil

  defp peek_failure(worker) do
    Diagnose.failure(
      what: "Running worker #{worker.ticket_ref}",
      error: worker.error || "Worker ended early.",
      at: worker.updated_at || DateTime.utc_now(),
      records: [{"worker", worker.id}],
      modules: ["Ontic.Workers", "Ontic.Workers.Server"],
      page: "/chat/" <> worker.ticket_ref
    )
  end
end
