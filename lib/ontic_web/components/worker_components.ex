defmodule OnticWeb.WorkerComponents do
  @moduledoc """
  The worker objects /workers shows (ontic.workers.worker_object), after
  j-ontic's worker card: the state top right in colored words, the run as
  one gray sentence ("Codex, gpt-5.5-codex on work. Started by Triage
  PM at 09:00."), the track for a recorded PR, a Last action line, Open thread as
  the bordered primary with Stop, and a More details disclosure. A worker
  that waits on the owner reads in the turn tone, "Waiting on you for 6 min",
  and counts under waiting; red is for a worker that broke. A worker whose
  session crashed, hung or ended in a restart broke too: it reads "Turn
  ended early" in the stuck tone, counts under stuck and offers Diagnose and
  Dismiss, as its mark's ring and the rail read it.

  A worker whose session ended on its quota or an expired login draws as a
  turn-ended object instead, with "Run it again on" (`quota_object/1`),
  and the setup object (`setup_object/1`) starts a worker, on a ticket or an
  ad-hoc brief, on any login. A worker on a
  brief carries a quiet Ad-hoc tag beside its ref. A merged worker reads "Merged <HH:MM>", never
  Done or Finished.

  A worker whose PR Ontic watches (ontic.workers.pr_watch) carries one
  quiet PR line under its track: a text lamp with GitHub's most urgent
  state ("Merge conflict" and "Checks failing" in stuck, "Changes
  requested" in turn, "Checks passing" in live, "Checks running" quiet).
  The PR's number sits in More details, so the line never repeats it. A
  merged PR adds none, since the track
  and the state already say Merged. More details says whether Ontic
  watches the PR and offers Watch PR or Stop watching PR.
  """
  use OnticWeb, :html

  alias OnticWeb.Components.{FlowComponents, Marks}
  alias OnticWeb.{PrWatchView, TicketComponents}

  import OnticWeb.AskSheet, only: [ask_button: 1]
  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1]
  import OnticWeb.ObjectComponents, only: [profile_choice: 1, refusals: 1]

  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.Workers
  alias Ontic.Stamp

  @doc """
  Orchestration flows section (`#workers-flows`) rendered at the top of `/workers`
  for active and recent `Ontic.Flows` runs (local and remote peer snapshots).
  Hidden when no flows exist in scope.
  """
  attr :flows, :list, default: []
  attr :expanded, :any, default: nil
  attr :show_domain, :boolean, default: true
  attr :now, :any, default: nil

  attr :cancelling, :any,
    default: [],
    doc: "`{instance, run_id}` of flows whose machine did not answer to Cancel yet"

  def flows_section(assigns) do
    expanded = assigns.expanded || MapSet.new()
    active_count = Enum.count(assigns.flows, & &1.active?)

    assigns =
      assign(assigns,
        expanded: expanded,
        active_count: active_count,
        now: assigns.now || DateTime.utc_now()
      )

    ~H"""
    <section
      :if={@flows != []}
      id="workers-flows"
      class="mb-6 grid min-w-0 grid-cols-1 gap-3"
      aria-labelledby="workers-flows-title"
    >
      <div class="flex min-w-0 flex-wrap items-center justify-between gap-2">
        <h2 id="workers-flows-title" class="flex items-center gap-2 text-body font-semibold text-ink">
          Flows
          <.badge tone={:quiet}>{length(@flows)}</.badge>
        </h2>
        <span
          :if={@active_count > 0}
          id="workers-flows-active"
          class="inline-flex items-center gap-1.5 text-caption font-semibold text-live-ink tabular-nums"
        >
          <span class="o-live-dot size-2 rounded-round bg-live shadow-glow-live" aria-hidden="true" />
          {@active_count} active
        </span>
      </div>
      <div class="grid min-w-0 grid-cols-1 gap-3">
        <FlowComponents.flow_card
          :for={flow <- @flows}
          id={"workers-flow-" <> flow.id}
          flow={flow}
          cancelling?={{flow.instance, flow.run_id} in @cancelling}
          expanded={MapSet.member?(@expanded, flow.run_id) or MapSet.member?(@expanded, flow.id)}
          show_domain={@show_domain}
          on_toggle="toggle_flow"
          on_cancel="cancel_flow"
          page="/workers"
          now={@now}
        />
      </div>
    </section>
    """
  end

  @doc "Keeps the selected worker in reach while the conversation follows its latest reply."
  attr :identity, :string, required: true
  slot :inner_block, required: true

  def thread_worker(assigns) do
    ~H"""
    <div id="thread-worker" class="bg-canvas">
      <details
        id={"thread-worker-" <> @identity}
        open
        phx-mounted={JS.ignore_attributes("open")}
        class="group/status mx-auto max-w-(--o-layout-column) px-4 desk:px-6"
      >
        <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-1 text-meta font-semibold text-ink-2 hover:text-ink desk:min-h-(--o-control-sm) [&::-webkit-details-marker]:hidden">
          <.icon name="hero-chevron-right-micro" class="size-4 group-open/status:rotate-90" />
          Worker status
        </summary>
        <div class="max-h-96 overflow-y-auto pb-2">
          {render_slot(@inner_block)}
        </div>
      </details>
    </div>
    """
  end

  defp worker_title(assigns) do
    ~H"""
    <p
      :if={@in_thread}
      id={@id}
      class="wrap-anywhere text-body font-semibold text-ink [&>span:first-child]:inline"
    >
      {render_slot(@inner_block)}
    </p>
    <.link
      :if={!@in_thread}
      navigate={"/chat/" <> @ref}
      id={@id}
      data-row-link
      class="group/title flex max-w-full items-end gap-1.5 text-body font-semibold text-ink max-desk:after:absolute max-desk:after:inset-0 max-desk:active:after:bg-hover"
    >
      {render_slot(@inner_block)}
    </.link>
    """
  end

  # A worker row's meta line on the phone, in runs_on order: the harness's
  # mark, the model, then the state in its tone, one line that gives way at
  # its end.
  attr :id, :string, required: true
  attr :view, :map, required: true
  attr :state, :atom, required: true
  attr :tone, :atom, required: true
  attr :cap, :integer, required: true
  attr :machine, :string, default: nil

  defp worker_meta(assigns) do
    assigns = assign(assigns, :runs, worker_runs(assigns.view))

    ~H"""
    <p
      id={@id}
      class="mt-0.5 flex min-w-0 flex-wrap items-center gap-x-1.5 gap-y-0.5 text-meta text-graphite desk:hidden"
    >
      <.harness_mark
        :if={@runs.harness}
        harness={@runs.harness}
        class="size-3.5"
      />
      <span :if={@runs.model} class="shrink-0 font-semibold text-ink-2">
        {Marks.model_words(@runs.harness, @runs.model, nil, @runs.profile)}
      </span>
      <span :if={@runs.harness || @runs.model} aria-hidden="true">·</span>
      <span class={["min-w-0", tone_ink(@tone)]}>
        {state_text(@view, @cap, @machine)}
      </span>
    </p>
    """
  end

  defp tone_ink(:live), do: "text-live-ink"
  defp tone_ink(:turn), do: "text-turn-ink"
  defp tone_ink(:stuck), do: "text-stuck-ink"
  defp tone_ink(_tone), do: nil

  @stages [:started, :working, :checks, :pr_open, :merged]

  @doc """
  One worker as an object, `#worker-<ticket_ref>`. With other machines
  configured, `machine` names this one, so a queued worker says whose
  slots are busy.
  """
  attr :view, :map, required: true
  attr :cap, :integer, required: true
  attr :machine, :string, default: nil
  attr :in_thread, :boolean, default: false

  def worker_object(assigns) do
    %{view: view} = assigns
    worker = view.worker
    ticket_fields = get_in(view, [:ticket, :fields])

    state = shown(view)

    assigns =
      assign(assigns,
        ref: worker.ticket_ref,
        id: "worker-" <> worker.ticket_ref,
        presence: presence(view),
        harness: (view.session && view.session.harness) || worker.harness,
        state: state,
        tone: tone(state),
        ticket_line: ticket_line(ticket_fields),
        live?: view.state in [:running, :idle, :starting, :waiting],
        thread?: view.session != nil and not assigns.in_thread,
        row?: not assigns.in_thread,
        swipe_dismiss?:
          not assigns.in_thread and
            (dismissable?(view) or (view.state == :ended and is_nil(worker.stopped_at)))
      )
      |> assign(:ask, not assigns.in_thread && ask(view, state, assigns))

    ~H"""
    <%!-- On the phone /workers draws each worker as one flat row on the
         canvas (docs/design/STYLE.md, Phone rows): the mark, the title, then
         the harness, model and state on one meta line, with Row actions at
         its end. The whole row opens the thread; a hold or a failure still
         sits under it as the object they act on. A worker inside its thread
         keeps the card. --%>
    <section
      id={@id}
      data-state={@view.state}
      data-swipe-row={@swipe_dismiss? && @id}
      data-swipe-left={@swipe_dismiss? && "dismiss"}
      data-swipe-ticket={@swipe_dismiss? && @ref}
      aria-label={Ontic.Workers.subject(@ref)}
      class={[
        "relative overflow-hidden rounded-obj border bg-raised transition-shadow duration-(--o-dur-fast)",
        if(@view.state == :waiting,
          do: "border-line-strong shadow-raise",
          else: "border-line shadow-hairline"
        ),
        @row? &&
          "max-desk:overflow-visible max-desk:rounded-none max-desk:border-x-0 max-desk:border-t-0 max-desk:border-line max-desk:bg-transparent max-desk:shadow-none"
      ]}
    >
      <div
        :if={@view.state == :running}
        aria-hidden="true"
        class={["absolute inset-x-0 top-0 h-0.5 animate-pulse bg-live", @row? && "max-desk:hidden"]}
      >
      </div>
      <div class={[
        "grid grid-cols-1 gap-3.5 px-4 pt-4 pb-3.5 desk:px-5",
        @row? && "max-desk:gap-2 max-desk:px-0 max-desk:py-2"
      ]}>
        <header class={["flex items-start gap-3", @row? && "max-desk:min-h-11 max-desk:items-center"]}>
          <.agent_mark
            id={@id <> "-mark"}
            mark={Icon.mark_for(@view.worker)}
            size={40}
            presence={@presence}
            harness={@harness}
            label={@view.worker.title || @ref}
            class={
              @row? &&
                "max-desk:size-(--o-av-32) max-desk:[&>svg]:size-(--o-av-32) max-desk:[&>[data-badge]]:hidden"
            }
          />
          <div class="min-w-0 flex-1">
            <%!-- The title wraps to two lines; the ref stays beside its last
                 line, so a long title never hides it. --%>
            <.worker_title id={@id <> "-title"} ref={@ref} in_thread={@in_thread}>
              <span
                :if={@view.worker.title}
                class={[
                  "line-clamp-2 min-w-0 group-hover/title:underline",
                  @row? &&
                    if(@view.state == :waiting,
                      do: "max-desk:line-clamp-2!",
                      else: "max-desk:line-clamp-1!"
                    )
                ]}
              >
                {@view.worker.title}
              </span>
              <span class={[
                "shrink-0 font-mono whitespace-nowrap",
                if(@view.worker.title,
                  do: "pb-0.5 text-caption font-medium text-graphite",
                  else: "text-body-sm"
                ),
                @row? && @view.worker.title && "max-desk:hidden"
              ]}>
                {@ref}
              </span>
              <span
                :if={@view.worker.mode == :prompt}
                id={@id <> "-adhoc"}
                class={[
                  "mb-0.5 shrink-0 rounded-xs bg-well px-1.5 text-caption font-semibold whitespace-nowrap text-graphite",
                  @row? && "max-desk:hidden"
                ]}
              >
                Ad-hoc
              </span>
            </.worker_title>
            <p
              id={@id <> "-run"}
              class={["mt-0.5 text-pretty text-meta text-graphite", @row? && "max-desk:hidden"]}
              phx-no-format
            ><.runs_on {worker_runs(@view)} period /> {started(@view)}</p>
            <.worker_meta
              :if={@row?}
              id={@id <> "-meta"}
              view={@view}
              state={@state}
              tone={@tone}
              cap={@cap}
              machine={@machine}
            />
          </div>
          <.ask_button
            :if={@ask}
            id={@id <> "-ask"}
            subject={@ask}
            beside={@id}
            class="relative desk:order-last desk:-my-1.5 desk:-mr-2"
          />
          <.row_menu_button
            :if={@row?}
            id={@id <> "-row-menu"}
            class="relative -mr-2.5 desk:hidden"
          />
          <.lamp
            id={@id <> "-state"}
            kind={Atom.to_string(@tone)}
            variant={:text}
            size="body"
            class="pt-0.5 max-desk:hidden"
          >
            {state_text(@view, @cap, @machine)}
          </.lamp>
        </header>
        <.lamp
          :if={!@row?}
          kind={Atom.to_string(@tone)}
          variant={:text}
          size="body"
          class="self-start desk:hidden"
          aria-hidden="true"
        >
          {state_text(@view, @cap, @machine)}
        </.lamp>

        <%!-- The ticket's state stays muted text, so the worker's lamp is the
             card's only state signal. --%>
        <p
          :if={@ticket_line}
          id={@id <> "-ticket-status"}
          class={["text-meta text-graphite", @row? && "max-desk:hidden"]}
        >
          {@ticket_line}
        </p>

        <.track
          :if={@view.worker.pr_number}
          id={@id <> "-track"}
          stage={@view.worker.stage}
          live?={@live? && @state != :idle}
          waiting?={@view.state == :waiting}
          class={@row? && "max-desk:hidden"}
        />

        <p
          :if={note = setup_problem(@view.worker)}
          id={@id <> "-setup-problem"}
          class={[
            "rounded-md bg-well px-3 py-2 text-caption text-graphite",
            @row? && "max-desk:relative"
          ]}
        >
          {note}
        </p>

        <p
          :if={chip = pr_chip(@view)}
          id={@id <> "-pr"}
          data-pr={@view.pr.pr_number}
          class={@row? && "max-desk:hidden"}
        >
          <.lamp id={@id <> "-pr-lamp"} kind={chip.kind} variant={:text}>{chip.words}</.lamp>
        </p>

        <p
          :if={last = last_line(@view)}
          id={@id <> "-last"}
          class={["text-body-sm text-ink-2", @row? && "max-desk:hidden"]}
        >
          <span class="text-graphite">Last action</span>
          {elem(last, 0)}
          <code
            :if={elem(last, 1) != ""}
            class="rounded-xs bg-well px-1.5 py-0.5 font-mono text-code break-all text-ink"
          >
            {elem(last, 1)}
          </code>
        </p>
        <OnticWeb.Components.ThreadTrustComponents.plan_last
          :if={plan = @view[:plan]}
          id={@id <> "-plan"}
          turn={plan.turn}
          steps={plan.steps}
          class={@row? && "max-desk:hidden"}
        />
        <%!-- What they act on sits above the row's link, which covers the row
             on the phone: a positioned box later in the row paints over it. --%>
        <div :if={!@in_thread and (@view[:pending_holds] || []) != []} class="relative">
          <OnticWeb.Components.ThreadTrustComponents.inline_hold_strip
            id={@id <> "-holds"}
            holds={@view[:pending_holds] || []}
            worker_path={"/chat/" <> @ref}
            now={@view[:now]}
          />
        </div>
        <div :if={@view.state == :failed} class="relative">
          <.failure id={@id <> "-error"} failure={start_failure(@view)}>
            {@view.worker.error}
            <:retry :if={!@in_thread}>
              <.button
                id={@id <> "-start-now"}
                size="sm"
                phx-click="start_now"
                phx-value-ticket={@ref}
              >
                <.icon name="hero-play-mini" class="size-4" /> Retry
              </.button>
            </:retry>
          </.failure>
        </div>
        <div :if={@state == :ended_early} class="relative">
          <.failure id={@id <> "-error"} failure={ended_failure(@view, harness_text(@harness))}>
            {ended_line(@view)}
            <:retry>
              <.button
                id={@id <> "-retry"}
                size="sm"
                phx-click={if @in_thread, do: "worker_retry", else: "ctx_retry"}
                phx-value-ticket={@ref}
              >
                <.icon name="hero-arrow-path-mini" class="size-4" /> Retry
              </.button>
            </:retry>
          </.failure>
        </div>

        <%!-- On the desk the More details toggle holds row 1's right end
             over a hidden copy of itself, and its well opens full width on
             the line below, so opening it never moves Open thread or the
             toggle. --%>
        <%!-- On the phone a row keeps only Start now anyway here; the row
             opens the thread and Row actions holds the rest. --%>
        <div
          id={@id <> "-actions"}
          class={[
            "relative flex flex-wrap items-center gap-2",
            @row? && @view.state != :queued && "max-desk:hidden"
          ]}
        >
          <.button
            :if={@thread?}
            navigate={"/chat/" <> @ref}
            id={@id <> "-open"}
            size="sm"
            class={["max-desk:flex-1", @row? && "max-desk:hidden"]}
          >
            Open thread
          </.button>
          <.button
            :if={@view.ticket}
            id={@id <> "-ticket"}
            intent={:tertiary}
            navigate={unless @in_thread, do: ~p"/tickets/#{@view.ticket.slug}/#{@view.ticket.id}"}
            phx-click={@in_thread && "worker_ticket"}
            phx-value-ticket={@in_thread && @ref}
            size="sm"
            class={["max-desk:flex-1", @row? && "max-desk:hidden"]}
          >
            Open ticket
          </.button>
          <.button
            :if={@view.state == :queued and !@in_thread}
            id={@id <> "-start-now"}
            size="sm"
            phx-click="start_now"
            phx-value-ticket={@ref}
            class="max-desk:flex-1"
          >
            <.icon name="hero-play-mini" class="size-4" /> Start now anyway
          </.button>
          <.button
            :if={@live? or @view.state == :queued}
            id={@id <> "-stop"}
            intent={:tertiary}
            size="sm"
            phx-click={if @in_thread, do: "worker_stop", else: "stop"}
            phx-value-ticket={@ref}
            class={["max-desk:flex-1", @row? && "max-desk:hidden"]}
          >
            <.icon name="hero-stop-mini" class="size-4" /> Stop
          </.button>
          <.button
            :if={dismissable?(@view)}
            id={@id <> "-dismiss"}
            intent={:tertiary}
            size="sm"
            phx-click={if @in_thread, do: "worker_dismiss", else: "dismiss"}
            phx-value-ticket={@ref}
            class={["max-desk:flex-1", @row? && "max-desk:hidden"]}
          >
            <.icon name="hero-x-mark-mini" class="size-4" /> Dismiss
          </.button>
          <span
            aria-hidden="true"
            class="invisible hidden min-h-(--o-control-sm) items-center gap-1 text-meta font-medium desk:ml-auto desk:flex"
          >
            More details <span class="size-3.5"></span>
          </span>
          <details
            id={@id <> "-more"}
            phx-mounted={JS.ignore_attributes("open")}
            class={["group/more w-full desk:-mt-2", @row? && "max-desk:hidden"]}
          >
            <summary class="flex min-h-(--o-control-sm) max-desk:min-h-(--o-hit) cursor-pointer list-none items-center justify-end gap-1 text-meta font-medium text-ink-2 hover:text-ink desk:absolute desk:top-0 desk:right-0 [&::-webkit-details-marker]:hidden">
              More details
              <.icon
                name="hero-chevron-down-micro"
                class="size-3.5 transition-transform duration-(--o-dur-fast) group-open/more:rotate-180"
              />
            </summary>
            <dl
              id={@id <> "-details"}
              class="mt-2 grid gap-1 rounded-md bg-well px-3 py-2.5 text-meta"
            >
              <div
                :for={{term, value} <- details(facts(@view), @view[:now] || DateTime.utc_now())}
                class="flex gap-4"
              >
                <dt class="w-24 shrink-0 text-graphite">{term}</dt>
                <dd class="min-w-0 wrap-anywhere text-ink">
                  <%= if url = term == "PR" && pr_url(@view) do %>
                    <.link
                      href={url}
                      class="inline-flex items-center underline max-desk:min-h-(--o-hit) max-desk:min-w-(--o-hit)"
                    >
                      {value}
                    </.link>
                  <% else %>
                    {value}
                  <% end %>
                </dd>
              </div>
            </dl>
            <div
              :if={@view.pr || pr_action(@view)}
              class="mt-2 flex flex-wrap items-center justify-end gap-2"
            >
              <.button
                :if={@view.pr}
                id={@id <> "-pr-details"}
                type="button"
                size="sm"
                intent={:tertiary}
                phx-click="open_pr_details"
                phx-value-id={@view.pr.id}
              >
                <.icon name="hero-code-bracket-square-mini" class="size-4" /> PR details
              </.button>
              <.button
                :if={pr_action(@view) == :watch}
                id={@id <> "-pr-watch"}
                size="sm"
                class="max-desk:flex-1"
                phx-click="watch_pr"
                phx-value-ticket={@ref}
              >
                <.icon name="hero-eye-mini" class="size-4" />
                Watch PR {"#" <> Integer.to_string(@view.worker.pr_number)}
              </.button>
              <.button
                :if={pr_action(@view) == :unwatch}
                id={@id <> "-pr-unwatch"}
                aria-label={"Stop watching PR ##{@view.worker.pr_number}"}
                size="sm"
                class="max-desk:flex-1"
                phx-click="unwatch_pr"
                phx-value-ticket={@ref}
                phx-value-watch-id={@view.pr && @view.pr.id}
              >
                <.icon name="hero-eye-slash-mini" class="size-4" /> Stop watching
              </.button>
            </div>
          </details>
        </div>
      </div>
    </section>
    """
  end

  @doc """
  The five-stop track, Started to Merged, lit up to the worker's stage. A
  worker that waits on the owner rings its next stop in turn-ink. The four
  stops with a line after them share the width, and Merged takes only its
  own, so it ends flush with the card's right edge.
  """
  attr :id, :string, required: true
  attr :stage, :atom, default: nil
  attr :live?, :boolean, default: false
  attr :waiting?, :boolean, default: false
  attr :compact, :boolean, default: false
  attr :class, :any, default: nil

  def track(assigns) do
    reached = if assigns.stage, do: Enum.find_index(@stages, &(&1 == assigns.stage)), else: -1
    assigns = assign(assigns, stops: Enum.with_index(@stages), reached: reached)

    ~H"""
    <ol
      id={@id}
      data-stage={@stage}
      data-compact={@compact && "true"}
      aria-label={"Track: " <> Workers.stage_label(@stage)}
      class={[if(@compact, do: "grid w-full min-w-0 grid-cols-5", else: "flex"), @class]}
    >
      <li
        :for={{stop, i} <- @stops}
        class={[
          "flex min-w-0 flex-col gap-1.5",
          cond do
            @compact -> nil
            i < 4 -> "flex-1"
            true -> "shrink-0"
          end
        ]}
      >
        <span class="flex items-center" aria-hidden="true">
          <i class={[
            "size-2.5 shrink-0 rounded-round border-2",
            cond do
              i == @reached and @live? -> "border-live bg-raised"
              i <= @reached -> "border-ink bg-ink"
              i == @reached + 1 and @waiting? -> "border-turn-ink bg-raised"
              true -> "border-line-strong bg-raised"
            end
          ]}>
          </i>
          <i
            :if={i < 4}
            class={["h-0.5 flex-1", if(i < @reached, do: "bg-ink", else: "bg-line")]}
          >
          </i>
        </span>
        <span
          data-stop={stop}
          aria-current={i == @reached && "step"}
          class={[
            "truncate text-caption font-semibold",
            @compact && i < 4 && "pr-1",
            cond do
              i == @reached and @live? -> "text-live-ink"
              i <= @reached -> "text-ink"
              true -> "text-graphite"
            end
          ]}
        >
          {Workers.stage_label(stop)}
        </span>
      </li>
    </ol>
    """
  end

  @doc """
  A worker whose session ended on its quota or an expired login, as a turn
  that ended early: what happened and when, and "Run it again on" with the
  allowed profiles as `OnticWeb.ThreadLive.Thread.retry/2` orders them, the refused ones in a
  fold with their reasons, Retry on the picked profile through the
  workers.start path (ontic.workers.turns_ended_early), and Dismiss, which
  marks it stopped (ontic.workers.stop).
  """
  attr :view, :map, required: true
  attr :retry, :map, default: nil
  attr :pick, :string, default: nil

  def quota_object(assigns) do
    session = assigns.view.session
    ref = assigns.view.worker.ticket_ref

    assigns =
      assign(assigns,
        ref: ref,
        id: "worker-" <> ref,
        session: session,
        picked: assigns.retry && Enum.find(assigns.retry.allowed, &(key(&1) == assigns.pick))
      )

    ~H"""
    <section
      id={@id}
      data-state={@view.state}
      data-reason={@session.end_reason}
      aria-label={"Worker " <> @ref}
      class="overflow-hidden rounded-obj border border-line bg-shelf"
    >
      <header class="flex items-center gap-2 border-b border-line px-4 py-2.5">
        <.icon name="hero-exclamation-triangle-micro" class="size-4 text-icon" />
        <b class="flex-1 text-meta font-semibold">
          {@view.worker.title || @ref}
          <span :if={@view.worker.title} class="font-mono font-medium text-graphite">{@ref}</span>
        </b>
        <.lamp kind="stuck" id={@id <> "-lamp"}>
          {if @session.end_reason == :quota, do: "Quota", else: "Login expired"}
        </.lamp>
      </header>
      <div class="grid gap-2.5 px-4 py-3.5">
        <p id={@id <> "-title"} class="text-body font-semibold text-ink">
          <%= if @session.end_reason == :quota do %>
            <.harness_name harness={@session.harness} /> hit its quota {Stamp.at(@session.ended_at)}
          <% else %>
            <.harness_name harness={@session.harness} />'s login expired {Stamp.at(@session.ended_at)}
          <% end %>
        </p>
        <p :if={@session.reset_at} class="text-body-sm text-ink-2">
          The quota resets {Stamp.at(@session.reset_at, @view.now)}.
        </p>
        <p class="text-pretty text-body-sm text-ink-2">
          {@view.worker.title || "The worker"} stopped mid-turn in <code class="break-all font-mono text-meta">{@view.worker.worktree}</code>. A retry starts it again there with a handoff of what it was doing.
        </p>
        <%= case @retry do %>
          <% nil -> %>
            <p class="flex items-center gap-2 text-meta text-graphite">
              <.spinner /> Checking which profiles have headroom
            </p>
          <% retry -> %>
            <div class="grid gap-2">
              <p class="text-caption font-semibold tracking-snug text-graphite">
                Run it again on
              </p>
              <p :if={retry.allowed == []} class="text-meta text-graphite">
                No profile is signed in here.
              </p>
              <form
                :if={retry.allowed != []}
                id={@id <> "-retry-form"}
                phx-change="retry_pick"
                class="grid gap-1.5"
              >
                <input type="hidden" name="ticket" value={@ref} />
                <label
                  :for={p <- retry.allowed}
                  id={@id <> "-retry-" <> key(p)}
                  class={[
                    "flex min-h-(--o-hit) cursor-pointer items-center gap-3 rounded-md border bg-raised px-3 py-2 transition-colors duration-(--o-dur-fast)",
                    if(key(p) == @pick, do: "border-ink", else: "border-line hover:bg-hover")
                  ]}
                >
                  <input
                    type="radio"
                    name="pair"
                    value={key(p)}
                    checked={key(p) == @pick}
                    class="size-4 accent-ink"
                  />
                  <.profile_choice profile={p} />
                </label>
              </form>
              <details
                :if={retry.refused != []}
                id={@id <> "-refused"}
                phx-mounted={JS.ignore_attributes("open")}
                class="group/fold"
              >
                <summary class="flex min-h-(--o-control-sm) cursor-pointer list-none items-center gap-1.5 text-meta font-semibold text-ink-2 [&::-webkit-details-marker]:hidden">
                  <.icon
                    name="hero-chevron-right-micro"
                    class="size-3.5 transition-transform group-open/fold:rotate-90"
                  />
                  {length(retry.refused)} {if length(retry.refused) == 1,
                    do: "profile can't",
                    else: "profiles can't"} run this worker
                </summary>
                <.refusals id={@id} refused={retry.refused} />
              </details>
              <div class="flex flex-wrap justify-end gap-2">
                <.button
                  id={@id <> "-dismiss"}
                  size="sm"
                  intent={:tertiary}
                  phx-click="dismiss"
                  phx-value-ticket={@ref}
                >
                  Dismiss
                </.button>
                <.button
                  navigate={"/chat/" <> @ref}
                  id={@id <> "-open"}
                  size="sm"
                  intent={:tertiary}
                >
                  Open thread
                </.button>
                <.button
                  :if={@picked}
                  id={@id <> "-retry"}
                  size="sm"
                  phx-click="retry"
                  phx-value-ticket={@ref}
                  phx-value-pair={key(@picked)}
                >
                  <.icon name="hero-arrow-path-mini" class="size-4" /> Retry on {@picked.label}
                </.button>
                <.diagnose
                  id={@id <> "-diagnose"}
                  failure={ended_failure(@view, harness_text(@session.harness))}
                  intent={if(@picked, do: :tertiary, else: :secondary)}
                />
              </div>
            </div>
        <% end %>
      </div>
    </section>
    """
  end

  # What a worker's Diagnose sends: a start that failed, or a turn that
  # ended early.
  defp start_failure(%{worker: worker}) do
    %{
      what: "Starting the worker on #{worker.ticket_ref}",
      error: worker.error || "no error recorded",
      at: worker.updated_at,
      records:
        Enum.reject(
          [
            {"ticket", worker.ticket_ref},
            {"worker", worker.id},
            {"board", worker.board},
            {"repo", worker.mode == :prompt && worker.repo},
            {"worktree", worker.worktree}
          ],
          &(elem(&1, 1) in [nil, false])
        ),
      modules: ["Ontic.Workers", "Ontic.Worktrees", "Ontic.Runtime"]
    }
  end

  defp ended_failure(%{worker: worker, session: session}, harness) do
    %{
      what: "The worker on #{worker.ticket_ref}, whose turn on #{harness} ended early",
      error: "The session ended as #{session.end_reason}.",
      at: session.ended_at,
      records: [
        {"ticket", worker.ticket_ref},
        {"session", session.id},
        {"harness session", session.harness_session_id}
      ],
      modules: ["Ontic.Workers", "Ontic.Runtime.Session", "Ontic.Usage"]
    }
  end

  @doc """
  The worker setup object, `#worker-setup` (ontic.workers.setup_picker): a
  Ticket or Ad-hoc brief choice (ontic.workers.prompt_workers), then a
  ticket, or a repo, a title and the brief, then Claude, Codex, Antigravity
  and Grok, each with its model and every profile. A profile that is signed out or
  not installed stays listed, disabled, with the reason. Start worker goes
  through the workers.start path with the owner as the actor.

  With `machines` (this machine first, then the peers), a Machine choice
  says where the worker runs (ontic.workers.setup_machine); a peer out of
  reach is disabled with its reason. A ticket the picked machine's boards
  lack but another's hold says "Found on <machine>." (`suggest`) with
  "Switch to <machine>", which picks that machine on a tap. `duplicate`
  names another machine that already runs a worker on the ticket, and
  Start worker then reads "Start another on <machine>"
  (ontic.workers.cross_host_duplicate).
  """
  attr :form, :map, required: true
  attr :rows, :list, required: true
  attr :found, :any, default: nil
  attr :board, :map, default: nil
  attr :pick, :string, default: nil
  attr :mode, :atom, default: :ticket, values: [:ticket, :prompt]
  attr :repos, :list, default: [], doc: "{name, repo_key} for each listed repo"
  attr :machine, :string, default: nil
  attr :machines, :list, default: [], doc: "%{value, label, disabled, reason} per machine"
  attr :auto, :boolean, default: false, doc: "no machine is named, so Ontic picks one"
  attr :host, :string, default: nil, doc: "the Host for workers, while it is the one picked"
  attr :host_off, :string, default: nil, doc: "the Host for workers when it is out of reach"
  attr :suggest, :string, default: nil, doc: "another machine whose boards hold the ticket"
  attr :duplicate, :map, default: nil, doc: "%{instance} that already runs a worker on it"
  attr :ticket_ref, :string, default: ""

  attr :draft_key, :string, required: true

  def setup_object(assigns) do
    ~H"""
    <section
      id="worker-setup"
      aria-label="New worker"
      data-draft-key={@draft_key}
      class="flex min-h-0 flex-1 flex-col"
    >
      <header class="flex shrink-0 items-center gap-2 border-b border-line bg-tray px-4 py-2.5">
        <.icon name="hero-wrench-micro" class="size-4 text-icon" />
        <b class="flex-1 text-meta font-semibold">New worker</b>
      </header>
      <.form
        for={@form}
        id="worker-setup-form"
        phx-change="setup_change"
        phx-submit="setup_start"
        class="grid min-h-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto overscroll-contain p-4"
      >
        <.segmented
          id="worker-setup-mode"
          label="Start from"
          value={@mode}
          name="mode"
          on_pick="setup_mode"
          options={[%{value: :ticket, label: "Ticket"}, %{value: :prompt, label: "Ad-hoc brief"}]}
        />

        <div :if={@machines != []} id="worker-setup-machine-field">
          <p
            id="worker-setup-machine-label"
            class="mb-2 text-caption font-semibold tracking-snug text-graphite"
          >
            Machine
          </p>
          <.segmented
            id="worker-setup-machine"
            label="Machine"
            value={if @auto, do: OnticWeb.MachineLoad.auto(), else: @host || @machine}
            name="machine"
            on_pick="setup_machine"
            wrap
            options={@machines}
          />
          <p id="worker-setup-machine-note" class="mt-1.5 text-meta text-pretty text-graphite">
            {machine_note(assigns)}
          </p>
        </div>

        <div :if={@mode == :prompt} id="worker-setup-brief-fields" class="grid gap-3">
          <.picker
            field={@form[:repo]}
            id="worker-setup-repo"
            label="Repo"
            prompt="Pick a repo"
            options={@repos}
          />
          <p :if={@repos == []} id="worker-setup-no-repos" class="text-meta text-graphite">
            Ontic has not found your repos yet. Try again in a minute.
          </p>
          <.input
            field={@form[:title]}
            id="worker-setup-title"
            label="Title"
            placeholder="Review the login redirect"
            autocomplete="off"
            phx-debounce="300"
          />
          <.input
            field={@form[:brief]}
            id="worker-setup-brief"
            type="textarea"
            label="Brief"
            rows="6"
            placeholder="What to do, and how you will know it is done."
            phx-debounce="300"
          />
        </div>

        <div :if={@mode == :ticket} class="grid gap-1.5">
          <.input
            field={@form[:ticket_ref]}
            id="worker-setup-ticket"
            label="bw ticket"
            placeholder="bw-5t1"
            autocomplete="off"
            phx-debounce="300"
          />
          <div :if={@found} id="worker-setup-found" class="text-meta text-graphite">
            <%= case @found do %>
              <% %{title: title, board: path} = found -> %>
                <span class="font-semibold text-ink-2">{title}</span>{found_where(found)}
                <span :if={@board && @board.path == path} id="worker-setup-board" class="block">
                  Board {@board.name}
                </span>
                <span
                  :if={@duplicate}
                  id="worker-setup-duplicate"
                  class="mt-1.5 flex items-start gap-1.5 text-ink-2"
                >
                  <.icon
                    name="hero-information-circle-micro"
                    class="mt-0.5 size-4 shrink-0 text-icon"
                  />
                  {@ticket_ref} already has a worker on {@duplicate.instance}.
                </span>
              <% :none when is_binary(@suggest) -> %>
                <span class="flex flex-wrap items-center gap-x-3 gap-y-1.5">
                  <span>Not on {@machine}'s boards. Found on {@suggest}.</span>
                  <.button
                    type="button"
                    id="worker-setup-found-on"
                    intent={:secondary}
                    size="sm"
                    phx-click="setup_machine"
                    phx-value-machine={@suggest}
                  >
                    Switch to {@suggest}
                  </.button>
                </span>
              <% :none -> %>
                Ontic could not find this ticket. Check its ID, or tap Start worker to look for its board.
              <% :loading -> %>
                <span role="status" class="flex items-center gap-2">
                  <.spinner size="sm" /> Finding the ticket
                </span>
              <% {:failed, message} -> %>
                <.failure
                  id="worker-setup-lookup-failed"
                  failure={
                    %{
                      what: "Finding the worker's ticket",
                      error: message,
                      modules: ["Ontic.Workers.Tickets", "Ontic.Bw.CLI"]
                    }
                  }
                >
                  {message}
                  <:retry>
                    <.button type="button" intent={:secondary} phx-click="retry_ticket_lookup">
                      Retry
                    </.button>
                  </:retry>
                </.failure>
            <% end %>
          </div>
        </div>

        <fieldset class="grid gap-3">
          <legend class="mb-2 text-caption font-semibold tracking-snug text-graphite">
            Runs on
          </legend>
          <div
            :for={row <- @rows}
            id={"worker-setup-" <> Atom.to_string(row.key)}
            class="grid gap-1.5 rounded-md border border-line px-3 py-2.5"
          >
            <p class="flex items-baseline justify-between gap-3">
              <.harness_name harness={row.key} class="shrink-0 text-body-sm font-semibold" />
              <span class="min-w-0 wrap-anywhere text-right font-mono text-meta text-graphite">
                {row.model}
              </span>
            </p>
            <div class="flex flex-wrap gap-1.5">
              <label
                :for={p <- row.profiles}
                id={"worker-setup-#{row.key}-#{p.name}"}
                data-allowed={to_string(p.allowed?)}
                class={[
                  "inline-flex min-h-(--o-control-sm) items-center gap-2 rounded-md border px-2.5 text-meta transition-colors duration-(--o-dur-fast) max-desk:min-h-(--o-hit)",
                  cond do
                    not p.allowed? ->
                      "cursor-default border-line text-graphite opacity-60"

                    "#{row.key}:#{p.name}" == @pick ->
                      "cursor-pointer border-ink bg-raised text-ink"

                    true ->
                      "cursor-pointer border-line bg-raised text-ink-2 hover:bg-hover"
                  end
                ]}
              >
                <input
                  type="radio"
                  name="pair"
                  value={"#{row.key}:#{p.name}"}
                  checked={"#{row.key}:#{p.name}" == @pick}
                  disabled={not p.allowed?}
                  class="size-3.5 accent-ink"
                />
                <.profile_tag
                  profile={p.name}
                  account={p.account}
                  domain={setup_profile_domain(p.domain)}
                />
                <span :if={!setup_profile_domain(p.domain)} class="text-graphite">{p.domain}</span>
              </label>
            </div>
            <p
              :for={
                reason <-
                  row.profiles |> Enum.reject(& &1.allowed?) |> Enum.map(& &1.reason) |> Enum.uniq()
              }
              class="text-caption text-graphite"
            >
              {reason}
            </p>
          </div>
        </fieldset>
      </.form>
      <footer class="flex shrink-0 flex-wrap items-center justify-end gap-1 border-t border-line px-3 pt-2 pb-safe-sheet desk:pb-2">
        <.button
          intent={:tertiary}
          type="button"
          id="worker-setup-clear"
          phx-click="clear_setup"
          class="mr-auto"
        >
          Clear
        </.button>
        <.button intent={:tertiary} type="button" id="worker-setup-cancel" phx-click="close_setup">
          Cancel
        </.button>
        <.button
          intent={:primary}
          type="submit"
          id="worker-setup-start"
          class="desk:min-h-(--o-hit)"
          form="worker-setup-form"
          phx-disable-with="Starting…"
        >
          <.icon name="hero-play-mini" class="size-4" />
          {if @mode == :ticket and @duplicate,
            do: "Start another on #{@host || @machine}",
            else: "Start worker"}
        </.button>
      </footer>
    </section>
    """
  end

  defp machine_note(%{auto: true}),
    do:
      "Ontic starts it on the least busy machine that takes work by itself, and here when none does."

  defp machine_note(%{host: "" <> _ = host}),
    do: "#{host} is the Host saved for workers. What it cannot take starts here."

  defp machine_note(%{host_off: "" <> _ = host}),
    do: "#{host} is the Host saved for workers. It is out of reach, so this one starts here."

  defp machine_note(_named), do: "The figure is a machine's load against its cores."

  # Where a found ticket lives: its project here, or a peer's project slug.
  defp found_where(%{project: %{name: name}}), do: " on #{name}."
  defp found_where(%{project_slug: slug}) when is_binary(slug), do: " on #{slug}."
  defp found_where(_found), do: "."

  defp setup_profile_domain("Work"), do: :work
  defp setup_profile_domain("Personal"), do: :personal
  defp setup_profile_domain(_label), do: nil

  @statuses [
    {:running, "running", "running", "rounded-round bg-live"},
    {:idle, "idle", "idle", nil},
    {:waiting, "waiting", "waiting on you",
     "rotate-45 rounded-2xs border-[1.5px] border-turn-ink"},
    {:broken, "stuck", "stuck", "rounded-round bg-stuck"},
    {:over, "over", "merged, stopped or ended", "rounded-round bg-graphite"}
  ]

  def status_key(value) do
    Enum.find_value(@statuses, fn {key, name, _, _} -> name == value && key end)
  end

  @doc "Keep the selected filter available to clear even after its last worker changes state."
  attr :counts, :map, required: true
  attr :selected, :atom, default: nil

  def stats(assigns) do
    options =
      for {key, _, _, _} = option <- @statuses,
          assigns.counts[key] > 0 or assigns.selected == key,
          do: option

    assigns = assign(assigns, :options, options)

    ~H"""
    <div
      :if={@options != []}
      id="workers-stats"
      role="group"
      aria-label="Filter by status"
      class="mb-4 flex gap-2 overflow-x-auto overscroll-contain"
    >
      <.button
        :for={{key, name, label, dot} <- @options}
        id={"workers-stats-" <> name}
        size="sm"
        pressed={@selected == key}
        phx-click="pick_status"
        phx-value-status={name}
        class="shrink-0 tabular-nums max-desk:px-2!"
        aria-label={"#{@counts[key]} #{label}"}
      >
        <i
          :if={dot}
          aria-hidden="true"
          class={["size-2", if(@selected == key, do: "rounded-round bg-current", else: dot)]}
        />
        {@counts[key]} {if key == :over, do: "finished", else: name}
      </.button>
    </div>
    """
  end

  ## Other machines' workers

  @remote_states ~w(starting running idle waiting queued merged stopped failed ended_early ended)a
  @remote_live ~w(starting running idle waiting queued)a

  @doc """
  A worker on another of the owner's machines, `#worker-<instance>--<ref>`
  (ontic.workers.federated_list), read only from that machine's last
  snapshot: its stored mark with the presence its state gives, its
  ticket's title with the ref muted after and the machine's
  `<.instance_tag>`, its state in words (`remote_state_text/3`, with that
  machine's slot count on a queued worker), its live
  Last action, and Open thread, where its title leads too, as on this
  machine's cards. Open session stays beside it when the snapshot names one. A
  machine out of reach dims the card and says so.

  Its actions go to that machine (ontic.workers.remote_operator): Stop on
  a live or queued worker, Start now anyway on a queued one, Retry on
  one that did not start, and Retry and Dismiss on a turn that ended early,
  which says why and the last error when that machine sends them. Each is
  off, with the card's out-of-reach line as its reason, while the machine
  is down. Retry sits beside Diagnose, which stays on.
  """
  attr :worker, :map, required: true
  attr :in_thread, :boolean, default: false
  attr :menu, :boolean, default: false, doc: "whether the page opens a menu for the card"

  attr :line, :string,
    default: nil,
    doc: "the line of a thread it stands for, in the thread that started the worker"

  def remote_worker_object(assigns) do
    %{worker: w, line: line} = assigns
    state = remote_state(w)

    assigns =
      assign(assigns,
        id: if(line, do: "worker-line-" <> line, else: "worker-" <> w.key),
        state: state,
        state_text: failure_text(w[:failure]) || remote_state_text(w.state, w.cap, w.instance),
        error: w[:failure] && w.failure.error,
        tone: Atom.to_string(tone(state)),
        presence: remote_presence(state),
        live?: state in @remote_live,
        started: remote_started(w, state),
        chip: pr_chip(%{pr: w[:watch]}),
        row?: not assigns.in_thread and line == nil,
        # The owner shows this machine what such a worker does, and no more.
        acts?: w[:shared?] != true,
        thread_path: if(!assigns.in_thread, do: Ontic.Fleet.Remote.thread_path(w.instance, w.ref))
      )
      |> then(&assign(&1, :ask, &1.row? && w.session_id && ask(w, state, &1.state_text)))

    ~H"""
    <%!-- On the phone /workers draws a peer's worker as a flat row too: the
         mark, the title, then the machine, the harness and the state on one
         line. The row opens its thread; what they can do to it sits under it
         (docs/design/STYLE.md, Phone rows). --%>
    <section
      id={@id}
      data-state={@state}
      data-instance={@worker.instance}
      aria-label={Ontic.Workers.subject(@worker.ref) <> " on " <> @worker.instance}
      class={[
        "relative overflow-hidden rounded-obj border border-line bg-raised shadow-hairline",
        @worker.down && "opacity-70",
        @row? &&
          "max-desk:overflow-visible max-desk:rounded-none max-desk:border-x-0 max-desk:border-t-0 max-desk:bg-transparent max-desk:shadow-none"
      ]}
    >
      <div class={[
        "grid grid-cols-1 gap-3.5 px-4 pt-4 pb-3.5 desk:px-5",
        @row? && "max-desk:gap-2 max-desk:px-0 max-desk:py-2"
      ]}>
        <header class={["flex items-start gap-3", @row? && "max-desk:min-h-11 max-desk:items-center"]}>
          <.agent_mark
            id={@id <> "-mark"}
            mark={@worker.mark}
            size={40}
            presence={if(@worker.down, do: nil, else: @presence)}
            harness={@worker.harness}
            label={@worker.title}
            class={
              @row? &&
                "max-desk:size-(--o-av-32) max-desk:[&>svg]:size-(--o-av-32) max-desk:[&>[data-badge]]:hidden"
            }
          />
          <div class="min-w-0 flex-1">
            <p class="flex max-w-full flex-wrap items-end gap-x-1.5 gap-y-1 text-body font-semibold text-ink">
              <.link
                :if={@thread_path}
                id={@id <> "-title"}
                navigate={@thread_path}
                data-row-link
                class={[
                  "line-clamp-2 min-w-0 max-desk:after:absolute max-desk:after:inset-0 max-desk:active:after:bg-hover",
                  @state != :waiting && "max-desk:line-clamp-1"
                ]}
              >
                {@worker.title}
              </.link>
              <span
                :if={!@thread_path}
                class={[
                  "line-clamp-2 min-w-0",
                  @row? && @state != :waiting && "max-desk:line-clamp-1"
                ]}
              >
                {@worker.title}
              </span>
              <span class={[
                "shrink-0 pb-0.5 font-mono text-caption font-medium whitespace-nowrap text-graphite",
                @row? && "max-desk:hidden"
              ]}>
                {@worker.ref}
              </span>
            </p>
            <p
              :if={@started}
              id={@id <> "-run"}
              class={["mt-0.5 text-pretty text-meta text-graphite", @row? && "max-desk:hidden"]}
              phx-no-format
            ><.runs_on :if={@worker.runs_on.harness} {@worker.runs_on} period /> {@started}</p>
            <p class={[
              "mt-1 flex flex-wrap items-center gap-2 text-meta text-graphite",
              @row? &&
                "max-desk:mt-0.5 max-desk:flex-nowrap max-desk:gap-1.5 max-desk:whitespace-nowrap"
            ]}>
              <.instance_tag id={@id <> "-instance"} name={@worker.instance} />
              <span :if={@worker.project} class={@row? && "max-desk:hidden"}>
                In {@worker.project}.
              </span>
              <.harness_mark
                :if={@row? && @worker.harness}
                harness={@worker.harness}
                class="size-3.5 desk:hidden"
              />
              <span
                :if={@row?}
                id={@id <> "-meta-state"}
                class={["min-w-0 truncate desk:hidden", tone_ink(tone(@state))]}
              >
                {@state_text}
              </span>
            </p>
          </div>
          <.ask_button
            :if={@ask}
            id={@id <> "-ask"}
            subject={@ask}
            beside={@id}
            class="relative desk:order-last desk:-my-1.5 desk:-mr-2"
          />
          <.row_menu_button
            :if={@menu}
            id={@id <> "-row-menu"}
            class="relative -mr-2.5 desk:hidden"
          />
          <.lamp
            id={@id <> "-state"}
            kind={@tone}
            variant={:text}
            size="body"
            class="pt-0.5 max-desk:hidden"
          >
            {@state_text}
          </.lamp>
        </header>
        <.lamp
          :if={!@row?}
          kind={@tone}
          variant={:text}
          size="body"
          class="self-start desk:hidden"
          aria-hidden="true"
        >
          {@state_text}
        </.lamp>
        <.track
          :if={@worker.pr_number}
          id={@id <> "-track"}
          stage={@worker.stage}
          live?={@state in [:starting, :running, :waiting]}
          waiting?={@state == :waiting}
          class={@row? && "max-desk:hidden"}
        />
        <p
          :if={@chip}
          id={@id <> "-pr"}
          data-pr={@worker.watch.pr_number}
          class={@row? && "max-desk:hidden"}
        >
          <.lamp id={@id <> "-pr-lamp"} kind={@chip.kind} variant={:text}>{@chip.words}</.lamp>
        </p>
        <p
          :if={@worker.last_action}
          id={@id <> "-last"}
          class={["text-body-sm text-ink", @row? && "max-desk:hidden"]}
        >
          <span class="text-graphite">Last action</span> {@worker.last_action}
        </p>
        <p
          :if={@worker[:plan]}
          id={@id <> "-plan"}
          class={["text-body-sm text-graphite", @row? && "max-desk:hidden"]}
        >
          Last turn ·
          <.link
            :if={@thread_path}
            navigate={@thread_path}
            class="text-ink underline-offset-4 hover:underline"
          >
            {@worker.plan}
          </.link>
          <span :if={!@thread_path} class="text-ink">{@worker.plan}</span>
        </p>
        <p
          :if={@error}
          id={@id <> "-error"}
          class="line-clamp-3 text-body-sm break-words text-ink"
        >
          <span class="text-graphite">Last error</span> {@error}
        </p>
        <%!-- What it asks, above the link that covers the row on the phone. --%>
        <div
          :if={@row? && @worker[:waits] not in [nil, []]}
          id={@id <> "-holds"}
          class="relative flex min-w-0 items-center gap-2 rounded-md border border-line bg-canvas px-3 py-2 text-meta"
        >
          <ul class="grid min-w-0 flex-1 gap-1">
            <li :for={title <- @worker.waits} class="font-semibold text-ink wrap-anywhere">
              {title || Ontic.Agents.Presence.word(:waiting)}
            </li>
          </ul>
          <.button
            :if={!@worker.down}
            id={@id <> "-review"}
            type="button"
            size="sm"
            aria-haspopup="dialog"
            phx-click={OnticWeb.QuickAct.open_tokens(["peer:" <> @worker.key], @id <> "-review")}
          >
            Review
          </.button>
        </div>
        <p :if={@worker.down} id={@id <> "-down"} class="text-meta text-graphite">
          {Ontic.Fleet.Reach.away(@worker.instance)} This is how it last looked.
        </p>
        <.live_component
          module={OnticWeb.Components.LinkedWorker}
          id={@id <> "-card"}
          card={@id}
          worker={@worker}
          state={@state}
          live?={@live?}
          acts?={@acts?}
          in_thread={@in_thread}
          line?={@line != nil}
          thread_path={@thread_path}
          failure={@state in [:failed, :ended_early] && remote_failure(@worker, @state)}
        />
      </div>
    </section>
    """
  end

  @doc "The state of a peer's worker, a row of `Ontic.Fleet.Remote.workers/1`."
  @spec remote_state(map()) :: atom()
  def remote_state(%{state: state}),
    do: Enum.find(@remote_states, :queued, &(Atom.to_string(&1) == state))

  defp remote_started(%{started: %{at: at} = started}, state) when at != nil,
    do: started_words(state, started.by, at, started.position, DateTime.utc_now())

  defp remote_started(_older, _state), do: nil

  # Why a peer's worker broke, when its machine says so.
  defp failure_text(%{reason: :crashed}), do: "Crashed"
  defp failure_text(%{reason: :hung}), do: "Stopped answering"
  defp failure_text(%{reason: :quota}), do: "Quota used up"
  defp failure_text(%{reason: :login_expired}), do: "Login expired"
  defp failure_text(%{reason: :host_restarted}), do: "Ended by a restart"
  defp failure_text(_failure), do: nil

  # What the ask window sends the worker about itself. One with no session yet has no thread
  # that takes a message.
  defp ask(%{session: nil}, _state, _assigns), do: nil

  defp ask(%{worker: %{ticket_ref: ref} = worker} = view, state, %{cap: cap, machine: machine}) do
    ask_worker(state, state_text(view, cap, machine), %{
      about: "worker " <> ref,
      title: worker.title,
      link: view[:pr] && PrWatchView.pr_href(view.pr),
      to: %{name: worker.title || Ontic.Workers.subject(ref), slug: ref},
      worker: %{ref: ref}
    })
  end

  defp ask(worker, state, words) do
    ask_worker(state, words, %{
      about: "worker " <> worker.ref,
      title: worker.title,
      to: %{name: worker.title, slug: worker.ref, instance: worker.instance},
      worker: %{ref: worker.ref, instance: worker.instance}
    })
  end

  defp ask_worker(state, words, subject),
    do: Map.merge(subject, %{hint: ask_hint(state), facts: ["State: " <> words]})

  defp ask_hint(state) when state in [:starting, :running], do: "How is this going?"
  defp ask_hint(:waiting), do: "What do you need from me?"
  defp ask_hint(state) when state in [:failed, :ended_early], do: "What went wrong?"
  defp ask_hint(:merged), do: "What did this change?"
  defp ask_hint(_ended_or_idle), do: "What is left to do?"

  @doc "What a peer worker's Diagnose sends: what its machine's snapshot says."
  @spec remote_failure(map(), :failed | :ended_early) :: map()
  def remote_failure(worker, state) do
    {what, error, modules} =
      case state do
        :failed ->
          {"Starting the worker on #{worker.ref} on #{worker.instance}",
           "#{worker.instance} reports the worker did not start.",
           ["Ontic.Workers", "Ontic.Worktrees", "Ontic.Runtime"]}

        :ended_early ->
          {"The worker on #{worker.ref} on #{worker.instance}, whose turn ended early",
           "#{worker.instance} reports the turn ended early.",
           ["Ontic.Workers", "Ontic.Runtime.Session", "Ontic.Usage"]}
      end

    said =
      case worker[:failure] do
        %{why: why, error: line} -> Enum.join([" It #{why}." | List.wrap(line && " " <> line)])
        nil -> ""
      end

    %{
      what: what,
      error: error <> said,
      at: worker.at,
      host: worker.instance,
      records: [{"ticket", worker.ref}, {"session", worker.session_id}],
      modules: modules ++ ["Ontic.Fleet.Remote", "OnticWeb.Peer.OperatorController"]
    }
  end

  @doc """
  A peer worker's state in words, from the state its machine sent: the
  words this machine's workers use, without a span the snapshot does not
  carry, so a running one reads Working as its ring and rail row do. A
  queued one names that machine's slots: "Queued on the remote host, all 4 slots
  busy".
  """
  @spec remote_state_text(String.t() | nil, pos_integer() | nil, String.t()) :: String.t()
  def remote_state_text(state, cap, instance) do
    case state do
      "starting" -> "Starting"
      "running" -> Presence.word(:working)
      "idle" -> Presence.word(:idle)
      "waiting" -> Presence.word(:waiting)
      "queued" when is_integer(cap) -> "Queued on #{instance}, all #{cap} slots busy"
      "queued" -> "Queued on #{instance}"
      "merged" -> "Merged"
      "stopped" -> "Stopped"
      "failed" -> "Did not start"
      "ended_early" -> "Turn ended early"
      _ended -> "Ended"
    end
  end

  @doc "The lamp kind for a peer worker's state."
  @spec remote_lamp(String.t() | nil) :: String.t()
  def remote_lamp(state) do
    @remote_states
    |> Enum.find(:queued, &(Atom.to_string(&1) == state))
    |> tone()
    |> Atom.to_string()
  end

  defp remote_presence(state) when state in [:running, :starting], do: :working
  defp remote_presence(:waiting), do: :waiting
  defp remote_presence(state) when state in [:failed, :ended_early], do: :stuck
  defp remote_presence(_state), do: nil

  ## Words

  @doc """
  What a worker's state reads, top right: "Starting", "Running for 3 h 38 min",
  "Waiting on you for 6 min", "Queued, all 4 slots busy" ("Queued on mini,
  all 4 slots busy" with other machines configured, `machine` naming this
  one), "Merged 07:58",
  "Stopped by Triage PM at 10:14", each span through `duration/1` and each
  time through `Ontic.Stamp`. A span counts time in the current state: a
  running worker from its open turn's start (`turn_start`), a waiting one
  from its oldest hold. An idle worker reads `idle_word/1` with no span,
  since the run line under it says when the worker started.
  """
  @spec state_text(map(), pos_integer(), String.t() | nil) :: String.t()
  def state_text(view, cap, machine \\ nil) do
    case shown(view) do
      :starting ->
        "Starting"

      :running ->
        "Running for #{duration(minutes(view[:turn_start] || view.session.started_at, view.now))}"

      :idle ->
        idle_word(view)

      :waiting ->
        "#{Presence.word(:waiting)} for #{duration(waiting_minutes(view))}"

      :queued when is_binary(machine) ->
        "Queued on #{machine}, all #{cap} slots busy"

      :queued ->
        "Queued, all #{cap} slots busy"

      :merged ->
        "Merged #{Stamp.stamp(view.worker.merged_at, view.now)}"

      :stopped ->
        "Stopped by #{view.stopper || "you"} #{Stamp.at(view.worker.stopped_at, view.now)}"

      :failed ->
        "Did not start"

      :ended_early ->
        "Turn ended early"

      :ended ->
        "Ended #{Stamp.stamp(view.session && view.session.ended_at, view.now)}"
    end
  end

  @doc """
  What an idle worker reads: Merged once its PR merged, PR open while it
  has a PR, else Idle. Its turn ended, so it carries no clock and counts
  nowhere as active (`OnticWeb.ThreadGuard.active_worker?/1`).
  """
  @spec idle_word(map()) :: String.t()
  def idle_word(%{worker: %{stage: :merged}}), do: "Merged"
  def idle_word(%{worker: %{pr_number: n}}) when is_integer(n), do: "PR open"
  def idle_word(_view), do: Presence.word(:idle)

  # Workers reads only a quota or an expired login as a turn that ended
  # early. Presence, which draws the mark's ring and the rail, also counts a
  # crash, a hang and a restart as stuck, so the lamp, the stats line and the
  # failure read those as ended early too, and all four agree.
  defp shown(%{state: :ended, session: %{end_reason: reason}}) do
    if reason in Presence.stuck_ends(), do: :ended_early, else: :ended
  end

  defp shown(%{state: state}), do: state

  @doc """
  Whether a worker's object offers Dismiss: it could not start, or its session
  ended stuck, and nobody has stopped it yet. Dismiss is `Ontic.Workers.dismiss/2`.
  """
  @spec dismissable?(map()) :: boolean()
  def dismissable?(view), do: shown(view) in [:failed, :ended_early]

  # What ended a worker's turn early, on its failure line.
  defp ended_line(%{session: s, now: now}) do
    at = Stamp.at(s.ended_at, now)

    case s.end_reason do
      :host_restarted -> "Ontic restarted #{at} and ended its session."
      :quota -> "Its session hit its quota #{at}."
      :login_expired -> "Its session's login expired #{at}."
      reason -> "Its session #{reason(reason)} #{at}."
    end
  end

  @doc """
  A span of whole minutes as they would say it: "12 min" under an hour,
  "3 h 38 min" under ten hours, "17 h" under two days, then "2 days".
  """
  @spec duration(non_neg_integer()) :: String.t()
  def duration(minutes) when minutes < 60, do: "#{minutes} min"

  def duration(minutes) when minutes < 600 do
    case rem(minutes, 60) do
      0 -> "#{div(minutes, 60)} h"
      m -> "#{div(minutes, 60)} h #{m} min"
    end
  end

  def duration(minutes) when minutes < 2880, do: "#{div(minutes, 60)} h"
  def duration(minutes), do: "#{div(minutes, 1440)} days"

  defp waiting_minutes(%{holds: [%{minutes: m} | _]}), do: m
  defp waiting_minutes(%{session: s, now: now}), do: minutes(s.updated_at, now)

  defp minutes(nil, _now), do: 0
  defp minutes(at, now), do: max(div(DateTime.diff(now, at, :second), 60), 0)

  @doc """
  Where a worker runs, as `<.runs_on>` draws it: its session's harness,
  model, profile and domain, or, before its session starts, what it was
  started with, filled in from the Worker template. A worker Retry moved
  to another harness reads what it starts on, never the session that
  ended (`session_runs?/1`). A view with neither reads its row's own pick.
  """
  @spec worker_runs(map()) :: map()
  def worker_runs(%{runs_on: runs}) when is_map(runs), do: runs

  def worker_runs(%{worker: w} = view) do
    if session_runs?(view) do
      Marks.runs(view.session)
    else
      %{
        harness: Map.get(w, :harness),
        model: Map.get(w, :model),
        profile: Map.get(w, :profile),
        domain: nil
      }
    end
  end

  @doc "Resolves a card's run details using the defaults loaded for the page."
  def worker_runs(%{worker: w} = view, version, domains) do
    if session_runs?(view) do
      Marks.runs(view.session)
    else
      harness = w.harness || (version && version.harness)
      model = w.model || (version && template_model(harness, version))
      profile = w.profile || (version && version.profile)

      %{
        harness: harness,
        model: model,
        profile: profile,
        domain: Ontic.Domains.mapped_domain(domains, {harness, profile}) || :work
      }
    end
  end

  # The template's model on its own harness, else that harness's default,
  # as Ontic.Workers picks it for a start.
  defp template_model(harness, %{harness: harness, model: model}), do: model

  defp template_model(harness, version),
    do: OnticWeb.AgentLive.Grid.model_for(harness, version.model)

  @doc """
  Whether a worker reads where it runs from its session: the one its row
  names, or the newest on its ticket while its row says it started, since
  a rotation or a wake starts a session the row does not name. Retry
  clears the row's session and rewrites its pick at once, so a worker
  queued, starting or failing to launch again reads its new pick, never
  the session that ended.
  """
  @spec session_runs?(map()) :: boolean()
  def session_runs?(%{session: %Ontic.Sessions.Session{id: id}, worker: w}),
    do: id == Map.get(w, :session_id) or Map.get(w, :status) == :started

  def session_runs?(_view), do: false

  @doc ~s(Who started the worker and when, after its run: "Started by Triage PM at 09:00.")
  @spec started(map()) :: String.t()
  def started(view),
    do: started_words(view.state, view.starter, started_at(view), view.position, view.now)

  @doc "When the worker started, or when it came into the queue."
  @spec started_at(map()) :: DateTime.t() | nil
  def started_at(%{state: :queued, worker: w}), do: w.queued_at

  def started_at(%{worker: w, session: s}),
    do: (s && s.started_at) || w.started_at || w.updated_at

  # A linked machine leaves out a starter this one may not know.
  defp started_words(:queued, by, at, position, now),
    do: "Added #{by && "by #{by} "}#{Stamp.at(at, now)}, #{ordinal(position)} in line."

  defp started_words(_state, by, at, _position, now),
    do: "Started #{by && "by #{by} "}#{Stamp.at(at, now)}."

  # The worker's presence, which its mark's ring draws: off once it is
  # queued, merged or stopped, stuck when it could not start, else its
  # session's, as the rail reads it.
  defp presence(%{state: state}) when state in [:queued, :merged, :stopped], do: :off
  defp presence(%{state: :failed}), do: :stuck
  defp presence(%{state: :starting, session: nil}), do: :working
  defp presence(%{session: session, holds: holds}), do: Presence.of(session, length(holds))

  defp ordinal(1), do: "first"
  defp ordinal(2), do: "second"
  defp ordinal(3), do: "third"

  defp ordinal(n) when is_integer(n) do
    suffix =
      cond do
        rem(n, 100) in 11..13 -> "th"
        rem(n, 10) == 1 -> "st"
        rem(n, 10) == 2 -> "nd"
        rem(n, 10) == 3 -> "rd"
        true -> "th"
      end

    "#{n}#{suffix}"
  end

  defp ordinal(_n), do: "waiting"

  # A live worker's Last action from its session's memory; an ended one's
  # from what its record says it reached.
  defp last_line(%{last: {verb, object}}), do: {verb, object}

  defp last_line(%{worker: w, state: state}) when state in [:merged, :stopped, :ended] do
    cond do
      w.stage == :merged and w.pr_number -> {"merged PR", "##{w.pr_number}"}
      w.stage == :pr_open and w.pr_number -> {"opened PR", "##{w.pr_number}"}
      true -> nil
    end
  end

  defp last_line(_view), do: nil

  defp pr_url(%{pr: %{repo_slug: "" <> slug, pr_number: n}, worker: %{pr_number: n}})
       when slug != "",
       do: "https://github.com/#{slug}/pull/#{n}"

  defp pr_url(_view), do: nil

  @doc "What More details says of a worker, as plain values that a linked machine can send."
  @spec facts(map()) :: map()
  def facts(%{worker: w, session: s} = view),
    do: %{
      board: w.board,
      repo: if(w.mode == :prompt, do: w.repo),
      worktree: w.worktree,
      branch: w.ticket_ref,
      stage: w.stage,
      pr: w.pr_number,
      watch: watch_facts(view),
      position: view.position,
      ended: if(s && s.status == :ended, do: ended_label(s.end_reason)),
      waiting: Enum.map(view.holds, & &1.ref),
      worktree_removed_at: w.worktree_removed_at,
      branch_deleted_at: w.branch_deleted_at,
      sessions: length(w.session_ids)
    }

  defp watch_facts(%{pr: %Ontic.PrWatcher.Watch{} = pr}),
    do: Map.take(pr, [:status, :last_checked_at, :error])

  defp watch_facts(_view), do: nil

  @doc "The lines of More details from `facts/1`, each a name and its value."
  @spec details(map(), DateTime.t()) :: [{String.t(), String.t()}]
  def details(facts, now) do
    [
      facts.board && {"Board", facts.board},
      facts.repo && {"Repo", facts.repo},
      facts.worktree && {"Worktree", facts.worktree},
      {"Branch", facts.branch},
      {"Track", Workers.stage_label(facts.stage)},
      facts.pr && {"PR", "##{facts.pr}"},
      facts.watch && {"PR watch", watch_words(facts.watch, now)},
      facts.position && {"Queue", "#{ordinal(facts.position)} in line"},
      facts.ended && {"Why it ended", facts.ended},
      facts.waiting != [] && {"Waiting on", Enum.join(facts.waiting, ", ")},
      facts.worktree_removed_at &&
        {"Cleanup", "Worktree removed #{Stamp.at(facts.worktree_removed_at, now)}"},
      facts.branch_deleted_at &&
        {"Cleanup", "Branch #{facts.branch} deleted #{Stamp.at(facts.branch_deleted_at, now)}"},
      facts.sessions > 0 && {"Sessions", "#{facts.sessions}"}
    ]
    |> Enum.filter(& &1)
  end

  # The PR line under the track: GitHub's most urgent state on the
  # watched PR, or nil when nothing is watched, the PR merged or the
  # watch stopped.
  defp pr_chip(%{pr: %{status: _} = pr}) do
    case pr do
      %{status: :closed} ->
        %{kind: "quiet", words: "PR closed"}

      %{status: status} when status in [:paused, :errored] ->
        %{kind: "stuck", words: "Can't read PR"}

      %{status: :active, mergeable: :conflicting} ->
        %{kind: "stuck", words: "Merge conflict"}

      %{status: :active, checks_state: :failure} ->
        %{kind: "stuck", words: "Checks failing"}

      %{status: :active, review_state: :changes_requested} ->
        %{kind: "turn", words: "Changes requested"}

      %{status: :active, checks_state: :pending} ->
        %{kind: "quiet", words: "Checks running"}

      %{status: :active, checks_state: :success} ->
        %{kind: "live", words: "Checks passing"}

      %{status: :active, review_state: :approved} ->
        %{kind: "live", words: "Approved"}

      %{status: :active} ->
        %{kind: "quiet", words: "Watching PR"}

      _stopped_or_merged ->
        nil
    end
  end

  defp pr_chip(_view), do: nil

  defp pr_action(%{worker: %{pr_number: n, stage: stage}} = view),
    do: pr_action(n, stage, Map.get(view, :pr))

  defp pr_action(_view), do: nil

  @doc "Whether a card offers to watch pull request `n` or to stop its `watch`."
  @spec pr_action(pos_integer() | nil, atom(), map() | nil) :: :watch | :unwatch | nil
  def pr_action(n, stage, watch) when is_integer(n) do
    case watch do
      %{status: :active, pr_number: ^n} -> :unwatch
      _none -> if stage != :merged, do: :watch
    end
  end

  def pr_action(_none, _stage, _watch), do: nil

  defp watch_words(%{status: :active, last_checked_at: at}, now),
    do: "On.#{at && " Last checked #{Stamp.at(at, now)}."}"

  defp watch_words(%{status: :merged}, _now), do: "Ended when the PR merged."
  defp watch_words(%{status: :closed}, _now), do: "Ended when the PR closed."
  defp watch_words(%{status: :stopped}, _now), do: "Off."
  defp watch_words(%{error: error}, _now), do: String.trim_trailing("Paused. #{error}")

  @doc """
  What a started worker's card says of a worktree whose setup named a
  problem, or nil. A worker that failed to start shows its error instead.
  """
  def setup_problem(%{status: :started, setup_log: "" <> problem}) when problem != "",
    do: "Its worktree setup reported a problem: #{String.slice(problem, 0, 300)}"

  def setup_problem(_worker), do: nil

  defp reason(:ended_by_owner), do: "stopped"
  defp reason(:harness_switched), do: "harness switched"
  defp reason(:login_expired), do: "login expired"
  defp reason(:host_restarted), do: "Ontic restarted"
  defp reason(:finished), do: "its session closed"
  defp reason(other), do: to_string(other)

  @doc "The state and the priority of a worker's ticket in words, or nil without one."
  @spec ticket_line(map() | nil) :: String.t() | nil
  def ticket_line(nil), do: nil

  def ticket_line(fields) do
    status = fields["status"] |> TicketComponents.status_word() |> String.downcase()
    priority = TicketComponents.priority(fields)
    "Ticket #{status}" <> if(priority, do: ", P#{priority}", else: "")
  end

  # A worker's state as a text lamp's kind: waiting on the owner is turn,
  # never stuck; red is for one that broke.
  defp tone(state) when state in [:running, :starting], do: :live
  defp tone(:waiting), do: :turn
  defp tone(state) when state in [:failed, :ended_early], do: :stuck
  defp tone(:merged), do: :done
  defp tone(_state), do: :quiet

  defp key(p), do: "#{p.harness}:#{p.profile}"

  # Why a session ended, as the sessions list labels it, except a finished
  # one: a merged worker never reads Finished or Done.
  defp ended_label(:finished), do: "Session closed"

  defp ended_label(reason),
    do:
      Keyword.get(
        OnticWeb.SessionComponents.reasons(),
        reason,
        reason |> to_string() |> String.capitalize()
      )
end
