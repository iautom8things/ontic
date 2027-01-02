defmodule OnticWeb.Components.ScheduleComponents do
  @moduledoc """
  The pieces of /schedules (ontic.web.shell.req.schedules_page): a
  routine's row, a command routine's row, a starter row, an agent watch, a
  PR watch and a line of Ontic's own maintenance, the create and edit sheet
  of a prompt with the parts `OnticWeb.CommandSheet` shares, and the run
  history drawer. Every time reads through `Ontic.Stamp`, every cadence
  through `schedule_phrase/1`, and nothing here reads the database.
  """
  use OnticWeb, :html

  import OnticWeb.Components.CommandComponents, only: [run_strip: 1, state_line: 1]
  import OnticWeb.AskSheet, only: [ask_button: 1]
  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1]
  import OnticWeb.ObjectComponents, only: [ref_after: 1]

  alias Ontic.{Diagnose, Stamp}
  alias Ontic.CommandRoutines.{Routine, Run}
  alias Ontic.Fleet.Remote
  alias Ontic.Schedules.Cadence
  alias OnticWeb.{AskPage, AskSheet, CadenceForm, PrWatchView}
  alias OnticWeb.Components.CommandComponents

  @strip_runs 14

  @doc "A cadence in words on the reader's clock. No cron reads \"Only when started\"."
  @spec schedule_phrase(String.t() | nil) :: String.t()
  defdelegate schedule_phrase(cron), to: CadenceForm, as: :phrase

  @missed "Missed while this machine was off"
  # What earlier releases wrote, here or on a linked machine.
  @missed_before "Missed while this Mac was off"

  ## Sections

  @doc "A section's heading with its count in a quiet badge."
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :count, :integer, default: nil

  def section_head(assigns) do
    ~H"""
    <h2 id={@id} class="flex items-center gap-2 px-1 text-lead font-semibold text-ink">
      {@title}<.badge :if={@count != nil} tone={:quiet}>{@count}</.badge>
    </h2>
    """
  end

  attr :name, :string, required: true
  attr :id, :string, default: nil
  attr :text, :string, required: true
  attr :class, :string, default: "mb-4 px-1"

  @doc "Why a linked machine's rows are not in the lists."
  def linked_note(assigns) do
    ~H"""
    <p
      id={@id || "schedules-linked-" <> @name}
      role="status"
      class={["flex items-start gap-2 text-body-sm text-graphite", @class]}
    >
      <.icon name="hero-server-stack-mini" class="mt-0.5 size-4 shrink-0" />
      <span class="min-w-0 wrap-anywhere">{@text}</span>
    </p>
    """
  end

  attr :linked?, :boolean, default: false, doc: "rows of linked machines stand on the page too"

  @doc "Which zone each clock on the page is in, when a schedule's time is not the reader's."
  def zone_note(assigns) do
    assigns = assign(assigns, words: zone_words())

    ~H"""
    <p :if={@words || @linked?} id="schedules-zones" class="mb-4 px-1 text-body-sm text-graphite">
      {@words} <span :if={@linked?}>A linked machine's schedule keeps that machine's time.</span>
    </p>
    """
  end

  defp zone_words do
    host = Ontic.Ops.LocalZone.name()
    reader = Stamp.preferences().zone

    if reader && !Stamp.same_clock?(host, reader),
      do: "Schedules run on #{host} time. Next runs are shown in #{reader} time."
  end

  slot :inner_block, required: true
  slot :timing, required: true
  slot :actions

  defp row_details(assigns) do
    ~H"""
    <div class="grid min-w-0 grid-cols-1 gap-x-4 gap-y-1 text-meta text-ink-2 wrap-anywhere lg:grid-cols-2">
      <div class="grid min-w-0 grid-cols-1 content-start gap-1">
        {render_slot(@inner_block)}
      </div>
      <div class={[
        "grid min-w-0 grid-cols-1 content-start gap-1 tabular-nums lg:text-right",
        @actions != [] && "lg:col-start-2 lg:row-span-2 lg:row-start-1"
      ]}>
        {render_slot(@timing)}
      </div>
      <div :if={@actions != []} class="flex flex-wrap items-center gap-2">
        {render_slot(@actions)}
      </div>
    </div>
    """
  end

  attr :project, :any, required: true, doc: "its project, nil for none, :unknown when not told"
  attr :at, :any, required: true, doc: "when it was made, nil when not told"
  attr :now, DateTime, required: true

  defp origin(%{project: project, at: at} = assigns) do
    name =
      case project do
        %{name: name} -> name
        nil -> "No project"
        :unknown -> nil
      end

    parts = [name, at && created_words(at, assigns.now)]
    assigns = assign(assigns, words: parts |> Enum.reject(&is_nil/1) |> Enum.join(" · "))

    ~H"""
    <span :if={@words != ""} data-origin title={@at && Stamp.exact(@at)}>{@words}</span>
    """
  end

  defp created_words(at, now),
    do: "Created #{at |> Stamp.local_date() |> Stamp.date(now)}, #{age(DateTime.diff(now, at))}"

  attr :did, :string, required: true, doc: "Ran or Checked"
  attr :times, :integer, required: true, doc: "nil when an older Ontic does not tell"
  attr :since, :any, required: true, doc: "from when it counts, nil for since it was made"
  attr :now, DateTime, required: true

  defp times(assigns) do
    ~H"""
    <span :if={@times not in [nil, 0]} data-times>
      {@did} {if @times == 1, do: "once", else: "#{@times} times"}{if @since,
        do: " since " <> (@since |> Stamp.local_date() |> Stamp.date(@now))}
    </span>
    """
  end

  defp age(seconds) when seconds < 60, do: "just now"
  defp age(seconds) when seconds < 3600, do: "#{div(seconds, 60)} min ago"
  defp age(seconds) when seconds < 86_400, do: hours(div(seconds, 3600)) <> " ago"
  defp age(seconds) when seconds < 172_800, do: "1 day ago"
  defp age(seconds), do: "#{div(seconds, 86_400)} days ago"

  ## Routines

  @doc """
  One routine: its agent's mark, its name with Edit, its domain under All,
  its switch, the cadence and where it lands, its last run and its next.
  `routine` is `%{schedule:, agent:, last:, domain:}`, and one of a linked machine
  names it as `instance`.
  """
  attr :routine, :map, required: true
  attr :focus, :atom, required: true
  attr :now, DateTime, required: true

  def routine_row(assigns) do
    assigns =
      assign(assigns,
        s: assigns.routine.schedule,
        agent: assigns.routine.agent,
        instance: assigns.routine[:instance],
        ask: ask_routine(assigns.routine)
      )

    ~H"""
    <li id={"routine-" <> @s.id} class="flex gap-3 py-3 desk:px-4">
      <.agent_mark mark={@agent.mark} size={24} class="mt-2.5" />
      <div class="grid min-w-0 flex-1 grid-cols-1 gap-1">
        <div class="flex min-w-0 items-center gap-2">
          <div class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-0.5">
            <span class="flex min-w-0 items-center gap-1">
              <span class="line-clamp-2 min-w-0 font-semibold text-ink wrap-anywhere">
                {@s.name}
              </span>
              <.icon_button
                id={"routine-edit-" <> @s.id}
                icon="hero-pencil-mini"
                size="xs"
                label={"Edit " <> @s.name}
                class="shrink-0"
                phx-click="edit"
                phx-value-id={@s.id}
              />
            </span>
            <.instance_tag :if={@instance} name={@instance} variant={:pill} whole />
            <.domain_tag :if={@focus == :all and @routine.domain} domain={@routine.domain} />
          </div>
          <.ask_button
            :if={@ask}
            id={"routine-ask-" <> @s.id}
            subject={@ask}
            beside={"routine-" <> @s.id}
          />
          <.button
            id={"routine-run-" <> @s.id}
            intent={:secondary}
            size="sm"
            class="max-desk:hidden"
            phx-click="run_now"
            phx-value-id={@s.id}
            phx-disable-with="Sending"
          >
            Run now
          </.button>
          <.switch
            id={"routine-switch-" <> @s.id}
            on={@s.enabled}
            label={"Run " <> @s.name <> " on schedule"}
            phx-click="toggle"
            phx-value-id={@s.id}
          />
        </div>
        <.row_details>
          <span>{delivery_words(@agent.name, @s.delivery)}</span>
          <.origin project={@routine.project} at={@s.inserted_at} now={@now} />
          <.last_run
            :if={@routine.last}
            id={"routine-last-" <> @s.id}
            run={@routine.last}
            now={@now}
            instance={@instance}
            schedule={@routine[:remote_id]}
          />
          <:timing>
            <.cadence cron={@s.cron} />
            <.next_run id={"routine-next-" <> @s.id} routine={@s} now={@now} />
            <.times did="Ran" times={@s.runs_count} since={@s.runs_since} now={@now} />
          </:timing>
          <:actions>
            <.button
              id={"routine-run-phone-" <> @s.id}
              intent={:secondary}
              size="sm"
              class="desk:hidden"
              phx-click="run_now"
              phx-value-id={@s.id}
              phx-disable-with="Sending"
            >
              Run now
            </.button>
            <.button
              id={"routine-history-" <> @s.id}
              intent={:tertiary}
              size="sm"
              class="desk:-ml-2.5"
              phx-click="history"
              phx-value-id={@s.id}
            >
              Run history
            </.button>
          </:actions>
        </.row_details>
      </div>
    </li>
    """
  end

  attr :cron, :string, required: true

  defp cadence(assigns) do
    ~H"""
    <span class="text-meta font-semibold text-graphite">
      {schedule_phrase(@cron)}<span
        :if={@cron && Cadence.preset(@cron) == :custom}
        class="ml-1.5 font-mono text-caption text-graphite"
      >{@cron}</span>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :routine, :map, required: true
  attr :now, DateTime, required: true
  attr :paused_by, :string, default: nil, doc: "the name of the agent that paused it"

  defp next_run(assigns) do
    ~H"""
    <span id={@id} data-ink-fact class="min-w-0 text-ink wrap-anywhere">
      {next_words(@routine, @paused_by, @now)}<span
        :if={@routine.enabled && @routine.next_run_at}
        class="ml-1.5 text-caption text-graphite"
      >(<OnticWeb.ThreadComponents.clock
          id={@id <> "-countdown"}
          until={@routine.next_run_at}
        />)</span>
    </span>
    """
  end

  @doc "Where a routine lands, in words: \"Triage PM, in its own thread\"."
  @spec delivery_words(String.t(), atom()) :: String.t()
  def delivery_words(name, :own_thread), do: name <> ", in its own thread"
  def delivery_words(name, :main_chat), do: name <> ", in main chat"

  defp next_words(%{enabled: true, next_run_at: %DateTime{} = at}, _by, now),
    do: "Next " <> Stamp.at(at, now)

  defp next_words(routine, by, _now) do
    paused = if by, do: "Paused by " <> by, else: "Paused"
    if note = Map.get(routine, :pause_note), do: paused <> ": " <> note, else: paused
  end

  ## Command routines

  @doc """
  One command routine (ontic.command_routines.req.page) in the anatomy of
  `routine_row/1`: a terminal icon, its name, which opens its page, Edit, its
  last runs on the desk, Run now or Stop, its switch, its cadence and who hears
  about it, its state in words and its next run. A routine without a cron has
  no switch and no next run.

  `command` is `%{command:, run:, runs:, line:, tells:, paused_by:, domain:}`:
  the routine, its newest run, its last runs, the last line of an open run's
  log, and the names of the agent that hears it (nil for the owner) and of the
  one that paused it. One of a linked machine names it as `instance` and has its
  `remote_id`: its name opens its page over the link, and Diagnose is there.
  """
  attr :command, :map, required: true
  attr :focus, :atom, required: true
  attr :now, DateTime, required: true

  def command_row(assigns) do
    run = assigns.command.run
    state = run && Run.state(run)

    assigns =
      assign(assigns,
        r: assigns.command.command,
        instance: assigns.command[:instance],
        base: linked_path(assigns.command),
        run: run,
        open?: run != nil and Run.open?(run),
        failed?: state in [:failed, :timed_out],
        strip_runs: @strip_runs,
        ask: ask_command(assigns.command, state)
      )

    ~H"""
    <li id={"command-" <> @r.id} class="flex gap-3 py-3 desk:px-4">
      <span class="mt-2.5 grid size-6 shrink-0 place-items-center">
        <.icon name="hero-command-line" class="size-5 text-icon" />
      </span>
      <div class="grid min-w-0 flex-1 grid-cols-1 gap-1">
        <div class="flex min-h-(--o-hit) min-w-0 flex-wrap items-center gap-2">
          <div class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-0.5">
            <span class="flex min-w-0 items-center gap-1">
              <.link
                id={"command-open-" <> @r.id}
                navigate={@base || Routine.path(@r)}
                class="line-clamp-2 min-w-0 font-semibold text-ink wrap-anywhere hover:underline"
              >
                {@r.name}
              </.link>
              <.icon_button
                id={"command-edit-" <> @r.id}
                icon="hero-pencil-mini"
                size="xs"
                label={"Edit " <> @r.name}
                class="shrink-0"
                phx-click="edit_command"
                phx-value-id={@r.id}
              />
            </span>
            <.instance_tag :if={@instance} name={@instance} variant={:pill} whole />
            <.domain_tag :if={@focus == :all and @command.domain} domain={@command.domain} />
          </div>
          <.run_strip
            id={"command-strip-" <> @r.id}
            runs={@command.runs}
            max={@strip_runs}
            base={@base}
            class="max-desk:hidden max-lg:order-last max-lg:basis-full"
          />
          <.ask_button
            :if={@ask}
            id={"command-ask-" <> @r.id}
            subject={@ask}
            beside={"command-" <> @r.id}
          />
          <.run_or_stop routine={@r} run={@run} open={@open?} class="max-desk:hidden" />
          <.switch
            :if={@r.cron}
            id={"command-switch-" <> @r.id}
            on={@r.enabled}
            label={"Run " <> @r.name <> " on schedule"}
            phx-click="toggle_command"
            phx-value-id={@r.id}
          />
        </div>
        <.row_details>
          <span>{tells_words(@command.tells)}</span>
          <.origin project={@command.project} at={@r.inserted_at} now={@now} />
          <.state_line
            id={"command-state-" <> @r.id}
            run={@run}
            now={@now}
            line={@command.line}
          />
          <:timing>
            <.cadence cron={@r.cron} />
            <.next_run
              :if={@r.cron}
              id={"command-next-" <> @r.id}
              routine={@r}
              paused_by={@command.paused_by}
              now={@now}
            />
            <.times did="Ran" times={@r.runs_count} since={@r.runs_since} now={@now} />
          </:timing>
        </.row_details>
        <span class={[
          "flex flex-wrap items-center gap-2",
          (not @failed? or (@instance && not Ontic.Operator.asked_from_here?(@instance))) &&
            "desk:hidden"
        ]}>
          <.run_or_stop
            place="phone-"
            routine={@r}
            run={@run}
            open={@open?}
            class="desk:hidden"
          />
          <.diagnose
            :if={@failed?}
            id={"command-diagnose-" <> @r.id}
            failure={command_failure(@command, @run)}
            there={@instance}
          />
        </span>
      </div>
    </li>
    """
  end

  # A run of a linked machine's row says neither whose it is nor its name.
  defp command_failure(%{instance: _, remote_id: id, command: %{name: name}}, run),
    do: CommandComponents.run_failure(%{run | routine_id: id, name: name})

  defp command_failure(_here, run), do: CommandComponents.run_failure(run)

  @doc "The page of a linked machine's command, or nil for one of this machine."
  @spec linked_path(map()) :: String.t() | nil
  def linked_path(%{instance: name, remote_id: id}), do: Remote.command_path(name, id)
  def linked_path(_here), do: nil

  attr :place, :string, default: "", doc: "tells the phone's button from the desk's"
  attr :routine, Routine, required: true
  attr :run, :any, required: true
  attr :open, :boolean, required: true
  attr :class, :any, required: true

  defp run_or_stop(assigns) do
    ~H"""
    <.button
      :if={!@open}
      id={"command-run-" <> @place <> @routine.id}
      intent={:secondary}
      size="sm"
      class={@class}
      phx-click="run_command"
      phx-value-id={@routine.id}
      phx-disable-with="Starting"
    >
      Run now
    </.button>
    <.button
      :if={@open}
      id={"command-stop-" <> @place <> @routine.id}
      intent={:secondary}
      size="sm"
      class={@class}
      phx-click="stop_command"
      phx-value-run={@run.id}
      disabled={@run.stop_requested_at != nil}
    >
      Stop
    </.button>
    """
  end

  defp tells_words(nil), do: "Tells you on Home"
  defp tells_words(name), do: "Tells " <> name

  attr :id, :string, required: true
  attr :run, :map, required: true
  attr :now, DateTime, required: true
  attr :diagnose, :boolean, default: true
  attr :schedule, :string, default: nil, doc: "its id there, which a linked run does not say"
  attr :at, :boolean, default: true, doc: "says when inside the lamp"
  attr :instance, :string, default: nil, doc: "the linked machine it ran on"

  defp last_run(%{run: %{status: :sent}} = assigns) do
    ~H"""
    <span id={@id} data-ink-fact>
      <%= if @run.thread_id do %>
        <.link navigate={thread_path(@instance, @run.thread_id)} class="hover:underline">
          <.lamp kind="done" variant={:text}>Sent{when_words(@at, @run, @now)}</.lamp>
        </.link>
      <% else %>
        <.lamp kind="done" variant={:text}>Sent{when_words(@at, @run, @now)}</.lamp>
      <% end %>
    </span>
    """
  end

  defp last_run(%{run: %{status: :failed}} = assigns) do
    ~H"""
    <span id={@id} class="flex flex-wrap items-center gap-x-1.5 gap-y-1">
      <.lamp data-ink-fact kind="stuck" variant={:text}>Failed{when_words(@at, @run, @now)}</.lamp>
      <span class="text-ink">{@run.error}</span>
      <.diagnose
        :if={@diagnose}
        id={@id <> "-diagnose"}
        failure={run_failure(@run, @schedule)}
        there={@instance}
      />
    </span>
    """
  end

  defp last_run(%{run: %{status: :skipped}} = assigns) do
    ~H"""
    <span id={@id} class="flex flex-wrap items-center gap-x-1.5 gap-y-1">
      <.lamp data-ink-fact kind="quiet" variant={:text}>Skipped{when_words(@at, @run, @now)}</.lamp>
      <span class="text-ink">{skip_words(@run.error, @instance)}</span>
    </span>
    """
  end

  defp when_words(false, _run, _now), do: ""
  defp when_words(true, run, now), do: " " <> Stamp.at(run.started_at, now)

  defp thread_path(nil, id), do: "/chat/" <> id
  defp thread_path(instance, id), do: Remote.thread_path(instance, id)

  defp skip_words(nil, _instance), do: ""
  defp skip_words(@missed_before, instance), do: skip_words(@missed, instance)
  defp skip_words(@missed, nil), do: @missed <> "."
  defp skip_words(@missed, instance), do: "Missed while #{instance} was off."

  defp skip_words(rule, _instance),
    do: String.trim_trailing(rule, ".") <> ". Edit the routine to pick another agent."

  defp run_failure(run, schedule) do
    Diagnose.failure(
      what: "Sending a routine's prompt",
      error: run.error,
      at: run.started_at,
      records: [{"schedule", schedule || run.schedule_id}, {"schedule run", run.id}],
      modules: ["Ontic.Jobs.ScheduleTick", "Ontic.Watches.Deliver", "Ontic.Schedules"],
      page: "/schedules"
    )
  end

  @doc "A starter routine they can set up in one tap: the routine-row anatomy with Set up."
  attr :starter, :map, required: true
  attr :agent, :map, default: nil

  def starter_row(assigns) do
    ~H"""
    <li id={"starter-" <> @starter.key} class="flex items-center gap-3 py-3 desk:px-4">
      <.agent_mark :if={@agent} mark={@agent.mark} size={24} class="self-start" />
      <div class="grid min-w-0 flex-1 grid-cols-1 gap-0.5">
        <span class="line-clamp-2 min-w-0 font-semibold text-ink">{@starter.name}</span>
        <p class="text-meta text-ink-2 wrap-anywhere tabular-nums">
          {schedule_phrase(@starter.cron)}<span :if={@agent}> · {delivery_words(@agent.name, :own_thread)}</span>
        </p>
      </div>
      <.button
        id={"starter-setup-" <> @starter.key}
        intent={:secondary}
        size="sm"
        phx-click="starter"
        phx-value-key={@starter.key}
      >
        Set up
      </.button>
    </li>
    """
  end

  ## Agent watches

  @doc """
  One agent watch: its target's mark, its label, when it runs, its stop
  condition, Open thread and Stop timer. `watch` is `%{watch:, name:,
  mark:, path:}`, with the linked machine it runs on as `instance`.
  """
  attr :watch, :map, required: true
  attr :focus, :any, required: true
  attr :now, DateTime, required: true

  def watch_row(assigns) do
    watch = assigns.watch.watch
    timing = watch_timing(watch)
    assigns = assign(assigns, w: watch, timing: timing, ask: ask_watch(assigns.watch, timing))

    ~H"""
    <li id={"watch-" <> @w.id} class="flex gap-3 py-3 desk:px-4">
      <.agent_mark mark={@watch.mark} size={24} class="mt-0.5" />
      <div class="grid min-w-0 flex-1 grid-cols-1 gap-1">
        <div class="flex min-w-0 items-start gap-2">
          <div class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-0.5">
            <span class="line-clamp-2 min-w-0 font-semibold text-ink wrap-anywhere">{@w.label}</span>
            <.instance_tag :if={@watch[:instance]} name={@watch.instance} variant={:pill} whole />
            <.domain_tag :if={@focus == :all and @w.domain} domain={@w.domain} />
            <.lamp :if={@w.status == :paused} kind="turn" variant={:text} data-ink-fact>Paused</.lamp>
          </div>
          <.ask_button
            :if={@ask}
            id={"watch-ask-" <> @w.id}
            subject={@ask}
            beside={"watch-" <> @w.id}
            class="-my-1.5"
          />
        </div>
        <.row_details>
          <span>{@watch.name}</span>
          <.origin project={@watch.project} at={@w.inserted_at} now={@now} />
          <span :if={@w.stop_condition}>Until {@w.stop_condition}.</span>
          <:timing>
            <span :if={@timing.cadence} class="text-meta font-semibold text-graphite">
              {@timing.cadence}
            </span>
            <span class="text-ink" data-ink-fact>
              {@timing.detail}<span
                :if={@w.status == :active && @w.next_run_at}
                class="ml-1 text-caption whitespace-nowrap text-graphite"
              >(<OnticWeb.ThreadComponents.clock
                  id={"watch-countdown-" <> @w.id}
                  until={@w.next_run_at}
                />)</span>
            </span>
          </:timing>
          <:actions>
            <.button
              :if={@watch.path}
              id={"watch-open-" <> @w.id}
              intent={:tertiary}
              size="sm"
              class="-ml-2.5"
              navigate={@watch.path}
            >
              Open thread
            </.button>
            <.button
              :if={@w.status == :paused}
              id={"watch-keep-" <> @w.id}
              intent={:secondary}
              size="sm"
              phx-click="keep_watch"
              phx-value-id={@w.id}
            >
              Keep timer
            </.button>
            <.button
              id={"watch-stop-" <> @w.id}
              intent={:tertiary}
              size="sm"
              phx-click="stop_watch"
              phx-value-id={@w.id}
            >
              Stop timer
            </.button>
          </:actions>
        </.row_details>
      </div>
    </li>
    """
  end

  def watch_when(watch) do
    %{cadence: cadence, detail: detail} = watch_timing(watch)
    if cadence, do: cadence <> ". " <> detail, else: detail
  end

  defp watch_timing(%{kind: :timer, next_run_at: at}),
    do: %{cadence: nil, detail: "Runs once #{Stamp.at(at)}."}

  defp watch_timing(watch) do
    slows = if watch.backoff == :none, do: "", else: ", slowing after each run"
    runs = Ontic.Watches.progress(watch, watch.runs_count)

    if watch.status == :paused do
      %{cadence: nil, detail: "Paused after a quiet week. #{runs} runs done."}
    else
      wait = Ontic.Watches.wait(watch, watch.runs_count + 1)

      quiet =
        if watch.quiet_streak >= 3 and wait > watch.interval_seconds,
          do: " Slowed to every #{every(wait)}.",
          else: ""

      next =
        case watch.held do
          :budget -> "held by your daily limit. Checks again #{Stamp.at(watch.next_run_at)}"
          _free -> "next #{Stamp.at(watch.next_run_at)}"
        end

      today =
        case Ontic.Watches.Governance.wakes_today(watch) do
          0 -> ""
          1 -> " 1 wake today."
          n -> " #{n} wakes today."
        end

      %{
        cadence: "Every #{every(watch.interval_seconds)}#{slows}",
        detail: "#{runs} runs done, #{next}.#{today}#{quiet}"
      }
    end
  end

  defp every(604_800), do: "week"
  defp every(86_400), do: "day"
  defp every(3600), do: "hour"
  defp every(seconds) when rem(seconds, 3600) == 0, do: "#{div(seconds, 3600)} hours"

  defp every(seconds) when seconds >= 3600,
    do: "#{hours(div(seconds, 3600))} #{div(rem(seconds, 3600), 60)} min"

  defp every(seconds) when rem(seconds, 60) == 0, do: "#{div(seconds, 60)} min"
  defp every(seconds), do: "#{seconds} seconds"

  defp hours(1), do: "1 hour"
  defp hours(n), do: "#{n} hours"

  ## PR watches

  @doc """
  One PR watch: the title, then the repo and number muted, what GitHub
  last said, what wakes the agent, when it last checked, and Stop
  watching. `pr` is `%{watch:, title:, mark:}`, with the linked machine that
  watches it as `instance`.
  """
  attr :pr, :map, required: true
  attr :focus, :any, required: true
  attr :now, DateTime, required: true

  def pr_row(assigns) do
    w = assigns.pr.watch
    failing? = w.checks_state == :failure
    errored? = w.status in [:paused, :errored] or (is_binary(w.error) and w.error != "")

    summary =
      Ontic.PrWatcher.summary(%{
        checks: if(failing?, do: nil, else: w.checks_state),
        review: w.review_state,
        mergeable: w.mergeable
      })

    assigns =
      assign(assigns,
        w: w,
        failing?: failing?,
        errored?: errored?,
        summary: summary,
        pr_href: PrWatchView.pr_href(w),
        ask: ask_pr(assigns.pr, if(failing?, do: "Checks failing. #{summary}", else: summary))
      )

    ~H"""
    <li id={"pr-watch-" <> @w.id} class="flex gap-3 py-3 desk:px-4">
      <.agent_mark mark={@pr.mark} size={24} class="mt-0.5" />
      <div class="grid min-w-0 flex-1 grid-cols-1 gap-1">
        <div class="flex min-w-0 items-start gap-2">
          <p class="line-clamp-2 min-w-0 flex-1 wrap-anywhere">
            <span class="font-semibold text-ink">{@pr.title}</span>
            <.ref_after ref={"#{@w.repo_slug} ##{@w.pr_number}"} />
          </p>
          <.ask_button
            :if={@ask}
            id={"pr-watch-ask-" <> @w.id}
            subject={@ask}
            beside={"pr-watch-" <> @w.id}
            class="-my-1.5"
          />
        </div>
        <div :if={@pr[:instance] || (@focus == :all && @w.domain)} class="flex flex-wrap gap-2">
          <.instance_tag :if={@pr[:instance]} name={@pr.instance} variant={:pill} whole />
          <.domain_tag :if={@focus == :all and @w.domain} domain={@w.domain} />
        </div>
        <.lamp :if={@errored? && @pr[:instance]} kind="stuck" variant={:text} data-ink-fact>
          {pr_error_words(@w)}
        </.lamp>
        <.failure
          :if={@errored? && !@pr[:instance]}
          id={"pr-watch-failure-" <> @w.id}
          failure={pr_failure(@w)}
          class="my-0.5"
        >
          {pr_error_words(@w)}
        </.failure>
        <div
          :if={!@errored? && (@failing? || @summary != "")}
          class="flex flex-wrap items-center gap-x-1.5 gap-y-1 text-body-sm text-ink-2"
        >
          <.lamp :if={@failing?} kind="stuck" variant={:text} data-ink-fact>Checks failing</.lamp>
          <span :if={@summary != ""} data-ink-fact>{@summary}</span>
        </div>
        <.row_details>
          <span>{wakes(@w.wake_on)}</span>
          <.origin project={@pr.project} at={@w.inserted_at} now={@now} />
          <:timing>
            <span :if={@w.last_checked_at} class="text-meta font-semibold text-graphite" data-ink-fact>
              Last checked {Stamp.at(@w.last_checked_at, @now)}
            </span>
            <span :if={@w.status == :active && @w.next_check_at}>
              Next check {Stamp.at(@w.next_check_at, @now)}
              <span class="text-caption whitespace-nowrap text-graphite">
                (<OnticWeb.ThreadComponents.clock
                  id={"pr-countdown-" <> @w.id}
                  until={@w.next_check_at}
                />)
              </span>
            </span>
            <.times did="Checked" times={@w.checks_count} since={@w.checks_since} now={@now} />
          </:timing>
        </.row_details>
        <div class="-ml-2.5 flex flex-wrap items-center gap-2">
          <.button
            :if={@pr[:path]}
            id={"pr-watch-open-" <> @w.id}
            intent={:tertiary}
            size="sm"
            navigate={@pr.path}
          >
            Open thread
          </.button>
          <.button
            id={"pr-watch-github-" <> @w.id}
            intent={:tertiary}
            size="sm"
            href={@pr_href}
            target="_blank"
            rel="noopener noreferrer"
          >
            Open pull request
          </.button>
          <.button
            id={"pr-watch-stop-" <> @w.id}
            intent={:tertiary}
            size="sm"
            phx-click="stop_pr_watch"
            phx-value-id={@w.id}
          >
            Stop watching
          </.button>
        </div>
      </div>
    </li>
    """
  end

  defp pr_error_words(%{error: err}) when is_binary(err) and err != "", do: err
  defp pr_error_words(%{status: :paused}), do: "GitHub could not find this pull request."
  defp pr_error_words(_), do: "Could not check this pull request on GitHub."

  defp pr_failure(watch) do
    Diagnose.failure(
      what: "Polling pull request #{watch.repo_slug} ##{watch.pr_number}",
      error: pr_error_words(watch),
      at: watch.last_checked_at || watch.updated_at || DateTime.utc_now(),
      records: [{"pr_watch", watch.id}],
      modules: ["Ontic.PrWatcher", "Ontic.PrWatcher.Poller", "Ontic.Jobs.PrWatchPoll"],
      page: "/schedules"
    )
  end

  @wake_words %{
    "checks_failed" => "failing checks",
    "changes_requested" => "changes requested",
    "merge_conflict" => "conflicts",
    "checks_passed" => "passing checks",
    "approved" => "an approval"
  }

  defp wakes(wake_on) do
    case wake_on |> Enum.map(&Map.get(@wake_words, &1)) |> Enum.reject(&is_nil/1) do
      [] -> "Wakes on nothing."
      words -> "Wakes on " <> sentence(words) <> "."
    end
  end

  defp sentence([one]), do: one
  defp sentence(words), do: Enum.join(Enum.drop(words, -1), ", ") <> " and " <> List.last(words)

  ## Asking about the page or a row

  @doc "A row of `/schedules` as one line of text, for a question about the page."
  @spec row_text(map(), DateTime.t()) :: String.t()
  def row_text(%{schedule: s, agent: agent, last: last} = row, now) do
    AskPage.line([
      "Routine: " <> s.name,
      row_project(row),
      switched(s.enabled),
      schedule_phrase(s.cron),
      if(last,
        do: "Last run: #{last.status} #{Stamp.at(last.started_at, now)}",
        else: "Not run yet"
      ),
      "Owner: " <> agent.name,
      row_machine(row)
    ])
  end

  def row_text(%{command: r, run: run} = row, now) do
    last = run && "#{run |> Run.state() |> to_string() |> String.replace("_", " ")}"

    AskPage.line([
      "Routine that runs a command: " <> r.name,
      row_project(row),
      switched(r.enabled),
      schedule_phrase(r.cron),
      if(run, do: "Last run: #{last} #{Stamp.at(run.started_at, now)}", else: "Not run yet"),
      "Tells: " <> (row.tells || "the owner of this machine"),
      row_machine(row)
    ])
  end

  def row_text(%{watch: %{label: label} = w} = row, _now) do
    timing = watch_timing(w)

    AskPage.line([
      "Timer: " <> label,
      row_project(row),
      "State: #{w.status}",
      timing.cadence,
      timing.detail,
      "Owner: " <> row.name,
      row_machine(row)
    ])
  end

  def row_text(%{watch: w} = row, now) do
    AskPage.line([
      "Pull request watch: #{w.repo_slug} ##{w.pr_number}",
      row_project(row),
      "State: #{w.status}",
      "Checks: #{w.checks_state || "unknown"}",
      w.last_checked_at && "Checked: " <> Stamp.at(w.last_checked_at, now),
      "Owner: " <> (row[:name] || row.title),
      row_machine(row)
    ])
  end

  defp row_project(%{project: %{name: name}}), do: "Project: " <> name
  defp row_project(%{project: nil}), do: "Project: none"
  defp row_project(_older), do: nil

  defp row_machine(row), do: "Machine: " <> (row[:instance] || Ontic.Instances.name())

  defp switched(true), do: "State: on"
  defp switched(_off), do: "State: off"

  # The thread of the last run knows what it did, so it answers for the routine. Before the
  # first run its agent does. An older linked machine names neither.
  defp ask_routine(%{schedule: s, agent: agent, last: last} = row) do
    if slug = (last && last.thread_id) || agent[:slug] do
      failed? = last != nil and last.status == :failed

      %{
        about: "routine #{s.name}",
        hint:
          if(failed?, do: "What went wrong in the last run?", else: "What did the last run find?"),
        facts: [
          "Runs: " <> schedule_phrase(s.cron) <> if(s.enabled, do: "", else: ", switched off"),
          if(last,
            do: "Last run: #{last.status} #{Stamp.at(last.started_at)}",
            else: "Not run yet"
          )
        ],
        to: %{name: agent.name, slug: slug, instance: row[:instance]}
      }
    end
  end

  # One that tells the owner has no agent, so a new thread in its project takes the question.
  # An older linked machine names whom it tells and not where that agent is, so nobody is asked.
  defp ask_command(%{command: r, asks: asks, project: project} = row, state)
       when asks != nil or (is_map(project) and row.tells == nil) do
    %{
      about: "routine #{r.name}",
      hint:
        if(state in [:failed, :timed_out],
          do: "What went wrong in the last run?",
          else: "What did the last run find?"
        ),
      facts: [
        "Runs: " <> schedule_phrase(r.cron) <> if(r.enabled, do: "", else: ", switched off"),
        if(state, do: "Last run: " <> String.replace("#{state}", "_", " "), else: "Not run yet")
        | List.wrap(row.line && "Last line: " <> row.line)
      ],
      to: Map.put(asks || %{}, :instance, row[:instance]),
      project: if(is_map(project), do: project.slug),
      domain: r.domain
    }
  end

  defp ask_command(_row, _state), do: nil

  defp ask_watch(%{watch: w} = row, timing) do
    if to = AskSheet.receiver(row.name, row.path) do
      %{
        about: "timer #{w.label}",
        hint: "What are you waiting for?",
        facts:
          Enum.reject(
            [timing.cadence, timing.detail, w.stop_condition && "Until #{w.stop_condition}"],
            &is_nil/1
          ),
        to: to
      }
    end
  end

  defp ask_pr(%{watch: w} = row, state) do
    if to = AskSheet.receiver(row[:name] || row.title, row[:path]) do
      ref = "#{w.repo_slug} ##{w.pr_number}"

      %{
        about: "pull request " <> ref,
        title: if(row.title != ref and row[:instance] == nil, do: row.title),
        link: PrWatchView.pr_href(w),
        hint: "What is holding this up?",
        facts: if(state in [nil, ""], do: [], else: ["State: " <> state]),
        to: to,
        worker: if(w.target_kind == :worker, do: %{ref: w.target_ref, instance: row[:instance]})
      }
    end
  end

  ## Maintenance

  @doc """
  One line of Ontic's own nightly work: its name, cadence and last result. One of a linked machine
  names it as `instance`, and its key there as `job`.
  """
  attr :row, :map, required: true
  attr :now, DateTime, required: true

  def maintenance_row(assigns) do
    row = assigns.row
    assigns = assign(assigns, instance: row[:instance], job: row[:job] || row.key)

    ~H"""
    <li id={"maintenance-" <> @row.key} class="grid grid-cols-1 gap-1 py-3 desk:px-4">
      <div class="flex flex-col gap-x-3 desk:flex-row desk:items-baseline desk:justify-between">
        <span class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5">
          <span class="font-semibold text-ink">{@row.name}</span>
          <.instance_tag :if={@instance} name={@instance} variant={:pill} whole />
        </span>
        <span class="text-meta font-semibold text-graphite tabular-nums desk:text-right">
          {Ontic.Schedules.cadence(@row.cron)}
        </span>
      </div>
      <%= case @row.status do %>
        <% :done -> %>
          <.lamp kind="done" variant={:text}>Last ran {Stamp.at(@row.at, @now)}</.lamp>
        <% :stuck -> %>
          <span class="flex flex-wrap items-center gap-x-1.5 gap-y-1 text-body-sm">
            <.lamp kind="stuck" variant={:text}>
              {if @job == "backup", do: "Last ran", else: "Failed"} {Stamp.at(@row.at, @now)}
            </.lamp>
            <span class="text-ink">{@row.error}</span>
            <.diagnose
              id={"maintenance-" <> @row.key <> "-diagnose"}
              failure={maintenance_failure(@row)}
              there={@instance}
            />
          </span>
        <% _none -> %>
          <span :if={@job == "protocol"} class="text-body-sm text-ink-2">
            Not checked since Ontic started
          </span>
          <span :if={@job == "backup"} class="text-body-sm text-ink-2">No backup yet</span>
      <% end %>
    </li>
    """
  end

  defp maintenance_failure(row),
    do:
      Diagnose.failure(
        what: row.name,
        error: row[:detail] || row.error,
        at: row.at,
        modules: [
          "Ontic.Canary",
          "Ontic.Jobs.ProtocolCanary",
          "Ontic.Jobs.Backup",
          "Ontic.Schedules"
        ],
        page: "/schedules"
      )

  ## The sheet

  @doc "The head of either routine's sheet: its title and Close."
  attr :id, :string, required: true, doc: "prefixes the ids: schedule or command"
  attr :new, :boolean, required: true
  attr :close, :any, required: true, doc: "the event or JS the X sends"

  def sheet_head(assigns) do
    ~H"""
    <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
      <h2 id={@id <> "-sheet-title"} class="min-w-0 flex-1 text-body font-semibold text-ink">
        {if @new, do: "New schedule", else: "Edit schedule"}
      </h2>
      <.icon_button
        id={@id <> "-sheet-close"}
        icon="hero-x-mark"
        label="Close"
        phx-click={@close}
        class="-my-2 -mr-2"
      />
    </header>
    """
  end

  @doc """
  The machine a new routine runs on, in the form under `id`, whose change carries `machine`, "" for
  this one. It draws nothing without a linked machine. One where nothing can be written now has its
  sentence below, and `note` says why the picked one offers nothing.
  """
  attr :id, :string, required: true
  attr :value, :string, required: true
  attr :machines, :list, required: true, doc: "`OnticWeb.LinkedScheduleEdits.machines/0`"
  attr :note, :string, default: nil

  def machine_pick(assigns) do
    ~H"""
    <div :if={@machines != []} class="grid min-w-0 gap-1.5">
      <.picker
        id={@id <> "-machine"}
        name={@id <> "[machine]"}
        value={@value}
        label="Machine"
        options={[
          {"This one, #{Ontic.Instances.name()}", ""}
          | for({name, nil} <- @machines, do: {name, name})
        ]}
        class={nil}
      />
      <p
        :for={why <- for({_name, "" <> _ = why} <- @machines, do: why) ++ List.wrap(@note)}
        class="text-meta text-graphite wrap-anywhere"
      >
        {why}
      </p>
    </div>
    """
  end

  @doc "What runs: a prompt or a command. `fixed` keeps the kind of a routine that exists."
  attr :id, :string, required: true
  attr :value, :string, required: true, values: ~w(prompt command)
  attr :fixed, :boolean, required: true
  attr :rest, :global

  def what_runs(assigns) do
    ~H"""
    <div class="grid gap-1.5">
      <span class="text-meta font-semibold text-ink-2">What runs</span>
      <.segmented
        id={@id}
        label="What runs"
        value={@value}
        name="kind"
        on_pick="pick_kind"
        options={
          for {value, label} <- [{"prompt", "A prompt"}, {"command", "A command"}],
              do: %{value: value, label: label, disabled: @fixed and value != @value}
        }
        {@rest}
      />
    </div>
    """
  end

  @doc """
  When a routine runs: the cadence, its time, day, minute or expression, and
  the next three runs, from `OnticWeb.CadenceForm`. A pick sends
  `pick_cadence`, and the fields go with the form under `id`. `started` adds
  Only when started, which a command alone can be.
  """
  attr :id, :string, required: true, doc: "the form's name, which prefixes the ids"
  attr :params, :map, required: true
  attr :preview, :any, required: true, doc: "what `CadenceForm.preview/2` answers"
  attr :started, :boolean, default: false
  attr :rest, :global
  slot :inner_block, doc: "a line under the preview of a routine with a time"

  def when_field(assigns) do
    ~H"""
    <div class="grid grid-cols-1 gap-2">
      <span class="text-meta font-semibold text-ink-2">When</span>
      <input type="hidden" name={@id <> "[preset]"} value={@params["preset"]} />
      <.segmented
        id={@id <> "-cadence"}
        label="How often"
        value={@params["preset"]}
        name="preset"
        on_pick="pick_cadence"
        size="sm"
        wrap
        options={
          [
            %{value: "daily", label: "Daily"},
            %{value: "weekdays", label: "Weekdays"},
            %{value: "weekly", label: "Weekly"},
            %{value: "hourly", label: "Hourly"},
            %{value: "custom", label: "Custom"}
          ] ++ if(@started, do: [%{value: "started", label: "Only when started"}], else: [])
        }
        {@rest}
      />
      <div
        :if={@params["preset"] in ~w(daily weekdays weekly hourly)}
        class="flex flex-wrap gap-3"
      >
        <.picker
          :if={@params["preset"] == "weekly"}
          id={@id <> "-day"}
          name={@id <> "[day]"}
          label="Day"
          value={@params["day"]}
          options={Enum.with_index(Cadence.days(), &{&1, to_string(&2)})}
          class="mb-2 w-36"
        />
        <div :if={@params["preset"] != "hourly"} class="w-36">
          <.time_field
            id={@id <> "-time"}
            name={@id <> "[time]"}
            label="Time"
            value={@params["time"]}
          />
        </div>
        <.input
          :if={@params["preset"] == "hourly"}
          id={@id <> "-minute"}
          name={@id <> "[minute]"}
          type="number"
          min="0"
          max="59"
          label="Minute past the hour"
          value={@params["minute"]}
        />
      </div>
      <div :if={@params["preset"] == "custom"} class="grid gap-1">
        <.input
          id={@id <> "-cron"}
          name={@id <> "[cron]"}
          label="Schedule"
          value={@params["cron"]}
          class="font-mono"
          autocomplete="off"
        />
        <p class="text-meta text-graphite">Minute, hour, day, month, weekday.</p>
      </div>
      <p :if={@preview == :started} id={@id <> "-started"} class="text-meta text-graphite">
        It runs when you or an agent starts it.
      </p>
      <div
        :if={@preview != :started}
        id={@id <> "-preview"}
        class="grid gap-0.5 rounded-md bg-well px-3 py-2 text-body-sm"
      >
        <%= case @preview do %>
          <% {:ok, phrase, runs} -> %>
            <span class="font-semibold text-ink">{phrase}</span>
            <span
              :if={words = zone_words()}
              class="text-meta text-graphite wrap-anywhere"
            >
              {words}
            </span>
            <span class="text-ink-2">Next: {Enum.join(runs, " · ")}</span>
          <% {:error, message} -> %>
            <.refusal id={@id <> "-cron-error"} class="-mx-3 -my-2">{message}</.refusal>
        <% end %>
      </div>
      <p
        :if={@inner_block != [] && match?({:ok, _phrase, _runs}, @preview)}
        class="text-meta text-graphite"
      >
        {render_slot(@inner_block)}
      </p>
    </div>
    """
  end

  @doc """
  A chat agent's pick as a `<.menu>` of marked agents with their domain tags,
  shaped as a field. A pick sends `pick_agent` with `agent_id`. `owner` leads
  the list with the owner, whose id is empty.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true, doc: "names the list"
  attr :agents, :list, required: true
  attr :value, :string, required: true
  attr :owner, :string, default: nil, doc: "the owner's words, such as \"Me, on Home\""
  attr :target, :any, default: nil

  def agent_pick(assigns) do
    assigns = assign(assigns, agent: Enum.find(assigns.agents, &(&1.id == assigns.value)))

    ~H"""
    <.menu id={@id} label={@label} class="*:last:right-auto *:last:left-0">
      <:trigger
        label={@label <> ": " <> agent_words(@agent, @owner)}
        class="flex h-(--o-control) w-full min-w-0 items-center gap-2 rounded-md border border-edge bg-raised pr-2 pl-3 text-body-sm hover:bg-hover aria-expanded:bg-hover max-desk:h-12"
      >
        <.agent_mark :if={@agent} mark={@agent.mark} size={20} />
        <.who :if={!@agent && @owner} actor={:owner} size={20} />
        <span class="min-w-0 flex-1 truncate text-left text-ink">{agent_words(@agent, @owner)}</span>
      </:trigger>
      <:item
        :if={@owner}
        id={@id <> "-owner"}
        value=""
        checked={!@agent}
        on_pick={JS.push("pick_agent", value: %{agent_id: ""}, target: @target)}
      >
        <span class="flex min-w-0 items-center gap-2">
          <.who actor={:owner} size={20} />
          <span class="min-w-0 flex-1 truncate">{@owner}</span>
        </span>
      </:item>
      <:item
        :for={a <- @agents}
        id={@id <> "-" <> a.slug}
        value={a.id}
        checked={a.id == @value}
        on_pick={JS.push("pick_agent", value: %{agent_id: a.id}, target: @target)}
      >
        <span class="flex min-w-0 items-center gap-2">
          <.agent_mark mark={a.mark} size={20} />
          <span class="min-w-0 flex-1 truncate">{a.name}</span>
          <.domain_tag :if={a.domain} domain={a.domain} />
        </span>
      </:item>
    </.menu>
    """
  end

  defp agent_words(nil, owner), do: owner || "Pick an agent"
  defp agent_words(agent, _owner), do: agent.name

  @doc "Where an agent takes a routine: its own thread or the main chat. A pick sends `pick_delivery`."
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :help, :string, required: true
  attr :rest, :global

  def delivery_pick(assigns) do
    ~H"""
    <div class="grid gap-2">
      <span class="text-meta font-semibold text-ink-2">{@label}</span>
      <.segmented
        id={@id}
        label={@label}
        value={@value}
        name="delivery"
        on_pick="pick_delivery"
        options={[
          %{value: "own_thread", label: "Its own thread"},
          %{value: "main_chat", label: "Main chat"}
        ]}
        {@rest}
      />
      <p class="text-meta text-graphite">{@help}</p>
    </div>
    """
  end

  @doc """
  The create and edit sheet of a prompt over the page: what runs, name, agent,
  when, a preview of the next three runs, where it lands and the prompt.
  `sheet` holds the form, the draft params, the agents, the preview, any
  refusal, a secret a save found and the id of the sheet it took over from. A command's sheet is
  `OnticWeb.CommandSheet`.
  """
  attr :sheet, :map, required: true

  def schedule_sheet(assigns) do
    params = assigns.sheet.params
    agent = Enum.find(assigns.sheet.agents, &(&1.id == params["agent_id"]))

    assigns =
      assign(assigns,
        params: params,
        agent: agent,
        form: assigns.sheet.form,
        cost: cost_words(assigns.sheet)
      )

    ~H"""
    <.sheet
      id="schedule-sheet"
      close="close_sheet"
      stand_in={@sheet.stand_in}
      desk={:drawer}
      resizable
      detents={[:large]}
      pad={false}
      focus="#schedule_name"
      role="dialog"
      aria-labelledby="schedule-sheet-title"
    >
      <.form
        for={@form}
        id="schedule-form"
        phx-change="validate"
        phx-submit="save"
        class="flex min-h-0 flex-1 flex-col"
      >
        <.sheet_head id="schedule" new={!@sheet.id} close="close_sheet" />
        <div
          id="schedule-sheet-body"
          class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-5 overflow-y-auto overscroll-contain px-4 pt-4 pb-6"
        >
          <input type="hidden" name="schedule[agent_id]" value={@params["agent_id"]} />
          <input type="hidden" name="schedule[delivery]" value={@params["delivery"]} />

          <.machine_pick
            :if={!@sheet.id}
            id="schedule"
            value={@sheet.machine}
            machines={@sheet.machines}
            note={@sheet.note}
          />
          <p :if={@sheet.id && @sheet.at} id="schedule-there" class="text-meta text-ink-2">
            It runs on {@sheet.at.name}, in that machine's time.
          </p>

          <.what_runs id="schedule-kind" value="prompt" fixed={@sheet.id != nil} />

          <div class="grid">
            <.input field={@form[:name]} label="Name" autocomplete="off" />
            <.secret_note id="schedule" field={:name} found={@sheet.found} />
          </div>

          <div class="grid gap-1.5">
            <span class="text-meta font-semibold text-ink-2">Agent</span>
            <.agent_pick
              id="schedule-agent"
              label="Send it to"
              agents={@sheet.agents}
              value={@params["agent_id"]}
            />
            <.runs_on
              :if={@agent[:version]}
              id="schedule-agent-runs-on"
              harness={@agent.version.harness}
              model={@agent.version.model}
              effort={@agent.version.effort && to_string(@agent.version.effort)}
              profile={@agent.version.profile}
              domain={@agent.profile_domain}
              permission={@agent.version.permission}
              class="text-meta"
            />
            <.refusal :if={@sheet.refusal} id="schedule-refusal">
              {@sheet.refusal}
            </.refusal>
          </div>

          <div class="grid gap-2">
            <.when_field id="schedule" params={@params} preview={@sheet.preview} />
            <p :if={@cost} id="schedule-cost" class="text-meta text-ink-2">{@cost}</p>
          </div>

          <.delivery_pick
            id="schedule-delivery"
            label="Where it runs"
            value={@params["delivery"]}
            help={delivery_help(@params["delivery"], @agent)}
          />

          <div class="grid gap-1">
            <.input
              field={@form[:prompt]}
              type="textarea"
              label="Prompt"
              rows="6"
            />
            <p class="text-meta text-graphite">What the agent gets each time, as if you sent it.</p>
            <.secret_note id="schedule" field={:prompt} found={@sheet.found} />
          </div>
        </div>
        <footer class="flex shrink-0 items-center gap-2 border-t border-line px-4 py-3 pb-safe-sheet">
          <.button
            :if={@sheet.id}
            id="schedule-delete"
            type="button"
            intent={:tertiary}
            class="-ml-2.5"
            phx-click="delete"
            phx-value-id={@sheet.id}
          >
            Delete
          </.button>
          <span class="flex-1"></span>
          <.button id="schedule-cancel" type="button" intent={:tertiary} phx-click="close_sheet">
            Cancel
          </.button>
          <.button
            id="schedule-save"
            type="submit"
            intent={:primary}
            phx-disable-with="Saving"
            disabled={@sheet.saving?}
          >
            Save schedule
          </.button>
        </footer>
      </.form>
    </.sheet>
    """
  end

  # More than once an hour, all day, a prompt's price is worth a line.
  defp cost_words(%{preview: {:ok, _phrase, _next}, params: params}) do
    runs = params |> CadenceForm.cron() |> Cadence.runs_a_day()

    if runs > 24,
      do:
        "Each run is a model turn. This is up to #{runs} a day, so it can use a lot of your quota."
  end

  defp cost_words(_sheet), do: nil

  @doc """
  What a save found in `field`, with Save anyway, which sends `save_anyway`. It
  draws nothing while that is about another field.
  """
  attr :id, :string, required: true, doc: "prefixes the ids: schedule or command"
  attr :field, :atom, required: true
  attr :found, :any, required: true, doc: "the field and its words, or nil"
  attr :target, :any, default: nil

  def secret_note(assigns) do
    ~H"""
    <div :if={match?({field, _text} when field == @field, @found)} class="mt-2 grid gap-2">
      <.refusal id={@id <> "-secret"}>{elem(@found, 1)}</.refusal>
      <.button
        id={@id <> "-save-anyway"}
        type="button"
        size="sm"
        class="justify-self-start"
        phx-click="save_anyway"
        phx-target={@target}
        phx-disable-with="Saving"
      >
        Save anyway
      </.button>
    </div>
    """
  end

  defp delivery_help("main_chat", %{name: name}), do: "Every run lands in #{name}'s main chat."
  defp delivery_help("main_chat", _agent), do: "Every run lands in the agent's main chat."
  defp delivery_help(_own, _agent), do: "Every run lands in one thread named after this routine."

  ## Run history

  @doc """
  The run history drawer: a routine's prompt and its last 10 runs, newest first. One of a linked
  machine names it as `instance`. Its `runs` are nil until that machine answered, and `note` says
  why it did not.
  """
  attr :history, :map, required: true
  attr :now, DateTime, required: true

  def history_sheet(assigns) do
    ~H"""
    <.sheet
      id="schedule-history-sheet"
      close="close_history"
      desk={:drawer}
      detents={[:large]}
      pad={false}
      role="dialog"
      aria-labelledby="schedule-history-title"
    >
      <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
        <div class="min-w-0 flex-1">
          <h2 id="schedule-history-title" class="text-body font-semibold text-ink">Run history</h2>
          <p class="line-clamp-2 wrap-anywhere text-meta text-ink-2">
            {@history.name}{if @history[:instance], do: ", on #{@history.instance}"}
          </p>
        </div>
        <.icon_button
          id="schedule-history-close"
          icon="hero-x-mark"
          label="Close"
          phx-click="close_history"
          class="-my-2 -mr-2"
        />
      </header>
      <div class="min-h-0 flex-1 overflow-y-auto overscroll-contain px-4 pt-3 pb-safe-sheet">
        <p
          :if={@history[:note]}
          id="schedule-history-note"
          class="text-body-sm text-graphite wrap-anywhere"
        >
          {@history.note}
        </p>
        <p
          :if={@history.runs == nil and !@history[:note]}
          id="schedule-history-loading"
          class="flex items-center gap-2 text-body-sm text-graphite"
        >
          <.spinner /> Asking {@history.instance}
        </p>
        <section :if={@history[:prompt]} class="mb-4 grid gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">Prompt</h3>
          <div
            id="schedule-history-prompt"
            class="max-h-96 overflow-y-auto rounded-lg border border-line bg-raised px-4 py-3 text-body-sm wrap-anywhere whitespace-pre-wrap text-ink"
            phx-no-format
          >{@history.prompt}</div>
        </section>
        <p :if={@history.runs == []} id="schedule-history-empty" class="text-ink-2">
          No runs yet. Run now sends it at once.
        </p>
        <ul
          :if={@history.runs not in [nil, []]}
          id="schedule-history-runs"
          class="divide-y divide-line"
        >
          <li :for={run <- @history.runs} id={"run-" <> run.id} class="grid gap-1 py-3">
            <div class="flex flex-wrap items-baseline justify-between gap-x-3">
              <.last_run
                id={"run-lamp-" <> run.id}
                run={run}
                now={@now}
                instance={@history[:instance]}
                diagnose={false}
                at={false}
              />
              <span class="text-meta text-graphite">
                {Stamp.stamp(run.started_at, @now)} · {if run.trigger == :manual,
                  do: "Run now",
                  else: "On schedule"}
              </span>
            </div>
            <div :if={run.status == :failed}>
              <.diagnose
                id={"run-diagnose-" <> run.id}
                failure={run_failure(run, @history[:remote_id])}
                there={@history[:instance]}
              />
            </div>
          </li>
        </ul>
      </div>
    </.sheet>
    """
  end
end
