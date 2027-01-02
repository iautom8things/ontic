defmodule OnticWeb.Components.ThreadTrustComponents do
  @moduledoc """
  Shared trust, delegation, guard, commitment ledger, live plan, and health UI
  components across Thread, Inspector, Home, and Project views.

  Every control draws exclusively on Ontic look tokens (`Ontic.Look.Pairs`) and
  shared primitives (`Controls`, `CoreComponents`, `Surfaces`, `ShellComponents`,
  `Marks`, `WorkerComponents`, `ScheduleComponents`).
  """
  use OnticWeb, :html

  import OnticWeb.Components.HoldWords, only: [agent_words: 1, exact_words: 1, line_words: 1]
  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1, not_listed: 1]

  import OnticWeb.ObjectComponents,
    only: [
      approve_intent: 1,
      command_approval: 1,
      deny_intent: 1,
      ref_after: 1,
      who_name: 1
    ]

  alias Ontic.{Diagnose, Holds, Paths, Stamp}
  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.Fleet.Remote
  alias Ontic.Holds.{About, Hold}
  alias OnticWeb.{PrWatchView, ThreadComponents, ThreadGuard, WorkerComponents}
  alias OnticWeb.Components.{PrComponents, ScheduleComponents, WatchPrSheet}

  @doc """
  The line over the message field after Stop, while agents the stopped one started
  still run: which ones, and whether to stop them too. Nothing stops until they press it.
  """
  attr :members, :list, required: true, doc: "`Ontic.Family.below/2`"

  def stop_offer(assigns) do
    ~H"""
    <div
      id="composer-stop-offer"
      role="status"
      class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 px-1 text-meta text-ink-2"
    >
      <span class="min-w-0 flex-1 basis-60 wrap-anywhere">{still_running(@members)}</span>
      <span class="flex shrink-0 items-center gap-2">
        <.button id="stop-started" type="button" size="sm" phx-click="stop_started">
          {if match?([_], @members), do: "Stop it too", else: "Stop them too"}
        </.button>
        <.button
          id="keep-started"
          type="button"
          size="sm"
          intent={:tertiary}
          phx-click="keep_started"
        >
          Keep running
        </.button>
      </span>
    </div>
    """
  end

  defp still_running([one]), do: "An agent it started still runs: #{one.name}."

  defp still_running(members) do
    {shown, more} = Enum.split(members, 3)
    names = Enum.map_join(shown, ", ", & &1.name)
    more = if more != [], do: " and #{length(more)} more"
    "#{agents(length(members))} it started still run: #{names}#{more}."
  end

  @doc "What the page says once `count` agents were stopped and `left` still run."
  @spec stopped_words(term(), non_neg_integer()) :: {:info | :error, String.t()}
  def stopped_words(_count, left) when left > 0,
    do: {:error, "#{agents(left)} did not stop. Try again."}

  def stopped_words(count, _left) when is_integer(count) and count > 0,
    do: {:info, "Stopped #{agents(count)}."}

  def stopped_words(_none, _left), do: {:error, "They had all finished."}

  @doc "How many agents, in words: 1 agent, 3 agents."
  @spec agents(non_neg_integer()) :: String.t()
  def agents(1), do: "1 agent"
  def agents(n), do: "#{n} agents"

  @doc "Only delegated requests for an answer take space above the composer."
  attr :workers, :list, default: []
  attr :hold_workers, :map, default: %{}
  attr :collapsed, :boolean, default: true
  attr :now, :any, default: nil

  def delegations_bar(assigns) do
    now = assigns.now || DateTime.utc_now()
    delegated_holds = ThreadGuard.delegated_holds(assigns.workers)

    hold_workers =
      assigns.workers
      |> ThreadGuard.worker_lookup_map()
      |> Map.merge(assigns.hold_workers || %{})

    assigns =
      assign(assigns,
        now: now,
        delegated_holds: delegated_holds,
        hold_workers: hold_workers,
        show_queue?: not assigns.collapsed,
        command?: Enum.any?(delegated_holds, &match?(%{payload: %{"runs" => "command"}}, &1)),
        asker: asker(delegated_holds, hold_workers)
      )

    ~H"""
    <div
      :if={@delegated_holds != []}
      id="delegations-bar"
      class={[
        "mx-auto mb-2 w-full min-w-0 max-w-(--o-layout-column) rounded-lg border bg-raised px-3 py-2 offline:hidden max-desk:py-0 max-desk:pr-1",
        if(@show_queue?,
          do: "border-line-strong shadow-raise max-desk:pb-2",
          else: "border-line shadow-hairline"
        )
      ]}
    >
      <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-meta">
        <%!-- On the phone the bar is one 44 px row that names who asks for
             what when one hold waits (docs/design/STYLE.md, Phone rows). --%>
        <span id="delegations-bar-summary" class="min-w-0 flex-1 text-ink">
          <span class={@asker && "max-desk:hidden"}>
            {length(@delegated_holds)} waiting on you
          </span>
          <span :if={@asker} class="block truncate desk:hidden">
            <b class="font-semibold">{@asker.who}</b> asks for {@asker.what}
          </span>
        </span>
        <.button
          id="delegations-bar-toggle"
          type="button"
          size="xs"
          intent={:tertiary}
          aria-expanded={to_string(not @collapsed)}
          aria-controls="delegations-queue"
          phx-click="toggle_delegations_queue"
        >
          {if @collapsed, do: "Review", else: "Hide"}
        </.button>
      </div>
      <%!-- Inline Blocked Holds unblock queue --%>
      <div
        :if={@show_queue?}
        id="delegations-queue"
        class={[
          "mt-1.5 divide-y divide-line overflow-y-auto border-t border-line pt-1 max-desk:pr-2",
          if(@command?, do: "max-h-fit-sheet", else: "max-h-72")
        ]}
      >
        <.delegation_hold_row
          :for={hold <- @delegated_holds}
          hold={hold}
          worker={@hold_workers[hold.session_id]}
          now={@now}
        />
      </div>
    </div>
    """
  end

  @doc """
  `delegations_bar/1` of a thread on another machine: what the workers it started ask, from
  that machine's snapshot. Review opens the answer dialog on all of it.
  """
  attr :rows, :list, required: true, doc: "the waiting rows (`Ontic.Fleet.Remote.rows/1`)"

  def linked_delegations(assigns) do
    assigns =
      assign(assigns,
        tokens:
          assigns.rows
          |> Enum.map(&("peer:" <> Remote.key(&1.data.instance, &1.data.thread.slug)))
          |> Enum.uniq(),
        one: match?([_], assigns.rows) && hd(assigns.rows)
      )

    ~H"""
    <div
      :if={@rows != []}
      id="delegations-bar"
      class="mx-auto mb-2 flex w-full min-w-0 max-w-(--o-layout-column) items-center gap-2 rounded-lg border border-line bg-raised px-3 py-2 text-meta shadow-hairline offline:hidden max-desk:py-0 max-desk:pr-1"
    >
      <span id="delegations-bar-summary" class="min-w-0 flex-1 truncate text-ink">
        <span :if={!@one}>{length(@rows)} waiting on you</span>
        <span :if={@one}>
          <b class="font-semibold">{@one.data.thread.name || @one.who[:name]}</b> {@one.title}
        </span>
      </span>
      <.button
        id="delegations-bar-toggle"
        type="button"
        size="xs"
        intent={:tertiary}
        aria-haspopup="dialog"
        phx-click={OnticWeb.QuickAct.open_tokens(@tokens, "delegations-bar-toggle")}
      >
        Review
      </.button>
    </div>
    """
  end

  # Who asks for what, when exactly one delegated hold waits and its worker
  # has a title.
  defp asker([hold], workers) do
    with %{title: title} <- workers[hold.session_id],
         who when is_binary(who) <- non_empty(title) do
      %{who: who, what: hold_row_title(hold)}
    else
      _ -> nil
    end
  end

  defp asker(_holds, _workers), do: nil

  attr :hold, :map, required: true
  attr :worker, :map, default: nil
  attr :now, :any, required: true

  defp delegation_hold_row(assigns) do
    hold = assigns.hold
    title = hold_row_title(hold)
    ref = non_empty(Map.get(hold, :ref))

    assigns =
      assign(assigns,
        title: title,
        ref: ref,
        worker_path: assigns.worker && assigns.worker.path,
        who: assigns.worker && Ontic.Workers.subject(assigns.worker.ref)
      )

    ~H"""
    <div
      id={"delegation-hold-" <> @hold.id}
      class="grid min-w-0 grid-cols-1 gap-1.5 py-2 first:pt-1.5 last:pb-1"
    >
      <div class="flex min-w-0 flex-wrap items-center gap-x-1.5 gap-y-0.5 text-meta">
        <.agent_mark :if={@worker} mark={@worker.mark} size={20} presence={:waiting} />
        <.link
          :if={@worker}
          navigate={@worker.path}
          class="max-w-full truncate font-semibold text-ink hover:underline"
        >
          {@worker.title}
        </.link>
        <span :if={@worker} aria-hidden="true" class="text-graphite">·</span>
        <span class="min-w-0 font-medium text-ink-2 wrap-anywhere">{@title}</span>
        <.ref_after :if={@ref} ref={@ref} />
        <span
          :if={Map.get(@hold, :inserted_at)}
          class="ml-auto shrink-0 text-caption text-graphite tabular-nums"
        >
          {Stamp.at(@hold.inserted_at, @now)}
        </span>
      </div>
      <.hold_row_body id_prefix="delegation-hold" hold={@hold} title={@title} who={@who} />
      <.hold_row_actions
        id_prefix="delegation-hold"
        hold={@hold}
        worker_path={@worker_path}
      />
    </div>
    """
  end

  @doc """
  Shared compact pending-hold strip rendered inside worker cards (inline in PM
  threads, on Project Work, and on /workers) so blocked
  workers can be unblocked in place with one click.
  """
  attr :id, :string, required: true
  attr :holds, :list, default: []
  attr :worker_path, :string, default: nil
  attr :now, :any, default: nil

  def inline_hold_strip(assigns) do
    assigns = assign(assigns, now: assigns.now || DateTime.utc_now())

    ~H"""
    <div
      :if={@holds != []}
      id={@id}
      class="grid min-w-0 grid-cols-1 divide-y divide-line rounded-md border border-line bg-canvas px-3 py-2"
    >
      <div
        :for={hold <- @holds}
        id={"#{@id}-hold-#{hold.id}"}
        class="grid min-w-0 grid-cols-1 gap-1.5 py-2 first:pt-0 last:pb-0"
      >
        <% title = hold_row_title(hold) %>
        <% ref = non_empty(Map.get(hold, :ref)) %>
        <div class="flex min-w-0 flex-wrap items-baseline gap-x-1.5 gap-y-0.5 text-meta">
          <span class="min-w-0 font-semibold text-ink wrap-anywhere">{title}</span>
          <.ref_after :if={ref} ref={ref} />
          <span
            :if={Map.get(hold, :inserted_at)}
            class="ml-auto shrink-0 text-caption text-graphite tabular-nums"
          >
            {Stamp.at(hold.inserted_at, @now)}
          </span>
        </div>
        <.hold_row_body id_prefix={@id} hold={hold} title={title} />
        <.hold_row_actions id_prefix={@id} hold={hold} worker_path={@worker_path} />
      </div>
    </div>
    """
  end

  attr :id_prefix, :string, required: true
  attr :hold, :map, required: true
  attr :title, :string, required: true
  attr :who, :string, default: nil

  defp hold_row_body(%{hold: %{kind: :decision_ask} = hold} = assigns) do
    payload = hold.payload || %{}

    assigns =
      assign(assigns,
        question: About.words(non_empty(payload["question"] || payload[:question]), hold),
        impact: About.words(non_empty(payload["impact"] || payload[:impact]), hold),
        recommendation: non_empty(payload["recommendation"] || payload[:recommendation]),
        options:
          normalize_decision_options(
            payload["options"] || payload[:options] || [],
            Map.get(hold, :instance)
          )
      )

    ~H"""
    <div :if={@question || @impact || @recommendation} class="grid min-w-0 grid-cols-1 gap-1">
      <.agent_words
        :if={@question}
        id={"#{@id_prefix}-question-#{@hold.id}"}
        text={@question}
        from={Map.get(@hold, :instance)}
      />
      <.agent_words
        :if={@impact}
        id={"#{@id_prefix}-impact-#{@hold.id}"}
        text={@impact}
        from={Map.get(@hold, :instance)}
        class="text-meta text-ink-2"
      />
      <p :if={@recommendation} class="text-caption text-graphite wrap-anywhere">
        Recommended choice · <.line_words text={@recommendation} from={Map.get(@hold, :instance)} />
      </p>
      <.act_lines id={"#{@id_prefix}-#{@hold.id}"} options={@options} />
      <.act_refused id={"#{@id_prefix}-#{@hold.id}"} hold={@hold} />
    </div>
    """
  end

  # A command brings its own buttons, so `hold_row_actions/1` draws none for it.
  defp hold_row_body(
         %{hold: %{kind: :routine_proposal, payload: %{"runs" => "command"}}} = assigns
       ) do
    ~H"""
    <.command_approval
      id={"#{@id_prefix}-command-#{@hold.id}"}
      hold={@hold}
      who={@who || "The agent"}
      size="xs"
    />
    """
  end

  defp hold_row_body(%{hold: %{kind: :routine_proposal} = hold} = assigns) do
    payload = hold.payload || %{}
    cron = payload["cron"] || payload[:cron]

    cadence =
      cond do
        is_binary(cron) and cron != "" -> ScheduleComponents.schedule_phrase(cron)
        true -> non_empty(payload["cadence"] || payload[:cadence])
      end

    assigns =
      assign(assigns,
        cadence: cadence,
        prompt: non_empty(payload["prompt"] || payload[:prompt])
      )

    ~H"""
    <div :if={@cadence || @prompt} class="grid min-w-0 grid-cols-1 gap-1">
      <p :if={@cadence} class="text-caption text-graphite">{@cadence}</p>
      <.exact_words
        :if={@prompt}
        id={"#{@id_prefix}-prompt-#{@hold.id}"}
        text={@prompt}
        lines={4}
        characters={300}
        class="text-body-sm text-ink-2"
      />
    </div>
    """
  end

  defp hold_row_body(assigns) do
    hold = assigns.hold
    title = assigns.title
    kind = Map.get(hold, :kind)
    meta = hold_meta(hold, title)
    detail = hold_detail(hold, title)

    cwd_label =
      if kind in [:tool, :ask] do
        payload = hold.payload || %{}

        case non_empty(payload["cwd"]) do
          nil -> nil
          cwd -> "In #{Paths.condense(cwd)}"
        end
      end

    assigns =
      assign(assigns,
        kind: kind,
        meta: meta,
        detail: detail,
        cwd_label: cwd_label
      )

    ~H"""
    <div :if={@meta || @detail} class="grid min-w-0 grid-cols-1 gap-1">
      <p
        :if={@meta && !(@kind in [:tool, :ask] && match?({:code, _}, @detail))}
        class="text-caption text-graphite wrap-anywhere"
      >
        {@meta}
      </p>
      <.exact_words
        :if={match?({:text, _}, @detail)}
        id={"#{@id_prefix}-text-#{@hold.id}"}
        text={elem(@detail, 1)}
        lines={4}
        characters={300}
        class="text-body-sm text-ink-2"
      />
      <.hold_command_preview
        :if={match?({:code, _}, @detail)}
        id={"#{@id_prefix}-full-command-#{@hold.id}"}
        command={elem(@detail, 1)}
        cwd_label={@cwd_label}
        clamp={2}
        full_max_h="max-h-40"
      />
    </div>
    """
  end

  attr :id_prefix, :string, required: true
  attr :hold, :map, required: true
  attr :worker_path, :string, default: nil

  defp hold_row_actions(%{hold: %{kind: :decision_ask} = hold} = assigns) do
    payload = hold.payload || %{}

    options =
      normalize_decision_options(
        payload["options"] || payload[:options] || [],
        Map.get(hold, :instance)
      )

    recommendation = payload["recommendation"] || payload[:recommendation]
    assigns = assign(assigns, options: options, recommendation: recommendation)

    ~H"""
    <div class="flex flex-wrap items-center justify-end gap-1.5 pt-0.5">
      <.button
        :for={{opt, idx} <- Enum.with_index(@options)}
        id={"#{@id_prefix}-opt-#{@hold.id}-#{idx}"}
        type="button"
        size="xs"
        intent={option_intent(@options, @recommendation, opt.label)}
        phx-click="answer_decision_ask"
        phx-value-id={@hold.id}
        phx-value-choice={opt.label}
        disabled={option_off?(opt)}
      >
        {opt.label}
      </.button>
      <.button
        id={"#{@id_prefix}-deny-#{@hold.id}"}
        type="button"
        size="xs"
        intent={:tertiary}
        phx-click="deny_hold"
        phx-value-id={@hold.id}
      >
        Dismiss
      </.button>
    </div>
    """
  end

  defp hold_row_actions(
         %{hold: %{kind: :routine_proposal, payload: %{"runs" => "command"}}} = assigns
       ),
       do: ~H""

  defp hold_row_actions(%{hold: %{kind: :routine_proposal}} = assigns) do
    ~H"""
    <div class="flex flex-wrap items-center justify-end gap-1.5 pt-0.5">
      <.button
        id={"#{@id_prefix}-deny-#{@hold.id}"}
        type="button"
        size="xs"
        intent={:tertiary}
        phx-click="deny_hold"
        phx-value-id={@hold.id}
      >
        Dismiss
      </.button>
      <.button
        id={"#{@id_prefix}-approve-#{@hold.id}"}
        type="button"
        size="xs"
        intent={:secondary}
        phx-click="approve_hold"
        phx-value-id={@hold.id}
      >
        Approve routine
      </.button>
    </div>
    """
  end

  defp hold_row_actions(%{hold: %{kind: :ask} = hold} = assigns) do
    assigns = assign(assigns, offers_session?: offers_session?(hold))

    ~H"""
    <div class="flex flex-wrap items-center justify-end gap-1.5 pt-0.5">
      <.button
        id={"#{@id_prefix}-deny-#{@hold.id}"}
        type="button"
        size="xs"
        intent={deny_intent(@hold)}
        safe
        phx-click="deny_hold"
        phx-value-id={@hold.id}
      >
        Deny
      </.button>
      <.button
        :if={@offers_session?}
        id={"#{@id_prefix}-session-#{@hold.id}"}
        type="button"
        size="xs"
        safe
        phx-click="allow_session_hold"
        phx-value-id={@hold.id}
      >
        Allow for session
      </.button>
      <.button
        id={"#{@id_prefix}-approve-#{@hold.id}"}
        type="button"
        size="xs"
        intent={approve_intent(@hold)}
        safe
        phx-click="approve_hold"
        phx-value-id={@hold.id}
      >
        Allow once
      </.button>
    </div>
    """
  end

  defp hold_row_actions(%{hold: %{kind: kind}} = assigns)
       when kind in [:tool, :cross_domain, :field_change] do
    assigns = assign(assigns, offers_session?: offers_session?(assigns.hold))

    ~H"""
    <div class="flex flex-wrap items-center justify-end gap-1.5 pt-0.5">
      <.button
        id={"#{@id_prefix}-deny-#{@hold.id}"}
        type="button"
        size="xs"
        intent={deny_intent(@hold)}
        safe
        phx-click="deny_hold"
        phx-value-id={@hold.id}
      >
        Deny
      </.button>
      <.button
        :if={@offers_session?}
        id={"#{@id_prefix}-session-#{@hold.id}"}
        type="button"
        size="xs"
        safe
        phx-click="allow_session_hold"
        phx-value-id={@hold.id}
      >
        Allow in this thread
      </.button>
      <.button
        id={"#{@id_prefix}-approve-#{@hold.id}"}
        type="button"
        size="xs"
        intent={approve_intent(@hold)}
        safe
        phx-click="approve_hold"
        phx-value-id={@hold.id}
      >
        {if @offers_session?, do: "Allow once", else: "Approve"}
      </.button>
    </div>
    """
  end

  defp hold_row_actions(%{hold: %{kind: :question}} = assigns) do
    ~H"""
    <div class="flex flex-wrap items-center justify-end gap-1.5 pt-0.5">
      <.button
        id={"#{@id_prefix}-deny-#{@hold.id}"}
        type="button"
        size="xs"
        intent={:tertiary}
        phx-click="deny_hold"
        phx-value-id={@hold.id}
      >
        Dismiss
      </.button>
      <.button
        :if={@worker_path}
        id={"#{@id_prefix}-open-#{@hold.id}"}
        size="xs"
        intent={:secondary}
        navigate={@worker_path}
      >
        Open worker
      </.button>
      <.button
        :if={!@worker_path}
        id={"#{@id_prefix}-home-#{@hold.id}"}
        size="xs"
        intent={:secondary}
        navigate="/"
      >
        Review on Home
      </.button>
    </div>
    """
  end

  defp hold_row_actions(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center justify-end gap-1.5 pt-0.5">
      <.button
        id={"#{@id_prefix}-home-#{@hold.id}"}
        size="xs"
        intent={:secondary}
        navigate="/"
      >
        Review on Home
      </.button>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :command, :string, required: true
  attr :cwd_label, :string, default: nil
  attr :clamp, :integer, default: 2
  attr :full_max_h, :string, default: "max-h-40"

  defp hold_command_preview(assigns) do
    clamp_class = if assigns.clamp == 3, do: "line-clamp-3", else: "line-clamp-2"

    assigns =
      assign(assigns,
        clamp_class: clamp_class,
        expandable?: long_command?(assigns.command)
      )

    ~H"""
    <div class="grid min-w-0 grid-cols-1 gap-1">
      <div
        class={[
          @expandable? && @clamp_class,
          "min-w-0 rounded-md bg-well px-2.5 py-1.5 font-mono text-code break-all whitespace-pre-wrap text-ink"
        ]}
        phx-no-format
      >{@command}</div>
      <p :if={@cwd_label && !@expandable?} class="truncate text-caption text-graphite">
        {@cwd_label}
      </p>
      <details
        :if={@expandable?}
        id={@id}
        phx-mounted={JS.ignore_attributes("open")}
        class="min-w-0 text-caption text-graphite"
      >
        <summary class="cursor-pointer font-semibold text-ink-2 hover:text-ink">
          Full command
        </summary>
        <div
          class={[
            "mt-1 min-w-0 overflow-y-auto rounded-md bg-well px-2.5 py-1.5 font-mono text-code break-all whitespace-pre-wrap text-ink",
            @full_max_h
          ]}
          phx-no-format
        >{@command}</div>
        <p :if={@cwd_label} class="mt-1 truncate text-caption text-graphite">{@cwd_label}</p>
      </details>
    </div>
    """
  end

  defp long_command?(cmd) when is_binary(cmd),
    do: String.length(cmd) > 140 or String.contains?(cmd, "\n")

  defp long_command?(_), do: false

  defp offers_session?(%Hold{kind: :ask, payload: payload}) when is_map(payload) do
    offers = payload["offers"] || payload[:offers] || []
    is_list(offers) and ("allow_session" in offers or :allow_session in offers)
  end

  defp offers_session?(hold), do: Ontic.Holds.thread_server(hold) != nil

  defp hold_row_title(%Hold{kind: :decision_ask} = hold) do
    payload = hold.payload || %{}

    non_empty(payload["topic"] || payload[:topic]) ||
      non_empty(Map.get(hold, :target)) ||
      non_empty(Map.get(hold, :ref)) ||
      "Decision needed"
  end

  defp hold_row_title(%Hold{kind: :routine_proposal} = hold) do
    payload = hold.payload || %{}

    non_empty(payload["name"] || payload[:name]) ||
      non_empty(Map.get(hold, :target)) ||
      non_empty(Map.get(hold, :ref)) ||
      "Proposed routine"
  end

  defp hold_row_title(hold), do: hold_title(hold)

  @doc "A worker in the thread that started it, on Project Work and after a failed launch."
  attr :entry, :map, required: true
  attr :show_peek, :boolean, default: true

  def worker_entry_card(assigns) do
    view = assigns.entry[:worker_view]
    ref = assigns.entry.ticket_ref

    assigns =
      assign(assigns,
        id: "worker-card-" <> ref,
        ref: ref,
        view: view
      )

    ~H"""
    <div id={@entry.id} data-entry="worker_start" class="min-w-0">
      <%= if @view do %>
        <% w = @view.worker %>
        <% mark = @view[:mark] || Icon.mark_for(w) %>
        <% runs = WorkerComponents.worker_runs(@view) %>
        <% live? = @view.state in [:queued, :starting, :running, :idle, :waiting] %>
        <% pending_holds = @view[:pending_holds] || [] %>
        <% waiting? = @view.state == :waiting or (@view[:holds] || []) != [] or pending_holds != [] %>
        <% failed? = @view.state in [:failed, :ended_early, :crashed] %>
        <% presence = worker_presence(@view.state) %>
        <.object_card
          id={@id}
          raised={waiting? or failed?}
          class="min-w-0"
        >
          <:mark>
            <.agent_mark
              mark={mark}
              size={24}
              presence={presence}
              harness={runs.harness}
            />
          </:mark>
          <:title>
            <span class="line-clamp-2 font-semibold wrap-anywhere">
              {w.title || @ref}
            </span>
            <.ref_after ref={@ref} />
          </:title>
          <:lamp>
            <%= cond do %>
              <% waiting? -> %>
                <.lamp kind="turn" variant={:text}>{Presence.word(:waiting)}</.lamp>
              <% failed? -> %>
                <.lamp kind="stuck" variant={:text}>{Presence.word(:stuck)}</.lamp>
              <% @view.state in [:queued, :starting, :idle] -> %>
                <.lamp kind="quiet" variant={:text}>{worker_word(@view)}</.lamp>
              <% live? -> %>
                <.lamp kind="live" variant={:text}>{Presence.word(:working)}</.lamp>
              <% true -> %>
                <.lamp kind="done" variant={:text}>{worker_done_word(@view.state)}</.lamp>
            <% end %>
          </:lamp>
          <:body>
            <p :if={runs.harness} id={@id <> "-runs"} class="text-meta text-graphite">
              <.runs_on {runs} period />
            </p>
            <WorkerComponents.track
              :if={w.pr_number}
              id={@id <> "-track"}
              stage={w.stage || :started}
              live?={live?}
              waiting?={waiting?}
            />
            <.inline_hold_strip
              :if={pending_holds != []}
              id={@id <> "-holds"}
              holds={pending_holds}
              worker_path={"/chat/" <> @ref}
              now={@view[:now]}
            />
            <p :if={last = worker_last_text(@view)} class="truncate text-body-sm text-ink-2">
              {last}
            </p>
            <p :if={w.pr_number} class="text-meta text-graphite tabular-nums">
              PR #{w.pr_number}
              <span
                :if={@view[:pr] && @view.pr.checks_state == :failure}
                class="ml-1 font-semibold text-stuck-ink"
              >
                · Checks failing
              </span>
              <span :if={@view[:pr] && @view.pr.checks_state == :success} class="ml-1 text-live-ink">
                · Checks passed
              </span>
            </p>
            <.failure
              :if={failed? && w.error}
              id={@id <> "-failure"}
              failure={worker_failure(w)}
            >
              {w.error}
            </.failure>
          </:body>
          <:actions id={@id <> "-open"} intent={:secondary} navigate={"/chat/" <> @ref}>
            Open thread
          </:actions>
          <:actions
            :if={@show_peek}
            id={@id <> "-peek"}
            intent={:tertiary}
            phx-click="peek_worker"
            phx-value-ticket={@ref}
          >
            Peek
          </:actions>
          <:actions
            :if={live?}
            id={@id <> "-stop"}
            intent={:tertiary}
            phx-click="stop_delegated_worker"
            phx-value-ticket={@ref}
          >
            Stop
          </:actions>
          <:actions
            :if={WorkerComponents.dismissable?(@view)}
            id={@id <> "-dismiss"}
            intent={:tertiary}
            phx-click="dismiss_delegated_worker"
            phx-value-ticket={@ref}
          >
            Dismiss
          </:actions>
        </.object_card>
      <% else %>
        <.object_card
          id={@id}
          class="min-w-0"
        >
          <:mark><.agent_mark mark={:template} size={24} /></:mark>
          <:title>
            <span class="font-semibold">Started worker</span>
            <.ref_after ref={@ref} />
          </:title>
          <:actions id={@id <> "-open"} intent={:secondary} navigate={"/chat/" <> @ref}>
            Open thread
          </:actions>
        </.object_card>
      <% end %>
    </div>
    """
  end

  @doc """
  A worker's state on its card and in Peek: an idle worker reads
  `WorkerComponents.idle_word/1` (PR open, Merged or Idle), any other
  state its word (`activity_state/1`).
  """
  def worker_word(%{state: :idle} = view), do: WorkerComponents.idle_word(view)
  def worker_word(%{state: state}), do: activity_state(state)

  def activity_state(:queued), do: "Queued"
  def activity_state(:starting), do: "Starting"
  def activity_state(:idle), do: Presence.word(:idle)
  def activity_state(:running), do: Presence.word(:working)
  def activity_state(:waiting), do: Presence.word(:waiting)

  def activity_state(state) when state in [:failed, :ended_early, :crashed],
    do: Presence.word(:stuck)

  def activity_state(state), do: worker_done_word(state)

  defp worker_presence(:running), do: :working
  defp worker_presence(:starting), do: :working
  defp worker_presence(:queued), do: :idle
  defp worker_presence(:waiting), do: :waiting
  defp worker_presence(:failed), do: :stuck
  defp worker_presence(:crashed), do: :stuck
  defp worker_presence(:ended_early), do: :stuck
  defp worker_presence(:idle), do: :idle
  defp worker_presence(_), do: :off

  defp worker_done_word(:merged), do: "Merged"
  defp worker_done_word(:stopped), do: "Stopped"
  defp worker_done_word(_), do: "Finished"

  defp worker_last_text(%{last_action: %{text: text}}) when is_binary(text) and text != "",
    do: text

  defp worker_last_text(%{last_action: text}) when is_binary(text) and text != "", do: text
  defp worker_last_text(%{last: %{text: text}}) when is_binary(text) and text != "", do: text

  defp worker_last_text(%{last: {verb, detail}}) when is_binary(verb) and is_binary(detail) do
    case String.trim(detail) do
      "" -> verb
      clean -> "#{verb} #{clean}"
    end
  end

  defp worker_last_text(%{last: text}) when is_binary(text) and text != "", do: text
  defp worker_last_text(%{state: :queued}), do: "Queued for a worker slot."
  defp worker_last_text(%{state: :starting}), do: "Setting up worktree and session."
  defp worker_last_text(_), do: nil

  defp worker_failure(worker) do
    Diagnose.failure(
      what: "Running worker #{worker.ticket_ref}",
      error: worker.error || "Worker ended early.",
      at: worker.updated_at || DateTime.utc_now(),
      records: [{"worker", worker.id}],
      modules: ["Ontic.Workers", "Ontic.Workers.Server"],
      page: "/chat/" <> worker.ticket_ref
    )
  end

  ## 4. Collapsible Live Plan / Steps Bar (above work_row/1)

  @doc """
  The running turn's plan (ontic.web.threads.req.plan_bar): folded, one line
  with the step the agent is on; open, every step, with the current one in view.
  """
  attr :steps, :list, default: []
  attr :id, :string, default: "plan-bar"

  def plan_bar(assigns) do
    counts = Enum.frequencies_by(assigns.steps, & &1.status)

    assigns =
      assign(assigns,
        total: length(assigns.steps),
        done: Map.get(counts, :done, 0),
        headline: plan_headline(assigns.steps, counts)
      )

    ~H"""
    <div
      :if={@steps != []}
      id={@id}
      class="my-1 rounded-lg border border-line bg-raised px-3 py-1.5 text-body-sm offline:hidden"
    >
      <div class="flex min-w-0 items-center gap-2">
        <.disclosure_button
          id={@id <> "-toggle"}
          controls={@id <> "-list"}
          display="grid"
          class="group -ml-1.5 min-w-0 flex-1 justify-start gap-1.5 text-ink"
        >
          <.icon
            name="hero-chevron-right-micro"
            class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-aria-expanded:rotate-90"
          />
          <span class="min-w-0 flex-1 truncate text-left font-medium">{@headline}</span>
          <span class="shrink-0 text-caption text-graphite tabular-nums">
            {@done}/{@total}
          </span>
        </.disclosure_button>
      </div>
      <ol
        id={@id <> "-list"}
        phx-hook=".PlanSteps"
        class="relative mt-1.5 hidden max-h-72 gap-1 overflow-y-auto overscroll-contain border-t border-line pt-2 pb-1"
      >
        <.plan_step
          :for={{step, idx} <- Enum.with_index(@steps)}
          id={"#{@id}-step-#{idx}"}
          step={step}
        />
      </ol>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".PlanSteps">
        // The step the agent is on comes into view when the list opens and when the agent
        // moves on, and stays where the reader scrolled otherwise.
        export default {
          mounted() {
            this.el.addEventListener("phx:show-start", () => requestAnimationFrame(() => this.show()))
          },
          updated() {
            if (this.at !== this.active()?.id) this.show()
          },
          active() { return this.el.querySelector("[data-status=in_progress]") },
          show() {
            const step = this.active()
            this.at = step?.id
            if (step) this.el.scrollTop = step.offsetTop - (this.el.clientHeight - step.offsetHeight) / 2
          }
        }
      </script>
    </div>
    """
  end

  @doc """
  The step list a finished turn ended with, on top of its Activity
  (ontic.web.threads.req.kept_plan). A step that was open stays open and does not turn.
  """
  attr :steps, :list, required: true
  attr :id, :string, required: true

  def plan_kept(assigns) do
    ~H"""
    <section id={@id} class="grid min-w-0 gap-1">
      <h3 class="text-meta font-semibold text-ink">{plan_end(@steps)}</h3>
      <ol class="grid gap-1">
        <.plan_step
          :for={{step, idx} <- Enum.with_index(@steps)}
          id={"#{@id}-step-#{idx}"}
          step={step}
          over
        />
      </ol>
    </section>
    """
  end

  @doc """
  The list an idle worker's last turn ended with, on its card (ontic.workers.worker_object):
  one line with the turn and how far it got, which opens the steps.
  """
  attr :steps, :list, required: true
  attr :turn, :integer, required: true
  attr :id, :string, required: true
  attr :class, :any, default: nil

  def plan_last(assigns) do
    ~H"""
    <details
      id={@id}
      phx-mounted={JS.ignore_attributes("open")}
      class={["group/plan min-w-0 text-body-sm", @class]}
    >
      <summary class="flex min-h-(--o-control-sm) cursor-pointer list-none items-center gap-1 text-ink-2 hover:text-ink max-desk:min-h-(--o-hit) [&::-webkit-details-marker]:hidden">
        <span class="text-graphite">Turn {@turn} ·</span>
        {plan_end(@steps)}
        <.icon
          name="hero-chevron-down-micro"
          class="size-3.5 transition-transform duration-(--o-dur-fast) group-open/plan:rotate-180"
        />
      </summary>
      <ol class="mt-1 grid gap-1">
        <.plan_step
          :for={{step, idx} <- Enum.with_index(@steps)}
          id={"#{@id}-step-#{idx}"}
          step={step}
          over
        />
      </ol>
    </details>
    """
  end

  @doc ~s(How far a finished turn got: "Plan 4 of 4", or "Stopped at step 3 of 5".)
  @spec plan_end([Ontic.Activity.plan_step()]) :: String.t()
  def plan_end(steps) do
    total = length(steps)

    if Enum.any?(steps, &(&1.status in [:in_progress, :pending])) do
      at =
        Enum.find_index(steps, &(&1.status == :in_progress)) ||
          Enum.find_index(steps, &(&1.status in [:failed, :pending]))

      "Stopped at step #{at + 1} of #{total}"
    else
      "Plan #{Enum.count(steps, &(&1.status == :done))} of #{total}"
    end
  end

  attr :id, :string, required: true
  attr :step, :map, required: true
  attr :over, :boolean, default: false, doc: "its turn is over, so nothing turns"

  defp plan_step(assigns) do
    ~H"""
    <li id={@id} data-status={@step.status} class="flex min-w-0 items-start gap-2 text-meta">
      <span
        :if={@step.status == :in_progress and not @over}
        class="mt-0.5 grid size-4 shrink-0 place-items-center"
      >
        <.spinner size="sm" />
      </span>
      <.icon
        :if={@step.status != :in_progress or @over}
        name={step_icon(@step.status)}
        class={["mt-0.5 size-4 shrink-0", step_icon_tone(@step.status)]}
      />
      <span class={["min-w-0 flex-1 wrap-anywhere", step_text(@step.status)]}>{@step.content}</span>
      <span :if={@step.status in [:failed, :skipped]} class="shrink-0 text-ink-2">
        {if @step.status == :failed, do: "Failed", else: "Skipped"}
      </span>
    </li>
    """
  end

  defp plan_headline(steps, counts) do
    total = length(steps)
    done = Map.get(counts, :done, 0)
    active = Enum.find_index(steps, &(&1.status == :in_progress))

    cond do
      active ->
        "Step #{active + 1} of #{total} · #{Enum.at(steps, active).content}"

      done == total ->
        "Plan complete · #{done} of #{total}"

      counts[:pending] ->
        "#{done} of #{total} steps done"

      true ->
        "#{done} of #{total} done" <> unfinished(counts, :failed) <> unfinished(counts, :skipped)
    end
  end

  defp unfinished(counts, status),
    do: if(n = counts[status], do: ", #{n} #{status}", else: "")

  defp step_icon(:done), do: "hero-check-circle-mini"
  defp step_icon(:failed), do: "hero-x-circle-mini"
  defp step_icon(:skipped), do: "hero-minus-circle-mini"
  defp step_icon(_open), do: "hero-ellipsis-horizontal-circle-mini"

  defp step_icon_tone(:done), do: "text-live-ink"
  defp step_icon_tone(:failed), do: "text-ink"
  defp step_icon_tone(_quiet), do: "text-icon"

  defp step_text(:done), do: "text-graphite line-through"
  defp step_text(:in_progress), do: "font-semibold text-ink"
  defp step_text(:failed), do: "text-ink"
  defp step_text(_quiet), do: "text-ink-2"

  ## 5. Proactive Thread Health Banners (MCP failures + stale agent version)

  @doc """
  Surfaces failing/signed-out MCP servers and stale agent versions directly in
  thread chrome instead of burying them inside Session info.
  """
  attr :mcp, :any, default: nil
  attr :session, :map, default: nil
  attr :running_version, :integer, default: nil
  attr :saved_version, :integer, default: nil
  attr :live, :boolean, default: false
  attr :linked, :boolean, default: false, doc: "whether another machine runs the session"

  def thread_health_banners(assigns) do
    bad_mcp = failing_mcp(assigns.mcp)

    stale? =
      assigns.live and is_integer(assigns.running_version) and is_integer(assigns.saved_version) and
        assigns.running_version != assigns.saved_version

    assigns = assign(assigns, bad_mcp: bad_mcp, stale?: stale?)

    ~H"""
    <div :if={@bad_mcp != [] or @stale?} id="thread-health" class="mb-2 grid gap-2">
      <.failure
        :if={@bad_mcp != []}
        id="thread-mcp-failure"
        failure={if @linked, do: %{}, else: mcp_failure(@bad_mcp, @session)}
        linked={@linked}
        class="rounded-lg border border-line bg-raised px-3 py-2"
      >
        {mcp_error_line(@bad_mcp)}
        <:retry>
          <.button id="thread-mcp-refresh" size="sm" phx-click="refresh_mcp">
            Refresh
          </.button>
        </:retry>
      </.failure>
      <div
        :if={@stale?}
        id="thread-version-banner"
        class="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-line bg-raised px-3 py-2 text-meta"
      >
        <span class="text-ink-2">
          Running version {@running_version}. Version {@saved_version} is saved.
        </span>
        <.button
          id="thread-version-restart"
          size="sm"
          intent={:secondary}
          phx-click="rotate_session"
        >
          Restart for v{@saved_version}
        </.button>
      </div>
    </div>
    """
  end

  defp failing_mcp(%{servers: servers}) when is_list(servers) do
    Enum.filter(servers, fn s ->
      status = s[:status] || s["status"]

      # The agent does not count on a server the program has set up itself.
      s[:own?] != true and
        status in [
          :failed,
          :error,
          :needs_auth,
          :disconnected,
          "failed",
          "error",
          "needs_auth",
          "disconnected"
        ]
    end)
  end

  defp failing_mcp(_), do: []

  defp mcp_error_line([one]) do
    name = one[:name] || one["name"] || "A server"
    "#{name} is not connected. Open Context to sign in or refresh."
  end

  defp mcp_error_line(many) do
    names = Enum.map_join(many, ", ", &(&1[:name] || &1["name"] || "server"))
    "#{length(many)} servers are not connected (#{names})."
  end

  defp mcp_failure(servers, session) do
    names = Enum.map_join(servers, ", ", &(&1[:name] || &1["name"] || "server"))

    Diagnose.failure(
      what: "Connecting MCP servers for this session",
      error: "Disconnected or needs sign-in: #{names}",
      at: DateTime.utc_now(),
      records: if(session, do: [{"session", session.id}], else: []),
      modules: ["Ontic.Mcpd", "Ontic.Runtime.Session"],
      page: if(session, do: "/sessions/#{session.id}", else: "/")
    )
  end

  ## 6. Context Headroom Cue (> 65% context window, with Compact now popover)

  @doc """
  Quiet meter trigger in the composer toolbar once session context exceeds 65%,
  opening a panel popover with breakdown and one-tap Compact now.
  """
  attr :session, :map, default: nil
  attr :live, :boolean, default: false

  def context_headroom(assigns) do
    info = context_usage(assigns.session)
    show? = info != nil and info.percent >= 65

    assigns = assign(assigns, info: info, show?: show?)

    ~H"""
    <div
      :if={@show?}
      id="composer-context-headroom"
      class="flex shrink-0 self-center max-desk:order-1 max-desk:basis-full max-desk:-ml-2.5"
    >
      <button
        id="context-headroom-toggle"
        type="button"
        aria-haspopup="dialog"
        aria-controls="context-headroom-sheet"
        aria-expanded="false"
        aria-label={"Context #{@info.percent}% full. Show details"}
        phx-click={open_sheet("context-headroom-sheet")}
        class="inline-flex min-h-(--o-control-sm) cursor-pointer items-center gap-1.5 rounded-md px-2 text-caption font-semibold text-ink-2 tabular-nums hover:bg-hover hover:text-ink max-desk:min-h-(--o-hit)"
      >
        <span
          id="context-headroom-anchor"
          aria-hidden="true"
          class="pointer-events-none absolute top-0 block size-0"
        >
        </span>
        <span class="w-10">
          <.meter
            id="context-headroom-meter"
            label="Context used"
            value={@info.percent}
            tone={if @info.percent >= 85, do: :stuck, else: :quiet}
          />
        </span>
        <span>{@info.short} · {@info.percent}%</span>
      </button>
      <.sheet
        id="context-headroom-sheet"
        trigger="#context-headroom-toggle"
        anchor="#context-headroom-anchor"
        follow
        width={:panel}
        role="dialog"
        aria-label="Context usage"
      >
        <div class="grid gap-3 text-meta">
          <p class="font-semibold text-ink">Context window</p>
          <dl class="grid grid-cols-rows gap-x-4 gap-y-1.5 tabular-nums">
            <dt class="text-graphite">Used</dt>
            <dd class="text-ink">{@info.short} ({@info.percent}%)</dd>
            <dt class="text-graphite">Limit</dt>
            <dd class="text-ink">{@info.window_short}</dd>
          </dl>
          <div :if={@live} class="flex flex-wrap items-center gap-2">
            <.button
              id="context-compact-now"
              type="button"
              size="sm"
              intent={:secondary}
              phx-click={close_sheet("context-headroom-sheet") |> JS.push("compact_now")}
            >
              Compact now
            </.button>
            <.button
              id="headroom-rotate-session"
              aria-label="Fresh session (keep memory)"
              type="button"
              size="sm"
              intent={:tertiary}
              phx-click={close_sheet("context-headroom-sheet") |> JS.push("rotate_session")}
            >
              Fresh session
            </.button>
          </div>
        </div>
      </.sheet>
    </div>
    """
  end

  @doc "How much of its context window `session` uses, in tokens and percent, or nil before it says so."
  @spec context_usage(map() | nil) :: map() | nil
  def context_usage(%{usage: %{} = usage} = session) do
    used =
      Map.get(usage, "context_tokens") ||
        Map.get(usage, :context_tokens) ||
        Map.get(usage, "input_tokens") ||
        Map.get(usage, :input_tokens)

    window =
      Map.get(usage, "context_window") ||
        Map.get(usage, :context_window) ||
        default_window(Map.get(session, :model))

    if is_integer(used) and used > 0 and is_integer(window) and window > 0 do
      pct = min(round(used * 100 / window), 100)

      %{
        used: used,
        window: window,
        percent: pct,
        short: Ontic.Tokens.short(used),
        window_short: Ontic.Tokens.short(window)
      }
    end
  end

  def context_usage(_), do: nil

  defp default_window(model) when is_binary(model) do
    cond do
      String.contains?(model, "1m") -> 1_000_000
      String.contains?(model, "gpt-5") -> 400_000
      true -> 200_000
    end
  end

  defp default_window(_), do: 200_000

  ## 7. Inspector: Work Tab (Active & Recent Flows, Delegated Workers, Helpers, Councils, Plan, Evidence link)

  attr :started, :integer,
    default: 0,
    doc: "how many workers and flows it started that run or wait"

  attr :helpers, :list, default: []
  attr :councils, :list, default: []
  attr :swarms, :list, default: [], doc: "from `OnticWeb.ThreadLive.Swarm.view/1`"
  attr :plan, :list, default: []
  attr :turns?, :boolean, default: false, doc: "whether a turn of it has something to show"
  slot :turns, doc: "its turns (`ThreadComponents.activity_turns/1`)"
  attr :own_work, :list, default: [], doc: "what the program runs by itself now"
  attr :own_work_href, :any, default: nil

  def inspector_work(assigns) do
    empty? =
      assigns.helpers == [] and assigns.councils == [] and assigns.swarms == [] and
        assigns.plan == [] and assigns.own_work == [] and not assigns.turns?

    assigns = assign(assigns, empty?: empty?)

    ~H"""
    <div
      id="inspector-work"
      class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto px-4 pt-2 pb-safe-sheet"
    >
      <.started_row count={@started} />
      <OnticWeb.SwarmComponents.activity :if={@swarms != []} swarms={@swarms} />
      <OnticWeb.OwnWorkComponents.section
        id="inspector-job"
        items={@own_work}
        href={@own_work_href}
      />
      <.empty_state :if={@empty?} id="no-evidence" icon="hero-cpu-chip">
        No helpers or turn evidence yet.
      </.empty_state>

      <section :if={@plan != []} id="inspector-plan" class="grid min-w-0 grid-cols-1 gap-1.5">
        <h3 class="text-meta font-semibold text-graphite">Current plan</h3>
        <.plan_bar id="inspector-plan-bar" steps={@plan} />
      </section>

      <section :if={@helpers != []} id="inspector-helpers" class="grid min-w-0 grid-cols-1 gap-2">
        <h3 class="flex items-center gap-2 text-meta font-semibold text-graphite">
          Running helpers
          <.badge tone={:quiet}>{length(@helpers)}</.badge>
          <.button
            :if={match?([_, _ | _], @helpers)}
            id="insp-helpers-stop"
            size="xs"
            intent={:tertiary}
            phx-click="stop_helpers"
            class="ml-auto"
          >
            Stop all
          </.button>
        </h3>
        <ul class="grid min-w-0 grid-cols-1 gap-2">
          <li
            :for={helper <- @helpers}
            id={"insp-helper-" <> helper.id}
            class="flex flex-wrap items-center gap-2 rounded-lg border border-line bg-raised px-3 py-2 text-meta"
          >
            <span
              class="o-live-dot size-2 shrink-0 rounded-round bg-live shadow-glow-live"
              aria-hidden="true"
            />
            <span class="min-w-0 flex-1 truncate font-semibold text-ink">{helper.label}</span>
            <.harness_mark harness={helper.harness} />
            <ThreadComponents.clock
              id={"insp-helper-clock-" <> helper.id}
              since={helper.since}
              class="text-caption font-semibold text-live-ink"
            />
            <div class="flex w-full items-center gap-2 pt-1">
              <.button size="xs" intent={:secondary} patch={helper.path}>Open thread</.button>
              <.button
                id={"insp-helper-stop-" <> helper.id}
                size="xs"
                intent={:tertiary}
                phx-click="stop_helper"
                phx-value-id={helper.id}
              >
                Stop
              </.button>
            </div>
          </li>
        </ul>
      </section>

      <.work_councils councils={@councils} />
      {render_slot(@turns)}
    </div>
    """
  end

  attr :councils, :list, required: true, doc: "each with its council_id, topic and href"

  @doc "The councils of a thread in Activity's overview."
  def work_councils(assigns) do
    ~H"""
    <section :if={@councils != []} id="inspector-councils" class="grid min-w-0 grid-cols-1 gap-2">
      <h3 class="flex items-center gap-2 text-meta font-semibold text-graphite">
        Councils
        <.badge tone={:quiet}>{length(@councils)}</.badge>
      </h3>
      <ul class="grid min-w-0 grid-cols-1 gap-2">
        <li
          :for={council <- @councils}
          id={"insp-council-" <> council.council_id}
          class="flex items-center justify-between gap-2 rounded-lg border border-line bg-raised px-3 py-2 text-meta"
        >
          <span class="min-w-0 flex-1 truncate font-semibold text-ink">
            {council[:topic] || "Council"}
          </span>
          <.button size="xs" intent={:secondary} patch={council.href}>
            Open room
          </.button>
        </li>
      </ul>
    </section>
    """
  end

  @doc """
  The workers and flows that this thread started stand in the workbench's Lineage. On the phone
  that is a sheet with no button in the header while nothing waits, so Activity leads there.
  """
  attr :count, :integer, required: true

  def started_row(assigns) do
    ~H"""
    <.button
      :if={@count > 0}
      id="activity-started"
      intent={:secondary}
      class="w-full justify-start! gap-2 desk:hidden"
      phx-click={OnticWeb.ThreadPanel.open(nil)}
    >
      <span class="min-w-0 flex-1 truncate text-left">Workers and flows</span>
      <.badge tone={:quiet}>{@count}</.badge>
      <.icon name="hero-chevron-right-micro" class="size-4 shrink-0 text-icon" />
    </.button>
    """
  end

  ## 8. Inspector: Ledger Tab (Waiting on you, Commitments, Decisions, Guards)

  attr :ledger, :map, required: true
  attr :guard, :map, required: true
  attr :thread, :map, default: nil
  attr :hold_workers, :map, default: %{}
  attr :pr_detail_id, :string, default: nil

  attr :linked, :string,
    default: nil,
    doc: "the machine that runs the thread, when not this one: links go there"

  attr :answers, :map,
    default: %{},
    doc: "how each linked hold is answered from here (`OnticWeb.ThreadLive.Remote`), by its ref"

  attr :now, :any, required: true

  def inspector_ledger(assigns) do
    l =
      assigns.ledger ||
        %{proposals: [], holds: [], hold_workers: %{}, commitments: [], decisions: []}

    # What they just answered over the link leaves the list as here, before that machine is read again.
    l = %{l | holds: Enum.reject(l.holds, &(assigns.answers[&1.ref] == :answered))}
    hold_workers = Map.merge(l[:hold_workers] || %{}, assigns.hold_workers || %{})

    g =
      assigns.guard ||
        %{watches: [], pr_watches_list: [], routines_list: [], total: 0}

    pr_groups =
      PrWatchView.group_for_surface(g.pr_watches_list || [],
        resolve_targets: false,
        now: assigns.now
      )

    pr_groups =
      if assigns.thread,
        do: Enum.map(pr_groups, &watched_by(&1, assigns.thread, assigns.linked)),
        else: pr_groups

    pr_detail =
      if assigns.pr_detail_id do
        Enum.find(pr_groups, fn group ->
          group.id == assigns.pr_detail_id or assigns.pr_detail_id in group.watch_ids
        end)
      end

    target_prs_href =
      case !assigns.linked && ThreadGuard.watch_target(assigns.thread) do
        {:thread, id} -> "/prs?target=thread:" <> id
        {:agent, id} -> "/prs?target=agent:" <> id
        {:worker, ref} -> "/prs?target=worker:" <> ref
        false -> linked_prs_href(assigns.linked, assigns.thread[:watch])
        _ -> "/prs"
      end

    default_watch_target =
      case !assigns.linked && ThreadGuard.watch_target(assigns.thread) do
        {:thread, id} -> "thread:" <> id
        {:agent, id} -> "agent:" <> id
        {:worker, ref} -> "worker:" <> ref
        false -> assigns.thread[:watch] || ""
        _ -> ""
      end

    default_watch_repo =
      case assigns.thread do
        %{project: %{repo_key: repo}} when is_binary(repo) -> repo
        _ -> ""
      end

    other_guards_count = length(g.watches || []) + length(g.routines_list || [])

    {tickets, promises} = Enum.split_with(l.commitments, & &1[:ticket])

    empty? =
      l.proposals == [] and l.holds == [] and l.commitments == [] and l.decisions == [] and
        g.watches == [] and pr_groups == [] and g.routines_list == []

    assigns =
      assign(assigns,
        l: l,
        tickets: tickets,
        promises: promises,
        hold_workers: hold_workers,
        g: g,
        pr_groups: pr_groups,
        pr_detail: pr_detail,
        target_prs_href: target_prs_href,
        default_watch_target: default_watch_target,
        default_watch_repo: default_watch_repo,
        other_guards_count: other_guards_count,
        empty?: empty?
      )

    ~H"""
    <div
      id="inspector-ledger"
      class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-5 overflow-y-auto px-4 pt-2 pb-safe-sheet"
    >
      <%= if @pr_detail do %>
        <PrComponents.check_details_body
          group={@pr_detail}
          now={@now}
          on_back="close_pr_details"
          back_label="Back to Ledger"
          on_check_now="check_now_pr_watch"
          on_edit_wake={nil}
          on_stop="stop_pr_watch"
          page="/prs"
          id_prefix="ledger-pr-detail"
        />
      <% else %>
        <.empty_state :if={@empty?} id="inspector-ledger-empty" icon="hero-clipboard-document-check">
          Nothing open, committed or guarded for this thread.
          <:action :if={@default_watch_target != ""}>
            <.button
              :if={@linked && @default_watch_target != ""}
              id="ledger-pr-watch-new"
              size="sm"
              intent={:secondary}
              aria-haspopup="dialog"
              phx-click="watch_pr"
            >
              Watch PR
            </.button>
            <.live_component
              :if={!@linked}
              module={WatchPrSheet}
              id="ledger-watch-pr-sheet"
              trigger_id="ledger-pr-watch-new"
              trigger_label="Watch PR"
              trigger_size="sm"
              trigger_intent={:secondary}
              desk={:dialog}
              default_repo={@default_watch_repo}
              default_target={@default_watch_target}
              focus={(@thread && @thread.project && @thread.project.domain) || :all}
            />
          </:action>
        </.empty_state>

        <%!-- 1. Waiting on you (Decision asks, Routine proposals, open holds) --%>
        <section
          :if={@l.holds != []}
          id="ledger-waiting"
          class="grid min-w-0 grid-cols-1 gap-2"
        >
          <h3 class="flex items-center gap-2 text-meta font-semibold text-graphite">
            Waiting on you
            <.badge>{length(@l.holds)}</.badge>
          </h3>
          <div :for={hold <- @l.holds} id={"ledger-hold-" <> hold.id} class="min-w-0">
            <.ledger_hold_card
              hold={hold}
              worker={@hold_workers[hold.session_id]}
              who={who_name(@thread)}
              linked={@linked}
              answer={@answers[hold.ref]}
            />
          </div>
        </section>

        <%!-- What the lead's own chat shows of the whole project says so in its heading. --%>
        <section
          :if={@l.proposals != []}
          id="ledger-proposals"
          class="grid min-w-0 grid-cols-1 gap-2"
        >
          <.project_heading label="Proposals" thread={@thread}>
            <.badge>{length(@l.proposals)}</.badge>
          </.project_heading>
          <div :for={prop <- @l.proposals} id={"ledger-proposal-" <> prop.id} class="min-w-0">
            <.object_card id={"ledger-prop-card-" <> prop.id} raised>
              <:title><span class="line-clamp-2 font-semibold">Start {prop.ticket}?</span></:title>
              <:lamp>
                <.lamp kind="turn" variant={:text}>Your call</.lamp>
              </:lamp>
              <:body>
                <p class="text-body-sm text-ink-2 wrap-anywhere">{prop.outcome || prop.title}</p>
              </:body>
              <:actions
                id={"ledger-prop-dismiss-" <> prop.id}
                intent={:tertiary}
                phx-click="pm-dismiss"
                phx-value-id={prop.id}
              >
                Dismiss
              </:actions>
              <:actions
                id={"ledger-prop-accept-" <> prop.id}
                intent={:secondary}
                phx-click="pm-accept"
                phx-value-id={prop.id}
              >
                Accept
              </:actions>
            </.object_card>
          </div>
        </section>

        <%!-- 2. Pull requests (above ordinary watches and routines, below waiting decisions) --%>
        <section
          :if={not @empty? and (@pr_groups != [] or @default_watch_target != "")}
          id="ledger-prs-section"
          class="grid min-w-0 grid-cols-1 gap-2"
        >
          <div class="flex items-center justify-between gap-2">
            <h3 class="flex items-center gap-2 text-meta font-semibold text-graphite">
              Pull requests
              <.badge :if={@pr_groups != []} tone={:quiet}>{length(@pr_groups)}</.badge>
            </h3>
            <.button
              :if={@linked && @default_watch_target != ""}
              id="ledger-pr-watch-new"
              size="xs"
              intent={:tertiary}
              aria-haspopup="dialog"
              phx-click="watch_pr"
            >
              Watch PR
            </.button>
            <.live_component
              :if={!@linked && @default_watch_target != ""}
              module={WatchPrSheet}
              id="ledger-watch-pr-sheet"
              trigger_id="ledger-pr-watch-new"
              trigger_label="Watch PR"
              trigger_size="xs"
              trigger_intent={:tertiary}
              desk={:dialog}
              default_repo={@default_watch_repo}
              default_target={@default_watch_target}
              focus={(@thread && @thread.project && @thread.project.domain) || :all}
            />
          </div>
          <ul
            :if={@pr_groups != []}
            id="ledger-pr-watches"
            class="divide-y divide-line border-t border-line"
          >
            <PrComponents.pr_row
              :for={group <- @pr_groups}
              group={group}
              variant={:compact}
              on_open="open_pr_details"
              on_check_now="check_now_pr_watch"
              id_prefix="ledger-pr"
              page="/prs"
            />
          </ul>
          <div :if={@pr_groups != []} class="-ml-2">
            <.button
              id="ledger-pr-all"
              aria-label="View all pull requests"
              size="xs"
              intent={:tertiary}
              navigate={@target_prs_href}
            >
              View all
            </.button>
          </div>
        </section>

        <%!-- 3. Commitments: the promises made here, then the project's tickets past 15s --%>
        <section
          :if={@promises != []}
          id="ledger-commitments"
          class="grid min-w-0 grid-cols-1 gap-2"
        >
          <h3 class="flex items-center gap-2 text-meta font-semibold text-graphite">
            Commitments
            <.badge tone={:quiet}>{length(@promises)}</.badge>
          </h3>
          <div :for={c <- @promises} id={"ledger-commitment-" <> c.id} class="min-w-0">
            <.commitment_card commitment={c} linked={@linked} />
          </div>
        </section>

        <section :if={@tickets != []} id="ledger-tickets" class="grid min-w-0 grid-cols-1 gap-2">
          <.project_heading label="Tickets" thread={@thread}>
            <.badge tone={:quiet}>{length(@tickets)}</.badge>
          </.project_heading>
          <div :for={c <- @tickets} id={"ledger-commitment-" <> c.id} class="min-w-0">
            <.commitment_card commitment={c} linked={@linked} />
          </div>
        </section>

        <%!-- 4. Decisions needing review --%>
        <section :if={@l.decisions != []} id="ledger-decisions" class="grid min-w-0 grid-cols-1 gap-2">
          <.project_heading label="Decisions to review" thread={@thread}>
            <.badge>{length(@l.decisions)}</.badge>
          </.project_heading>
          <ul class="grid min-w-0 grid-cols-1 gap-2">
            <li
              :for={item <- @l.decisions}
              id={"ledger-decision-" <> decision_key(item)}
              class="grid gap-1 rounded-lg border border-line bg-raised px-3 py-2 text-meta"
            >
              <p class="font-semibold text-ink wrap-anywhere">{decision_title(item)}</p>
              <p :if={sub = decision_detail(item)} class="text-ink-2 wrap-anywhere">{sub}</p>
              <div :if={@thread && @thread.project}>
                <.button
                  size="xs"
                  intent={:tertiary}
                  class="-ml-2"
                  navigate={
                    if @linked,
                      do:
                        Remote.project_path(@linked, @thread.project.slug) <>
                          "?tab=truth&view=attention",
                      else: "/projects/#{@thread.project.slug}?tab=truth&view=attention"
                  }
                >
                  Review decision
                </.button>
              </div>
            </li>
          </ul>
        </section>

        <%!-- 5. Active & paused ordinary watches and routines --%>
        <section
          :if={@g.watches != [] or @g.routines_list != []}
          id="ledger-guards"
          class="grid min-w-0 grid-cols-1 gap-2"
        >
          <h3 class="flex items-center gap-2 text-meta font-semibold text-graphite">
            Guards
            <.badge tone={:quiet}>{@other_guards_count}</.badge>
          </h3>

          <ul :if={@g.watches != []} id="ledger-watches" class="grid gap-2">
            <li
              :for={w <- @g.watches}
              id={"ledger-watch-" <> w.id}
              class="grid gap-1 rounded-lg border border-line bg-raised px-3 py-2 text-meta"
            >
              <div class="flex items-start justify-between gap-2">
                <span class="font-semibold text-ink wrap-anywhere">{w.label}</span>
                <.lamp :if={w.status == :paused || w.held != nil} kind="turn" variant={:text}>
                  {if w.held != nil, do: "Held", else: "Paused"}
                </.lamp>
              </div>
              <p class="text-ink-2">
                {ScheduleComponents.watch_when(w)}<span
                  :if={w.status == :active && w.next_run_at}
                  class="text-caption text-graphite"
                > (<ThreadComponents.clock id={"ledger-w-cd-" <> w.id} until={w.next_run_at} />)</span>
              </p>
              <p :if={w.stop_condition} class="text-graphite wrap-anywhere">
                Until {w.stop_condition}.
              </p>
              <div class="flex flex-wrap items-center gap-2">
                <.button
                  :if={w.status == :paused}
                  id={"ledger-watch-keep-" <> w.id}
                  size="xs"
                  intent={:secondary}
                  phx-click="keep_watch"
                  phx-value-id={w.id}
                >
                  Keep timer
                </.button>
                <.button
                  id={"ledger-watch-stop-" <> w.id}
                  size="xs"
                  intent={:tertiary}
                  class={if(w.status != :paused, do: "-ml-2")}
                  phx-click="stop_watch"
                  phx-value-id={w.id}
                >
                  Stop timer
                </.button>
              </div>
            </li>
          </ul>

          <ul :if={@g.routines_list != []} id="ledger-routines" class="grid gap-2">
            <li
              :for={entry <- @g.routines_list}
              id={"ledger-routine-" <> entry.schedule.id}
              class="grid gap-1 rounded-lg border border-line bg-raised px-3 py-2 text-meta"
            >
              <div class="flex items-start justify-between gap-2">
                <span class="font-semibold text-ink wrap-anywhere">{entry.schedule.name}</span>
                <.lamp :if={!entry.schedule.enabled} kind="quiet" variant={:text}>Paused</.lamp>
              </div>
              <p class="text-ink-2">
                {ScheduleComponents.schedule_phrase(entry.schedule.cron)}
                <span :if={entry.schedule.enabled && entry.schedule.next_run_at}>
                  · Next {Stamp.at(entry.schedule.next_run_at, @now)}
                  <span class="text-caption text-graphite">
                    (<ThreadComponents.clock
                      id={"ledger-r-cd-" <> entry.schedule.id}
                      until={entry.schedule.next_run_at}
                    />)
                  </span>
                </span>
              </p>
              <.failure
                :if={entry.run && entry.run.status == :failed}
                id={"ledger-routine-fail-" <> entry.schedule.id}
                failure={routine_failure(entry.run)}
              >
                {entry.run.error || "Last routine run failed."}
              </.failure>
              <div class="flex flex-wrap items-center gap-2">
                <.button
                  id={"ledger-routine-run-" <> entry.schedule.id}
                  size="xs"
                  intent={:secondary}
                  phx-click="run_routine_now"
                  phx-value-id={entry.schedule.id}
                >
                  Run now
                </.button>
                <.button size="xs" intent={:tertiary} navigate="/schedules">
                  Open schedules
                </.button>
              </div>
            </li>
          </ul>
        </section>
      <% end %>
    </div>
    """
  end

  # That machine's pull requests, and of those the ones it watches for this thread.
  defp linked_prs_href(instance, watch) do
    target = if watch, do: [target: "peer:#{instance}:#{watch}"], else: []
    "/prs?" <> URI.encode_query([instance: instance] ++ target)
  end

  # The thread alone watches what stands in its ledger, so nothing has to be read to name it.
  defp watched_by(group, thread, linked) do
    name = if linked, do: thread.name, else: OnticWeb.ThreadLive.Thread.title(thread)
    watchers = for w <- group.watchers, do: %{w | name: name, mark: thread.mark, available?: true}

    group = %{group | watchers: watchers, primary_watcher: hd(watchers)}
    %{group | flow: PrWatchView.flow(group)}
  end

  attr :worker, :map, default: nil

  defp hold_worker_attribution(assigns) do
    ~H"""
    <div :if={@worker} class="flex min-w-0 items-center gap-1.5 text-meta">
      <.agent_mark mark={@worker.mark} size={20} />
      <.link
        navigate={@worker.path}
        class="min-w-0 truncate font-semibold text-ink hover:underline"
      >
        {@worker.title}
      </.link>
    </div>
    """
  end

  attr :hold, :map, required: true
  attr :worker, :map, default: nil
  attr :who, :string, default: "The agent", doc: "the thread's agent, by name"
  attr :linked, :string, default: nil
  attr :answer, :map, default: nil

  # A linked machine's item is drawn and answered as one of this machine, from what the snapshot
  # sent. Home has those that this machine was not sent whole.
  defp ledger_hold_card(%{linked: "" <> _, answer: %{row: row}} = assigns) do
    hold = row.data.hold

    assigns
    |> assign(
      linked: nil,
      hold: %{hold | id: assigns.hold.id},
      ref: OnticWeb.ObjectComponents.hold_ref(hold, assigns.linked),
      remote: %{
        id: row.id,
        instance: assigns.linked,
        thread: Remote.in_place(row).data[:thread]
      }
    )
    |> ledger_hold_card()
  end

  defp ledger_hold_card(%{linked: "" <> _} = assigns) do
    hold = assigns.hold
    title = if hold.kind in [:decision_ask, :routine_proposal], do: hold_row_title(hold)
    title = title || hold_title(hold)

    assigns =
      assign(assigns,
        title: title,
        ref: OnticWeb.ObjectComponents.hold_ref(hold, assigns.linked),
        meta: hold_meta(hold, title),
        question: non_empty(hold.payload["question"] || hold.payload["prompt"]),
        detail: hold_detail(hold, title)
      )

    ~H"""
    <.object_card
      id={"ledger-hold-card-" <> @hold.id}
      raised
      class="w-full max-w-full min-w-0"
      data-status={@hold.status}
    >
      <:title>
        <div class="flex flex-wrap items-baseline gap-x-1.5 gap-y-0.5">
          <span class="line-clamp-2 font-semibold wrap-anywhere">{@title}</span>
          <.ref_after :if={@ref} ref={@ref} />
        </div>
      </:title>
      <:lamp>
        <.lamp kind="turn" variant={:text}>Your call</.lamp>
      </:lamp>
      <:body :if={@worker || @meta || @question || @detail}>
        <.hold_worker_attribution worker={@worker} />
        <p :if={@meta} class="text-meta text-graphite wrap-anywhere">{@meta}</p>
        <.exact_words
          :if={@question}
          id={"ledger-hold-question-" <> @hold.id}
          text={@question}
          class="text-body-sm text-ink-2"
        />
        <.exact_words
          :if={match?({:text, _}, @detail)}
          id={"ledger-hold-text-" <> @hold.id}
          text={elem(@detail, 1)}
          class="text-body-sm text-ink-2"
        />
        <.hold_command_preview
          :if={match?({:code, _}, @detail)}
          id={"ledger-hold-full-command-" <> @hold.id}
          command={elem(@detail, 1)}
          clamp={3}
          full_max_h="max-h-48"
        />
      </:body>
      <:actions
        id={"ledger-hold-home-" <> @hold.id}
        intent={:tertiary}
        navigate="/"
      >
        Review on Home
      </:actions>
    </.object_card>
    """
  end

  defp ledger_hold_card(%{hold: %{kind: :decision_ask} = hold} = assigns) do
    payload = hold.payload || %{}

    options =
      normalize_decision_options(
        payload["options"] || payload[:options] || [],
        Map.get(hold, :instance)
      )

    assigns =
      assign(assigns,
        topic:
          non_empty(payload["topic"] || payload[:topic]) ||
            non_empty(Map.get(hold, :target)) ||
            non_empty(Map.get(hold, :ref)) ||
            "Decision needed",
        ref: card_ref(assigns),
        question: About.words(non_empty(payload["question"] || payload[:question]), hold),
        impact: About.words(non_empty(payload["impact"] || payload[:impact]), hold),
        recommendation: non_empty(payload["recommendation"] || payload[:recommendation]),
        options: options
      )

    ~H"""
    <.object_card
      id={"ledger-decision-ask-" <> @hold.id}
      raised
      class="w-full max-w-full min-w-0"
      data-pill={"Decide #{@topic}"}
      data-status="pending"
      data-own-words
    >
      <:title>
        <div class="flex flex-wrap items-baseline gap-x-1.5 gap-y-0.5">
          <span class="font-semibold wrap-anywhere">{@topic}</span>
          <.ref_after :if={@ref} ref={@ref} />
        </div>
      </:title>
      <:lamp>
        <.lamp kind="turn" variant={:text}>Decision</.lamp>
      </:lamp>
      <:body>
        <.hold_worker_attribution worker={@worker} />
        <.agent_words
          :if={@question}
          id={"ledger-decision-ask-#{@hold.id}-question"}
          text={@question}
          from={Map.get(@hold, :instance)}
        />
        <OnticWeb.ObjectComponents.about_tiles
          id={"ledger-decision-ask-" <> @hold.id}
          hold={@hold}
          remote={@answer && @remote.id}
          instance={@answer && @remote.instance}
          down={off?(@answer)}
        />
        <.agent_words
          :if={@impact}
          id={"ledger-decision-ask-#{@hold.id}-impact"}
          text={@impact}
          from={Map.get(@hold, :instance)}
          class="text-meta text-ink-2"
        />
        <p :if={@recommendation} class="text-meta text-graphite wrap-anywhere">
          Recommended choice · <.line_words text={@recommendation} from={Map.get(@hold, :instance)} />
        </p>
        <.act_lines id={"ledger-dec-" <> @hold.id} options={@options} />
        <.act_refused id={"ledger-dec-" <> @hold.id} hold={@hold} />
        <OnticWeb.Components.OwnWords.own_words
          id={"ledger-dec-" <> @hold.id}
          hold={@hold}
          remote={@answer && @remote.id}
          thread={@answer && @remote.thread}
        />
        <.answer_note answer={@answer} id={@hold.id} />
        <div :if={@options != []} class="mt-1 flex flex-wrap gap-2">
          <.button
            id={"ledger-dec-send-" <> @hold.id}
            size="sm"
            {choose(assigns, "")}
            disabled={off?(@answer)}
            data-send-words
          >
            Send as my answer
          </.button>
          <.button
            :for={{opt, idx} <- Enum.with_index(@options)}
            id={"ledger-dec-opt-#{@hold.id}-#{idx}"}
            size="sm"
            intent={option_intent(@options, @recommendation, opt.label)}
            {choose(assigns, opt.label)}
            disabled={off?(@answer) or option_off?(opt)}
          >
            {opt.label}
          </.button>
        </div>
      </:body>
      <:actions
        id={"ledger-dec-deny-" <> @hold.id}
        intent={:tertiary}
        {tap(assigns, "deny_hold", "dismiss")}
      >
        Dismiss
      </:actions>
    </.object_card>
    """
  end

  defp ledger_hold_card(%{hold: %{kind: :routine_proposal} = hold} = assigns) do
    payload = hold.payload || %{}
    cron = payload["cron"] || payload[:cron]

    cadence =
      cond do
        is_binary(cron) and cron != "" -> ScheduleComponents.schedule_phrase(cron)
        true -> non_empty(payload["cadence"] || payload[:cadence])
      end

    assigns =
      assign(assigns,
        name:
          non_empty(payload["name"] || payload[:name]) ||
            non_empty(Map.get(hold, :target)) ||
            non_empty(Map.get(hold, :ref)) ||
            "Proposed routine",
        ref: card_ref(assigns),
        command?: payload["runs"] == "command",
        proposer:
          if(assigns.worker, do: Ontic.Workers.subject(assigns.worker.ref), else: assigns.who),
        cadence: cadence,
        prompt: non_empty(payload["prompt"] || payload[:prompt])
      )

    ~H"""
    <.object_card
      id={"ledger-routine-prop-" <> @hold.id}
      raised
      class="w-full max-w-full min-w-0"
      data-pill={"Approve #{@name}"}
      data-status="pending"
      data-own-words
    >
      <:title>
        <div class="flex flex-wrap items-baseline gap-x-1.5 gap-y-0.5">
          <span class="font-semibold wrap-anywhere">{@name}</span>
          <.ref_after :if={@ref} ref={@ref} />
        </div>
      </:title>
      <:lamp>
        <.lamp kind="turn" variant={:text}>Routine</.lamp>
      </:lamp>
      <:body>
        <.hold_worker_attribution worker={@worker} />
        <.command_approval
          :if={@command?}
          id={"ledger-command-" <> @hold.id}
          hold={@hold}
          who={@proposer}
          row={@answer && @remote.id}
          remote={@answer && @remote.id}
          thread={@answer && @remote.thread}
          down={off?(@answer)}
        />
        <p :if={@cadence && !@command?} class="text-meta text-graphite">{@cadence}</p>
        <.exact_words
          :if={@prompt}
          id={"ledger-routine-prompt-" <> @hold.id}
          text={@prompt}
          class="text-body-sm text-ink-2"
        />
        <OnticWeb.Components.OwnWords.own_words
          :if={!@command?}
          id={"ledger-rp-" <> @hold.id}
          hold={@hold}
          remote={@answer && @remote.id}
          thread={@answer && @remote.thread}
          note_only?
        />
        <.answer_note answer={@answer} id={@hold.id} />
      </:body>
      <:actions
        :if={!@command?}
        id={"ledger-rp-deny-" <> @hold.id}
        intent={:tertiary}
        {tap(assigns, "deny_hold", "deny")}
      >
        Dismiss
      </:actions>
      <:actions
        :if={!@command?}
        id={"ledger-rp-approve-" <> @hold.id}
        intent={:secondary}
        {tap(assigns, "approve_hold", "approve")}
      >
        Approve routine
      </:actions>
    </.object_card>
    """
  end

  defp ledger_hold_card(assigns) do
    hold = assigns.hold
    kind = Map.get(hold, :kind)
    title = hold_title(hold)
    meta = hold_meta(hold, title)
    detail = hold_detail(hold, title)

    direct_approve? = kind in [:cross_domain, :tool, :ask, :field_change]
    question_dismiss? = kind == :question
    review_on_home? = not direct_approve?
    offers_session? = offers_session?(hold)

    assigns =
      assign(assigns,
        kind: kind,
        title: title,
        ref: card_ref(assigns),
        meta: meta,
        detail: detail,
        direct_approve?: direct_approve?,
        question_dismiss?: question_dismiss?,
        review_on_home?: review_on_home?,
        offers_session?: offers_session?
      )

    ~H"""
    <.object_card
      id={"ledger-hold-card-" <> @hold.id}
      raised
      class="w-full max-w-full min-w-0"
      data-status={Map.get(@hold, :status, :pending)}
      data-own-words
    >
      <:title>
        <div class="flex flex-wrap items-baseline gap-x-1.5 gap-y-0.5">
          <span class="line-clamp-2 font-semibold wrap-anywhere">{@title}</span>
          <.ref_after :if={@ref} ref={@ref} />
        </div>
      </:title>
      <:lamp>
        <.lamp kind="turn" variant={:text}>Your call</.lamp>
      </:lamp>
      <:body :if={@worker || @meta || @detail || @direct_approve? || @question_dismiss?}>
        <.hold_worker_attribution worker={@worker} />
        <p :if={@meta} class="text-meta text-graphite wrap-anywhere">{@meta}</p>
        <.exact_words
          :if={match?({:text, _}, @detail)}
          id={"ledger-hold-text-" <> @hold.id}
          text={elem(@detail, 1)}
          class="text-body-sm text-ink-2"
        />
        <.hold_command_preview
          :if={match?({:code, _}, @detail)}
          id={"ledger-hold-full-command-" <> @hold.id}
          command={elem(@detail, 1)}
          clamp={3}
          full_max_h="max-h-48"
        />
        <OnticWeb.Components.OwnWords.own_words
          :if={@direct_approve? or @question_dismiss?}
          id={"ledger-hold-" <> @hold.id}
          hold={@hold}
          remote={@answer && @remote.id}
          thread={@answer && @remote.thread}
          note_only?
        />
        <.answer_note answer={@answer} id={@hold.id} />
      </:body>
      <:actions
        :if={@direct_approve?}
        id={"ledger-hold-deny-" <> @hold.id}
        intent={deny_intent(@hold)}
        safe
        {tap(assigns, "deny_hold", "deny")}
      >
        Deny
      </:actions>
      <:actions
        :if={@offers_session?}
        id={"ledger-hold-session-" <> @hold.id}
        safe
        {tap(assigns, "allow_session_hold", "allow_session")}
      >
        {if @kind == :tool, do: "Allow in this thread", else: "Allow for session"}
      </:actions>
      <:actions
        :if={@direct_approve?}
        id={"ledger-hold-approve-" <> @hold.id}
        intent={approve_intent(@hold)}
        safe
        {tap(assigns, "approve_hold", if(@kind in [:ask, :cross_domain], do: "allow_once", else: "approve"))}
      >
        {if @kind == :ask or @offers_session?, do: "Allow once", else: "Approve"}
      </:actions>
      <:actions
        :if={@question_dismiss?}
        id={"ledger-hold-deny-" <> @hold.id}
        intent={:tertiary}
        {tap(assigns, "deny_hold", "dismiss")}
      >
        Dismiss
      </:actions>
      <:actions
        :if={@review_on_home? and @answer != nil}
        id={"ledger-hold-answer-" <> @hold.id}
        aria-haspopup="dialog"
        phx-click={
          @answer && OnticWeb.QuickAct.open_tokens([@answer.token], "ledger-hold-answer-" <> @hold.id)
        }
      >
        Review
      </:actions>
      <:actions
        :if={@review_on_home? and @answer == nil}
        id={"ledger-hold-home-" <> @hold.id}
        intent={:tertiary}
        navigate="/"
      >
        Review on Home
      </:actions>
    </.object_card>
    """
  end

  # A button of a card: the event of a hold here, or the decision that Home's taps send to the
  # machine that waits for it.
  defp tap(%{answer: nil, hold: hold}, event, _decision),
    do: %{"phx-click": event, "phx-value-id": hold.id}

  defp tap(%{answer: answer, remote: remote}, _event, decision) do
    %{
      "phx-click": "att_remote",
      "phx-value-row": remote.id,
      "phx-value-decision": decision,
      disabled: off?(answer)
    }
  end

  defp choose(%{answer: nil, hold: hold}, choice) do
    %{
      "phx-click": "answer_decision_ask",
      "phx-value-id": hold.id,
      "phx-value-choice": choice
    }
  end

  defp choose(%{remote: remote}, choice) do
    %{
      "phx-click": "att_decide",
      "phx-value-row": remote.id,
      "phx-value-choice": choice
    }
  end

  defp off?(answer), do: answer != nil and answer.off?

  defp card_ref(%{ref: ref}), do: ref
  defp card_ref(%{hold: hold}), do: non_empty(hold.ref)

  attr :answer, :map, required: true
  attr :id, :string, required: true

  # Why a linked machine did not take the answer.
  defp answer_note(assigns) do
    ~H"""
    <p
      :if={@answer && @answer.note}
      id={"ledger-hold-note-" <> @id}
      role="status"
      class="text-meta text-graphite wrap-anywhere"
    >
      {@answer.note}
    </p>
    """
  end

  @known_hold_classes [
    :delete,
    :external_message,
    :remote_delete,
    :sql_delete,
    :spending,
    :unreadable,
    :outside_agent
  ]

  defp hold_title(%Hold{kind: :cross_domain} = hold) do
    payload = hold.payload || %{}
    sender = non_empty(payload["sender"])
    target = non_empty(payload["owner_target"] || payload["target"])

    cond do
      sender && target -> Holds.cross_domain_question(sender, target)
      t = non_empty(hold.target) -> t
      r = non_empty(hold.ref) -> "Cross-project hold #{r}"
      true -> "Cross-project message"
    end
  end

  defp hold_title(%Hold{kind: :field_change} = hold) do
    if non_empty(hold.target) do
      hold |> Holds.change_words() |> Holds.sentence()
    else
      non_empty(hold.ref) || "Domain change"
    end
  end

  defp hold_title(%Hold{kind: :ask} = hold) do
    payload = hold.payload || %{}
    limit = payload["soft_limit"]

    words =
      cond do
        is_map(limit) and not is_nil(limit["needed"]) and not is_nil(non_empty(limit["label"])) ->
          non_empty(Holds.ask_words(hold))

        non_empty(hold.tool) ->
          non_empty(Holds.ask_words(hold))

        true ->
          nil
      end

    if words do
      "Ask: " <> words
    else
      non_empty(hold.target) || non_empty(hold.ref) || "Waiting for your call"
    end
  end

  defp hold_title(%Hold{kind: :tool} = hold) do
    payload = hold.payload || %{}

    if hold.class in @known_hold_classes do
      "Hold: " <> Holds.class_label(hold.class)
    else
      non_empty(hold.target) ||
        non_empty(payload["command"]) ||
        non_empty(hold.tool) ||
        non_empty(hold.ref) ||
        "Held tool call"
    end
  end

  defp hold_title(%Hold{kind: :draft} = hold) do
    payload = hold.payload || %{}
    draft_kind = non_empty(payload["kind"])
    target = non_empty(hold.target)

    cond do
      draft_kind && target && String.downcase(target) != String.downcase(draft_kind) ->
        Holds.sentence("#{draft_kind} draft to #{target}")

      target ->
        "Draft: #{target}"

      draft_kind ->
        Holds.sentence("#{draft_kind} draft")

      true ->
        non_empty(hold.ref) || "Draft awaiting signoff"
    end
  end

  defp hold_title(%Hold{kind: :question} = hold) do
    non_empty(Holds.display_target(hold)) ||
      non_empty(hold.target) ||
      non_empty(hold.ref) ||
      "Question for you"
  end

  defp hold_title(hold) when is_map(hold) do
    non_empty(Map.get(hold, :target)) ||
      non_empty(Map.get(hold, :tool)) ||
      non_empty(Map.get(hold, :ref)) ||
      "Waiting for your call"
  end

  defp hold_meta(%Hold{kind: :cross_domain, payload: payload}, _title) do
    payload = payload || %{}
    from = non_empty(payload["sender_domain"])
    into = non_empty(payload["target_domain"])

    cond do
      payload["crosses_project"] == true && from && into && from == into ->
        "Cross-project · #{from}"

      from && into ->
        "Cross-domain · #{from} to #{into}"

      payload["crosses_project"] == true ->
        "Cross-project message"

      true ->
        nil
    end
  end

  defp hold_meta(%Hold{kind: :tool, payload: payload} = hold, title) do
    payload = payload || %{}

    cond do
      cwd = non_empty(payload["cwd"]) -> "In #{Paths.condense(cwd)}"
      tool = non_empty(hold.tool) -> if(tool == title, do: nil, else: tool)
      true -> nil
    end
  end

  defp hold_meta(%Hold{kind: :ask, payload: payload}, title) do
    payload = payload || %{}

    cond do
      cwd = non_empty(payload["cwd"]) -> "In #{Paths.condense(cwd)}"
      desc = non_empty(payload["description"]) -> if(desc == title, do: nil, else: desc)
      true -> nil
    end
  end

  defp hold_meta(%Hold{kind: :field_change, payload: payload}, _title) do
    payload = payload || %{}
    from = non_empty(payload["from"])
    to = non_empty(payload["to"])
    if from && to, do: "#{from} to #{to}", else: nil
  end

  defp hold_meta(%Hold{kind: :draft}, _title),
    do: "Review and sign off on Home before sending."

  defp hold_meta(%Hold{kind: :question}, _title),
    do: "Answer this question in the thread or on Home."

  defp hold_meta(_hold, _title), do: nil

  defp hold_detail(%Hold{kind: :cross_domain, payload: payload}, _title) do
    case non_empty((payload || %{})["text"]) do
      nil -> nil
      text -> {:text, text}
    end
  end

  defp hold_detail(%Hold{kind: kind, payload: payload} = hold, title)
       when kind in [:tool, :ask] do
    payload = payload || %{}
    cmd = non_empty(payload["command"]) || non_empty(hold.target)
    if cmd && cmd != title, do: {:code, cmd}, else: nil
  end

  defp hold_detail(_hold, _title), do: nil

  defp non_empty(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty(_), do: nil

  attr :label, :string, required: true
  attr :thread, :map, required: true
  slot :inner_block, required: true

  defp project_heading(assigns) do
    ~H"""
    <h3 class="flex min-w-0 items-center gap-2 text-meta font-semibold text-graphite">
      <span class="min-w-0 wrap-anywhere">
        {@label} in {(@thread && @thread.project && @thread.project.name) || "the project"}
      </span>
      {render_slot(@inner_block)}
    </h3>
    """
  end

  attr :commitment, :map, required: true
  attr :linked, :string, default: nil

  def commitment_card(assigns) do
    c = assigns.commitment

    failed? =
      (is_binary(c[:failure]) and c.failure != "") or
        c[:status] in [:failed, :blocked, "failed", "blocked"]

    held? = c[:status] in [:held, "held"] or c[:instruction] == "hold"
    undoable? = c[:undoable?] == true

    assigns =
      assign(assigns,
        c: c,
        failed?: failed?,
        held?: held?,
        undoable?: undoable?,
        title: c[:ticket] || c[:summary] || "Commitment"
      )

    ~H"""
    <.object_card id={"commitment-card-" <> @c.id} raised={@failed?}>
      <:title>
        <span class="line-clamp-2 font-semibold wrap-anywhere">{@title}</span>
      </:title>
      <:lamp>
        <%= cond do %>
          <% @failed? -> %>
            <.lamp kind="stuck" variant={:text}>Failed</.lamp>
          <% @held? -> %>
            <.lamp kind="turn" variant={:text}>On hold</.lamp>
          <% @c[:dispatched_at] != nil -> %>
            <.lamp kind="live" variant={:text}>Dispatched</.lamp>
          <% true -> %>
            <.lamp kind="quiet" variant={:text}>{commitment_status_word(@c[:status])}</.lamp>
        <% end %>
      </:lamp>
      <:body>
        <p
          :if={@c[:ticket] && @c[:summary] && @c.summary != @c.ticket}
          class="text-body-sm text-ink-2 wrap-anywhere"
        >
          {@c.summary}
        </p>
        <p :if={@c[:next_action]} class="text-meta text-graphite wrap-anywhere">
          Next step · {@c.next_action}
        </p>
        <p :if={@c[:due_at]} class="text-meta text-graphite">
          Due {Stamp.at(@c.due_at)}
        </p>
        <.failure
          :if={@failed?}
          id={"commitment-fail-" <> @c.id}
          failure={commitment_failure(@c)}
        >
          {@c[:failure] || "Commitment could not proceed."}
        </.failure>
      </:body>
      <:actions
        :if={@undoable?}
        id={"commitment-undo-" <> @c.id}
        intent={:recovery}
        phx-click="pm-undo"
        phx-value-id={@c.id}
      >
        Undo
      </:actions>
      <:actions
        :if={@failed?}
        id={"commitment-retry-" <> @c.id}
        intent={:secondary}
        phx-click="retry_commitment"
        phx-value-id={@c.id}
      >
        Retry
      </:actions>
      <:actions
        :if={@c[:kind] == :promise}
        id={"commitment-done-" <> @c.id}
        intent={:tertiary}
        phx-click="resolve_commitment"
        phx-value-id={@c.id}
      >
        Mark done
      </:actions>
      <:actions
        :if={@c[:ticket]}
        id={"commitment-worker-" <> @c.id}
        intent={:tertiary}
        navigate={
          if(@linked, do: Remote.thread_path(@linked, @c.ticket), else: "/chat/" <> @c.ticket)
        }
      >
        Open worker
      </:actions>
    </.object_card>
    """
  end

  defp commitment_status_word(:queued), do: "Queued"
  defp commitment_status_word(:dispatched), do: "Dispatched"
  defp commitment_status_word(:held), do: "On hold"
  defp commitment_status_word(:blocked), do: "Blocked"
  defp commitment_status_word(:failed), do: "Failed"
  defp commitment_status_word(_), do: "Open"

  defp commitment_failure(c) do
    Diagnose.failure(
      what: "Delivering commitment #{c[:ticket] || c[:summary] || c.id}",
      error: c[:failure] || "Commitment blocked or failed.",
      at: c[:updated_at] || DateTime.utc_now(),
      records: [{"commitment", c.id}],
      modules: ["Ontic.Workers.Commitment", "Ontic.Workers.Handoffs"],
      page: "/"
    )
  end

  defp routine_failure(run) do
    Diagnose.failure(
      what: "Sending a routine's prompt",
      error: run.error || "Routine failed.",
      at: run.started_at || DateTime.utc_now(),
      records: [{"schedule", run.schedule_id}, {"schedule run", run.id}],
      modules: ["Ontic.Jobs.ScheduleTick", "Ontic.Schedules"],
      page: "/schedules"
    )
  end

  defp decision_key(%{subject: %{id: id}}), do: to_string(id)
  defp decision_key(%{id: id}), do: to_string(id)
  defp decision_key(item), do: Integer.to_string(:erlang.phash2(item))

  defp decision_title(%{subject: %{name: name}}) when is_binary(name), do: name
  defp decision_title(%{title: t}) when is_binary(t), do: t
  defp decision_title(_), do: "Decision needing review"

  defp decision_detail(%{value_text: text}) when is_binary(text), do: text
  defp decision_detail(%{reason: r}) when is_binary(r), do: r
  defp decision_detail(_), do: nil

  @doc """
  The options of a decision as its cards draw them. `from` is the linked machine of the card, or nil
  for one of this machine: an act that cannot be tapped here says in `off` where it can.
  """
  def normalize_decision_options(options, from \\ nil)

  def normalize_decision_options(options, from) when is_list(options) do
    Enum.flat_map(options, fn
      %{"label" => label} = o when is_binary(label) ->
        [%{label: label, summary: o["summary"], act: act(o["act"], from)}]

      %{label: label} = o when is_binary(label) ->
        [%{label: label, summary: o[:summary], act: nil}]

      label when is_binary(label) and label != "" ->
        [%{label: label, summary: nil, act: nil}]

      _ ->
        []
    end)
  end

  def normalize_decision_options(_none, _from), do: []

  # What Ontic does itself on that answer, in the words it wrote (`Ontic.Cards.Act`).
  defp act(%{"line" => line, "doing" => doing} = act, from)
       when is_binary(line) and is_binary(doing) do
    names = Ontic.Cards.Act.elsewhere(act, from)

    %{
      line: if(tap = act["tap"], do: String.replace_suffix(line, " " <> tap, ""), else: line),
      doing: doing,
      off: names && "Tap this on #{listed_or(names)}."
    }
  end

  defp act(_none, _from), do: nil

  defp listed_or([name]), do: name

  defp listed_or(names),
    do: Enum.join(Enum.drop(names, -1), ", ") <> " or " <> List.last(names)

  @doc "Whether the button of `opt` is off, since what it does can only be tapped on another machine."
  @spec option_off?(map()) :: boolean()
  def option_off?(opt), do: is_map(opt.act) and opt.act.off != nil

  attr :id, :string, required: true
  attr :options, :list, required: true, doc: "as normalize_decision_options/1 gives them"

  @doc "Under the options of a decision, what Ontic does itself on each answer that acts."
  def act_lines(assigns) do
    ~H"""
    <p
      :for={{%{act: %{line: line}} = opt, idx} <- Enum.with_index(@options)}
      id={"#{@id}-act-#{idx}"}
      class="flex min-w-0 items-start gap-1.5 text-meta text-ink-2"
    >
      <.icon name="hero-bolt-micro" class="mt-0.5 size-3.5 shrink-0 text-icon" />
      <span class="min-w-0 wrap-anywhere">
        <strong class="font-semibold">{opt.label}</strong>
        · {line}
        <strong :if={opt.act.off} id={"#{@id}-act-#{idx}-off"} class="block font-semibold text-ink">
          {opt.act.off}
        </strong>
      </span>
    </p>
    """
  end

  attr :id, :string, required: true
  attr :hold, :map, required: true

  @doc "Why the act of the last answer did not go through, on a card that is open again."
  def act_refused(assigns) do
    ~H"""
    <p
      :if={is_nil(@hold.answer_at) and is_map(@hold.answer) and @hold.answer["why"]}
      id={@id <> "-refused"}
      role="status"
      class="flex min-w-0 items-start gap-1.5 text-meta font-semibold text-ink"
    >
      <.icon name="hero-exclamation-circle-micro" class="mt-0.5 size-3.5 shrink-0 text-icon" />
      <span class="min-w-0 wrap-anywhere">{@hold.answer["why"]}</span>
    </p>
    """
  end

  @doc """
  How the button of option `label` is drawn: the one the agent recommends stands out,
  and without a recommendation all are alike. The recommendation is the label and a
  sentence on why, so it names the option it starts with, else the only one it holds.
  """
  @spec option_intent([map()], String.t() | nil, String.t()) :: :secondary | :tertiary
  def option_intent(options, recommendation, label) do
    if recommended(options, recommendation) in [nil, label], do: :secondary, else: :tertiary
  end

  defp recommended(options, text) when is_binary(text) do
    text = String.downcase(text)
    labels = options |> Enum.map(& &1.label) |> Enum.sort_by(&String.length/1, :desc)

    Enum.find(labels, &(text =~ ~r/\A\W*#{Regex.escape(String.downcase(&1))}(?!\w)/u)) ||
      case Enum.filter(labels, &(text =~ ~r/(?<!\w)#{Regex.escape(String.downcase(&1))}(?!\w)/u)) do
        [only] -> only
        _none_or_more -> nil
      end
  end

  defp recommended(_options, _none), do: nil

  ## 9. Project Work Tab (/projects/:slug?tab=work)

  defp counted(1, what), do: "1 #{what}"
  defp counted(n, what), do: "#{n} #{what}s"

  attr :project, :map, required: true
  attr :work, :map, required: true

  attr :linked, :map,
    default: %{workers: [], pr_groups: [], machines: []},
    doc: "the workers and pull requests linked machines have for it"

  attr :now, :any, required: true

  def project_work_tab(assigns) do
    w = assigns.work

    pr_groups =
      w[:pr_groups] ||
        PrWatchView.group_for_surface(w.pr_watches || [],
          resolve_targets: false,
          project: assigns.project,
          now: assigns.now
        )

    pr_groups =
      (pr_groups ++ assigns.linked.pr_groups)
      |> PrWatchView.join_machines(assigns.now)
      |> PrWatchView.in_order()

    active_n = length(w.active_workers) + length(assigns.linked.workers)

    assigns =
      assign(assigns,
        active: w.active_workers,
        active_n: active_n,
        counts:
          Enum.join(
            [
              counted(active_n, "active worker"),
              counted(length(pr_groups), "pull request"),
              counted(length(w.commitments), "open commitment")
            ],
            " · "
          ),
        recent: w.recent_workers,
        watches: w.watches,
        pr_groups: pr_groups,
        routines: w.routines,
        commitments: w.commitments,
        proposals: w.proposals
      )

    ~H"""
    <div id="project-work" class="grid min-w-0 grid-cols-1 gap-6">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <p class="text-meta text-graphite tabular-nums">
          {@counts}
        </p>
        <.button
          id="project-work-all-workers"
          size="sm"
          intent={:secondary}
          navigate={"/workers?project=" <> @project.slug}
        >
          All workers
        </.button>
      </div>

      <%!-- Active Workers --%>
      <section id="project-active-workers" class="grid min-w-0 grid-cols-1 gap-2">
        <h2 class="flex items-center gap-2 px-1 text-meta font-semibold text-graphite">
          Active workers
          <.badge :if={@active_n > 0} tone={:quiet}>{@active_n}</.badge>
        </h2>
        <.empty_state :if={@active_n == 0} id="project-workers-empty" icon="hero-cpu-chip">
          No worker is running for {@project.name} right now.
        </.empty_state>
        <div :if={@active_n > 0} class="grid min-w-0 grid-cols-1 gap-2">
          <WorkerComponents.remote_worker_object
            :for={worker <- @linked.workers}
            worker={worker}
          />
          <.worker_entry_card
            :for={view <- @active}
            show_peek={false}
            entry={
              %{
                id: "proj-w-" <> view.worker.ticket_ref,
                ticket_ref: view.worker.ticket_ref,
                worker_view: view
              }
            }
          />
        </div>
      </section>

      <.work_pull_requests
        groups={@pr_groups}
        project={@project.name}
        page={"/projects/" <> @project.slug}
      >
        <:actions>
          <.button
            id="project-work-open-prs"
            size="xs"
            intent={:tertiary}
            navigate={"/prs?project=" <> @project.slug}
          >
            View all
          </.button>
          <.live_component
            module={WatchPrSheet}
            id={"project-work-watch-pr-sheet-" <> @project.slug}
            trigger_id="project-work-watch-pr"
            trigger_label="Watch PR"
            trigger_size="xs"
            trigger_intent={:tertiary}
            desk={:dialog}
            default_repo={@project.repo_key || ""}
            default_target={
              if(@project.lead_agent_id, do: "agent:" <> @project.lead_agent_id, else: "")
            }
            focus={@project.domain || :all}
          />
        </:actions>
      </.work_pull_requests>

      <.not_listed
        id="project-work-not-listed"
        what="Timers, routines and commitments"
        machines={@linked.machines}
      />

      <.work_commitments
        commitments={@commitments}
        proposals={@proposals}
        page={"/projects/" <> @project.slug}
      />

      <.work_guards watches={@watches} routines={@routines} project={@project.name} now={@now} />

      <%!-- Recent finished workers --%>
      <section :if={@recent != []} id="project-recent-workers" class="grid min-w-0 grid-cols-1 gap-2">
        <h2 class="px-1 text-meta font-semibold text-graphite">Recent workers</h2>
        <div class="grid min-w-0 grid-cols-1 gap-2">
          <.worker_entry_card
            :for={view <- @recent}
            show_peek={false}
            entry={
              %{
                id: "proj-rw-" <> view.worker.ticket_ref,
                ticket_ref: view.worker.ticket_ref,
                worker_view: view
              }
            }
          />
        </div>
      </section>
    </div>
    """
  end

  attr :groups, :list, required: true, doc: "`OnticWeb.PrWatchView` groups in their order"
  attr :project, :string, required: true, doc: "its name"
  attr :page, :string, required: true
  slot :actions

  @doc "The pull requests of a project, here or on a linked machine: three, and the others on a tap."
  def work_pull_requests(assigns) do
    {lead, more} = Enum.split(assigns.groups, 3)
    assigns = assign(assigns, prs_lead: lead, prs_more: more)

    ~H"""
    <section id="project-prs" class="grid gap-2">
      <div class="flex items-center justify-between gap-2 px-1">
        <h2 class="flex items-center gap-2 text-meta font-semibold text-graphite">
          Pull requests
          <.badge :if={@groups != []} tone={:quiet}>{length(@groups)}</.badge>
        </h2>
        <div class="flex flex-wrap items-center gap-2">{render_slot(@actions)}</div>
      </div>
      <.empty_state
        :if={@groups == []}
        id="project-prs-empty"
        icon="hero-code-bracket-square"
      >
        No pull requests are being watched for {@project}.
      </.empty_state>
      <div :if={@groups != []} class="grid gap-1.5">
        <div class="rounded-xl border border-line bg-raised">
          <ul class="divide-y divide-line">
            <PrComponents.pr_row
              :for={group <- @prs_lead}
              group={group}
              variant={:project}
              on_open="open_pr_details"
              on_check_now="check_now_pr_watch"
              id_prefix="proj-pr"
              page={@page}
            />
          </ul>
          <ul
            :if={@prs_more != []}
            id="project-prs-more"
            class="hidden divide-y divide-line border-t border-line"
          >
            <PrComponents.pr_row
              :for={group <- @prs_more}
              group={group}
              variant={:project}
              on_open="open_pr_details"
              on_check_now="check_now_pr_watch"
              id_prefix="proj-pr"
              page={@page}
            />
          </ul>
        </div>
        <.disclosure_button
          :if={@prs_more != []}
          id="project-prs-more-toggle"
          controls="project-prs-more"
          show={"View #{length(@prs_more)} more"}
          hide="Show fewer"
          display="block"
          class="-ml-2 justify-start"
        />
      </div>
    </section>
    """
  end

  attr :commitments, :list, required: true
  attr :proposals, :list, required: true
  attr :page, :string, required: true
  attr :linked, :string, default: nil, doc: "the machine that has them, when it is another one"

  @doc "The open commitments of a project and what its PM proposes to start."
  def work_commitments(assigns) do
    ~H"""
    <section
      :if={@commitments != [] or @proposals != []}
      id="project-commitments"
      class="grid gap-2"
    >
      <h2 class="flex items-center gap-2 px-1 text-meta font-semibold text-graphite">
        Commitments
        <.badge tone={:quiet}>{length(@commitments) + length(@proposals)}</.badge>
      </h2>
      <div class="grid gap-2">
        <div :for={prop <- @proposals} id={"proj-prop-" <> prop.id}>
          <.object_card id={"proj-prop-card-" <> prop.id} raised>
            <:title><span class="font-semibold">Start {prop.ticket}?</span></:title>
            <:lamp>
              <.lamp kind="turn" variant={:text}>Proposal</.lamp>
            </:lamp>
            <:body>
              <p class="text-body-sm text-ink-2 wrap-anywhere">{prop.outcome || prop.title}</p>
            </:body>
            <:actions
              id={"proj-prop-open-" <> prop.id}
              intent={:secondary}
              navigate={prop.source || @page}
            >
              Open thread
            </:actions>
          </.object_card>
        </div>
        <.commitment_card :for={c <- @commitments} commitment={c} linked={@linked} />
      </div>
    </section>
    """
  end

  attr :watches, :list, required: true
  attr :routines, :list, required: true
  attr :project, :string, required: true, doc: "its name"
  attr :now, :any, required: true

  @doc "The watches and routines of a project."
  def work_guards(assigns) do
    ~H"""
    <section id="project-guards" class="grid gap-2">
      <div class="flex items-center justify-between gap-2 px-1">
        <h2 class="flex items-center gap-2 text-meta font-semibold text-graphite">
          Watches and routines
          <.badge :if={@watches != [] or @routines != []} tone={:quiet}>
            {length(@watches) + length(@routines)}
          </.badge>
        </h2>
        <.button size="xs" intent={:tertiary} navigate="/schedules">
          Open Schedules
        </.button>
      </div>
      <.empty_state
        :if={@watches == [] and @routines == []}
        id="project-guards-empty"
        icon={Ontic.Icons.of(:wakes, :mini)}
      >
        No watches or routines for {@project}.
      </.empty_state>
      <ul
        :if={@watches != [] or @routines != []}
        class="divide-y divide-line rounded-xl border border-line bg-raised"
      >
        <li :for={w <- @watches} id={"proj-watch-" <> w.id} class="grid gap-1 px-4 py-3 text-meta">
          <div class="flex items-center justify-between gap-2">
            <span class="font-semibold text-ink wrap-anywhere">{w.label}</span>
            <.lamp :if={w.status == :paused} kind="turn" variant={:text}>Paused</.lamp>
          </div>
          <p class="text-ink-2">
            {ScheduleComponents.watch_when(w)}<span
              :if={w.status == :active && w.next_run_at}
              class="ml-1 text-caption text-graphite"
            >(<ThreadComponents.clock id={"proj-w-cd-" <> w.id} until={w.next_run_at} />)</span>
          </p>
        </li>
        <li
          :for={r <- @routines}
          id={"proj-routine-" <> r.schedule.id}
          class="grid gap-1 px-4 py-3 text-meta"
        >
          <span class="font-semibold text-ink wrap-anywhere">{r.schedule.name}</span>
          <p class="text-ink-2">
            {ScheduleComponents.schedule_phrase(r.schedule.cron)}
            <span :if={r.schedule.enabled && r.schedule.next_run_at}>
              · Next {Stamp.at(r.schedule.next_run_at, @now)}
            </span>
          </p>
        </li>
      </ul>
    </section>
    """
  end
end
