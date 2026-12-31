defmodule OnticWeb.CommandRoutineLive do
  @moduledoc """
  /schedules/commands/:id (ontic.web.shell.req.command_routine_page): a command
  routine, its runs and the log of the picked one, `?run=` or else the newest.

  The first paint runs no query. The connected page reads everything in one task and
  reads it again when the routine or one of its runs changes. While the picked run
  goes on, its Keeper says when the log grew and the page reads the end of the file.
  It stops reading while the owner has scrolled up, so what they read stays.

  /instances/:instance/schedules/commands/:id is the same page for a routine of a linked machine
  (ontic.web.shell.req.linked_schedules). `OnticWeb.LinkedSchedules` asks that machine for it, and a
  tap goes there.
  """
  use OnticWeb, :live_view

  import OnticWeb.Components.CommandComponents
  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1, page: 1, page_head: 1]

  alias Ontic.{Activity, CommandRoutines, Diagnose, Schedules, Stamp}
  alias Ontic.CommandRoutines.{Limits, Routine, Run}
  alias Ontic.Fleet.Remote
  alias Ontic.Schedules.Cadence
  alias OnticWeb.{CommandPage, CommandSheet, LinkedScheduleEdits, LinkedSchedules}

  @tick_ms 60_000
  # A linked machine tells nothing by itself, so the page asks again, often while a run goes on.
  @look_running_ms 5_000
  @look_ms 30_000
  # The phone's bar cuts a longer name, so the page then shows it in full.
  @bar_characters 22

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    if connected?(socket) do
      if params["instance"] == nil,
        do: Phoenix.PubSub.subscribe(Ontic.PubSub, CommandRoutines.topic())

      Process.send_after(self(), :tick, @tick_ms)
    end

    {:ok,
     assign(socket,
       page: nil,
       loaded?: false,
       failed: nil,
       tail: nil,
       now: DateTime.utc_now(),
       toast: nil,
       editing: nil,
       # Of a linked machine: its name, the page's path here, why it does not answer, and
       # whether a tap is on its way there.
       instance: nil,
       base: nil,
       note: nil,
       tapping?: false
     )
     |> put_private(:command_look, nil)}
  end

  @impl Phoenix.LiveView
  def handle_params(%{"id" => id} = params, _uri, socket) do
    instance = params["instance"]

    socket =
      assign(socket,
        id: id,
        run_id: params["run"],
        earlier?: false,
        following?: true,
        instance: instance,
        base: instance && Remote.command_path(instance, id)
      )

    {:noreply, if(connected?(socket), do: load(socket), else: socket)}
  end

  ## Reading the page

  defp load(%{assigns: %{run_id: run_id, earlier?: earlier?}} = socket),
    do: start_async(socket, :page, asked(socket, run_id, earlier?))

  defp asked(%{assigns: %{instance: nil, id: id}}, run_id, earlier?),
    do: fn -> CommandPage.read(id, run_id, earlier?) end

  defp asked(%{assigns: %{instance: name, id: id}}, run_id, earlier?),
    do: fn -> LinkedSchedules.command(name, id, run_id, earlier?) end

  # The log stands apart from the page, so a new line sends nothing but that line.
  @impl Phoenix.LiveView
  # What a linked machine that is away showed before stays, with the reason why it is not new.
  def handle_async(:page, {:ok, {:error, why}}, socket),
    do:
      {:noreply,
       socket |> assign(note: why, loaded?: true, now: DateTime.utc_now()) |> look_later()}

  # It has none for this link, or not any more, so its script and its log leave the page.
  def handle_async(:page, {:ok, {:gone, why}}, socket),
    do:
      {:noreply,
       socket
       |> assign(page: nil, tail: nil, note: why, loaded?: true, failed: nil)
       |> look_later()}

  def handle_async(:page, {:ok, read}, socket) do
    {page, tail} = read || {nil, nil}
    tail = if reading_back?(socket, page), do: socket.assigns.tail, else: tail
    now = DateTime.utc_now()

    {:noreply,
     socket
     |> assign(page: page, tail: tail, loaded?: true, failed: nil, note: nil, now: now)
     |> look_later()}
  end

  def handle_async(:page, {:exit, reason}, socket),
    do: {:noreply, socket |> assign(failed: reason, now: DateTime.utc_now()) |> look_later()}

  def handle_async(:log, {:ok, {:gone, _why}} = gone, socket),
    do: handle_async(:page, gone, socket)

  # The next read asks again.
  def handle_async(:log, {:ok, none}, socket) when none == nil or elem(none, 0) == :error,
    do: {:noreply, socket}

  def handle_async(:edit_there, answer, %{assigns: %{page: page}} = socket) do
    case answer do
      {:ok, {:ok, %{why_not: nil} = choices}} when page != nil ->
        {:noreply, assign(socket, editing: %{agents: [], at: choices}, toast: nil)}

      {:ok, {:ok, %{why_not: "" <> _ = why}}} ->
        {:noreply, say(socket, why, :error)}

      {:ok, {:error, why}} ->
        {:noreply, say(socket, why, :error)}

      _gone_or_exit ->
        {:noreply, socket}
    end
  end

  def handle_async({:tapped, event, said}, answer, socket) do
    socket = assign(socket, tapping?: false)

    case answer do
      {:ok, :ok} when event == "run_now" -> {:noreply, socket |> say(said) |> show_newest()}
      {:ok, :ok} -> {:noreply, socket |> say(said) |> load()}
      {:ok, {:error, why}} -> {:noreply, socket |> say(why, :error) |> load()}
      {:exit, _why} -> {:noreply, say(socket, "That did not reach its machine.", :error)}
    end
  end

  # The owner may have picked another run, or scrolled up, while it was read.
  def handle_async(:log, {:ok, {run_id, earlier?, tail}}, socket) do
    %{following?: following?, earlier?: before} = socket.assigns

    case picked_run(socket) do
      %Run{id: ^run_id} when following? or earlier? != before ->
        {:noreply, assign(socket, tail: tail, earlier?: earlier?)}

      _another ->
        {:noreply, socket}
    end
  end

  # The next line of the log asks again.
  def handle_async(:log, {:exit, _reason}, socket), do: {:noreply, socket}

  # One timer at a time, and only from an answer on, so a slow machine is not asked twice.
  defp look_later(%{assigns: %{instance: nil}} = socket), do: socket

  defp look_later(socket) do
    if timer = socket.private.command_look, do: Process.cancel_timer(timer)
    wait = if open_run(socket.assigns.page), do: @look_running_ms, else: @look_ms
    put_private(socket, :command_look, Process.send_after(self(), :look, wait))
  end

  # They scrolled up in a log that goes on, so what they read must not move.
  defp reading_back?(%{assigns: %{following?: false, page: %{run: %Run{id: id}}}}, %{
         run: %Run{id: id} = run
       }),
       do: Run.open?(run)

  defp reading_back?(_socket, _page), do: false

  defp picked_run(%{assigns: %{page: %{run: run}}}), do: run
  defp picked_run(_socket), do: nil

  ## Live

  @impl Phoenix.LiveView
  def handle_info({:command_routine, id, run_id} = message, socket) do
    if socket.assigns.editing, do: CommandSheet.hear(message)
    ours? = id == socket.assigns.id or match?(%Run{id: ^run_id}, picked_run(socket))
    {:noreply, if(ours?, do: load(socket), else: socket)}
  end

  def handle_info({:command_log, run_id, _line} = message, socket) do
    if socket.assigns.editing, do: CommandSheet.hear(message)

    case picked_run(socket) do
      %Run{id: ^run_id} when socket.assigns.following? ->
        {:noreply, read_log(socket, socket.assigns.earlier?)}

      _another ->
        {:noreply, socket}
    end
  end

  def handle_info(:look, socket), do: {:noreply, load(socket)}

  # How long the log has been silent is a matter of the clock alone.
  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, assign(socket, now: DateTime.utc_now())}
  end

  def handle_info({:command_sheet, {:saved, routine}}, socket) do
    words = CommandSheet.saved_words(routine, newest(socket))
    {:noreply, socket |> assign(editing: nil) |> say(words) |> load()}
  end

  def handle_info({:command_sheet, {:deleted, _routine}}, socket),
    do: {:noreply, socket |> assign(editing: nil) |> load()}

  def handle_info({:command_sheet, {:saved_there, _name, words}}, socket),
    do: {:noreply, socket |> assign(editing: nil) |> say(words) |> load()}

  # The next read says that it is gone, and the toast has the way back.
  def handle_info({:command_sheet, {:deleted_there, name, routine}}, socket) do
    undo = {"undo_delete_there", %{}}
    toast = %{text: "Deleted #{routine.name} on #{name}.", kind: :info, undo: undo}
    {:noreply, socket |> assign(editing: nil, toast: toast) |> load()}
  end

  def handle_info({:command_sheet, _closed}, socket),
    do: {:noreply, assign(socket, editing: nil)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp read_log(socket, earlier?) do
    case picked_run(socket) do
      nil ->
        socket

      run when socket.assigns.instance == nil ->
        start_async(socket, :log, fn -> {run.id, earlier?, CommandPage.tail(run, earlier?)} end)

      run ->
        # A linked machine answers with the whole page, and the log is all that is wanted.
        ask = asked(socket, run.id, earlier?)

        start_async(socket, :log, fn ->
          with {%{run: %Run{id: id}}, tail} <- ask.(), do: {id, earlier?, tail}
        end)
    end
  end

  ## Events

  # A linked machine does it, and its answer says whether it did.
  @impl Phoenix.LiveView
  def handle_event(event, _params, %{assigns: %{instance: "" <> _}} = socket)
      when event in ~w(run_now stop toggle send_again),
      do: {:noreply, tap_there(event, socket)}

  def handle_event("undo_delete_there", _params, %{assigns: %{instance: name, id: id}} = socket) do
    ask = %{"kind" => "command", "id" => id, "action" => "restore"}

    {:noreply,
     socket
     |> assign(toast: nil)
     |> start_async({:tapped, "restore", nil}, fn ->
       LinkedSchedules.act(%{instance: name}, ask)
     end)}
  end

  def handle_event("edit", _params, %{assigns: %{instance: "" <> _ = name}} = socket),
    do: {:noreply, start_async(socket, :edit_there, fn -> LinkedScheduleEdits.choices(name) end)}

  def handle_event("run_now", _params, socket) do
    with %{routine: routine} = page <- socket.assigns.page do
      case CommandRoutines.run_now(routine, :owner) do
        {:ok, _run} ->
          {:noreply, socket |> say(started_words(page)) |> show_newest()}

        {:error, {:running, _run}} ->
          {:noreply, socket |> say("It is already running.") |> show_newest()}

        {:error, {:refused, text}} ->
          {:noreply, say(socket, text, :error)}
      end
    else
      nil -> {:noreply, socket}
    end
  end

  def handle_event("stop", _params, socket) do
    with %Run{} = run <- open_run(socket.assigns.page), do: CommandRoutines.stop(run.id, :owner)
    {:noreply, load(socket)}
  end

  def handle_event("toggle", _params, socket) do
    with %{routine: routine} = page <- socket.assigns.page do
      case CommandRoutines.set_enabled(routine, not routine.enabled, by: "owner") do
        {:ok, %Routine{enabled: false}} when page.run != nil ->
          text = if open_run(page), do: "Paused. The run that is going on finishes first."
          {:noreply, socket |> say(text) |> load()}

        {:ok, _routine} ->
          {:noreply, load(socket)}

        {:error, {:refused, text}} ->
          {:noreply, say(socket, text, :error)}
      end
    else
      nil -> {:noreply, socket}
    end
  end

  def handle_event("edit", _params, socket),
    do: {:noreply, assign(socket, editing: %{agents: Schedules.agents(), at: nil})}

  def handle_event("restore", _params, socket) do
    _ = CommandRoutines.restore(socket.assigns.id)
    {:noreply, load(socket)}
  end

  def handle_event("send_again", _params, socket) do
    with %Run{} = run <- picked_run(socket),
         {:error, {:refused, text}} <- CommandRoutines.send_again(run.id) do
      {:noreply, say(socket, text, :error)}
    else
      _sent -> {:noreply, load(socket)}
    end
  end

  def handle_event("earlier", _params, socket),
    do: {:noreply, read_log(socket, true)}

  def handle_event("log_follow", %{"following" => following?}, socket) do
    socket = assign(socket, following?: following?)
    behind? = following? and match?(%Run{finished_at: nil}, picked_run(socket))
    {:noreply, if(behind?, do: read_log(socket, socket.assigns.earlier?), else: socket)}
  end

  def handle_event("dismiss_toast", _params, socket), do: {:noreply, assign(socket, toast: nil)}

  defp tap_there(_event, %{assigns: %{page: nil}} = socket), do: socket
  defp tap_there(_event, %{assigns: %{tapping?: true}} = socket), do: socket

  defp tap_there(event, %{assigns: %{instance: name, id: id, page: page}} = socket) do
    {action, said} =
      case event do
        "run_now" -> {"run", "Started on #{name}."}
        "stop" -> {"stop", nil}
        "send_again" -> {"send_again", nil}
        "toggle" -> {if(page.routine.enabled, do: "off", else: "on"), nil}
      end

    run = if event == "stop", do: open_run(page), else: page.run
    ask = %{"kind" => "command", "id" => id, "action" => action, "run" => run && run.id}

    socket
    |> assign(tapping?: true)
    |> start_async({:tapped, event, said}, fn ->
      LinkedSchedules.act(%{instance: name}, ask)
    end)
  end

  # The newest run is the one the page shows without a ?run=.
  defp show_newest(%{assigns: %{base: base, id: id}} = socket),
    do: push_patch(socket, to: base || "/schedules/commands/" <> id)

  defp say(socket, text, kind \\ :info),
    do: assign(socket, toast: text && %{text: text, kind: kind, undo: nil})

  defp started_words(page) do
    if agent = page.people[page.routine.agent_id],
      do: "Started. #{agent.name} hears the end as at night.",
      else: "Started. What it has to say waits for you on Home."
  end

  defp newest(%{assigns: %{page: %{runs: [run | _older]}}}), do: run
  defp newest(_socket), do: nil

  # A routine has one open run at most, and it is its newest.
  defp open_run(%{runs: [run | _older]}), do: if(Run.open?(run), do: run)
  defp open_run(_page), do: nil

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page id="command-routine" width={:work}>
        <.page_head :if={!@page} crumbs={@crumbs} />
        <p
          :if={!@loaded? && !@failed}
          id="command-loading"
          class="flex items-center gap-2 text-body-sm text-graphite"
        >
          <.spinner /> Reading the routine
        </p>
        <.failure :if={@failed} id="command-failed" failure={problem(@failed, @id)} class="mb-5">
          Could not read this routine.
        </.failure>
        <p
          :if={@note}
          id="command-note"
          role="status"
          class="mb-5 flex items-start gap-2 text-body-sm text-graphite"
        >
          <.icon name="hero-server-stack-mini" class="mt-0.5 size-4 shrink-0" />
          <span class="min-w-0 wrap-anywhere">{@note}</span>
        </p>
        <.empty_state :if={@loaded? && !@page && !@note} id="command-gone" icon="hero-command-line">
          This routine is gone. A deleted one stays for a day.
          <:action>
            <.button navigate="/schedules">Open schedules</.button>
          </:action>
        </.empty_state>

        <%= if @page do %>
          <.head
            page={@page}
            crumbs={@crumbs}
            focus={@domain_focus}
            now={@now}
            instance={@instance}
            path={@base || Routine.path(@page.routine)}
            tapping?={@tapping?}
          />
          <.deleted :if={@page.routine.deleted_at} />
          <.failing
            :if={!@page.routine.deleted_at && @page.routine.failing_since}
            page={@page}
            now={@now}
            instance={@instance}
          />
        <% end %>

        <div :if={@page && !@page.run} class="grid min-w-0 grid-cols-1 gap-5">
          <.empty_state id="command-no-runs" icon="hero-command-line">
            No runs yet. Run now starts one.
          </.empty_state>
          <.what_ran
            id="command-what-runs"
            title="What it runs"
            source={@page.routine}
            names_only?={@instance != nil}
          />
        </div>

        <div
          :if={@page && @page.run}
          class="grid min-w-0 grid-cols-1 gap-5 panel:flex panel:items-start panel:gap-8"
        >
          <.run_list page={@page} now={@now} base={@base} />
          <section
            id="command-run"
            data-run={@page.run.id}
            aria-label="The picked run"
            class="grid min-w-0 flex-1 grid-cols-1 gap-5"
          >
            <.run_head page={@page} now={@now} instance={@instance} />
            <.said page={@page} now={@now} instance={@instance} />
            <.command_log
              :if={@page.run.started_at}
              id={"command-log-" <> @page.run.id}
              run={CommandPage.log_run(@page.run)}
              tail={@tail}
              path?={@instance == nil}
              following?={Run.open?(@page.run) and @following?}
              earlier={!@earlier? && "earlier"}
              follow="log_follow"
              now={@now}
            />
            <.what_ran
              id="command-what-ran"
              title={if @page.run.started_at, do: "What ran", else: "What it runs"}
              source={@page.run}
              names_only?={@instance != nil or !Run.open?(@page.run)}
              changed?={@page.run.script != @page.routine.script}
            />
          </section>
        </div>
      </.page>

      <.live_component
        :if={@editing && @page}
        module={CommandSheet}
        id={CommandSheet.id()}
        routine={@page.routine}
        draft={%{}}
        agents={@editing.agents}
        at={@editing.at}
        running?={open_run(@page) != nil}
        focus={@domain_focus}
      />

      <:toast>
        <.toast
          :if={@toast}
          id="command-toast"
          kind={@toast.kind}
          undo={@toast.undo && elem(@toast.undo, 0)}
          undo_value={%{}}
          dismiss="dismiss_toast"
        >
          {@toast.text}
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end

  attr :page, :map, required: true
  attr :crumbs, :list, required: true
  attr :focus, :atom, required: true
  attr :now, DateTime, required: true
  attr :instance, :string, required: true, doc: "the linked machine that has it, or nil"
  attr :path, :string, required: true
  attr :tapping?, :boolean, required: true

  defp head(assigns) do
    assigns =
      assign(assigns,
        r: assigns.page.routine,
        open: open_run(assigns.page),
        bar_characters: @bar_characters
      )

    ~H"""
    <.page_head
      crumbs={[hd(@crumbs), %{label: @r.name, path: @path}]}
      title={@r.name}
      object_title={String.length(@r.name) > @bar_characters}
    >
      <:description>
        <span id="command-facts" class="block text-body-sm text-ink-2">
          {cadence_words(@r.cron)}
          <span
            :if={@r.cron && Cadence.preset(@r.cron) == :custom}
            class="font-mono text-caption text-graphite"
          >
            {@r.cron}
          </span>
          ·
          <span :if={@r.cron}>
            <span id="command-next">{next_words(@page, @now)}</span> {"·"}
          </span>
          <span id="command-listener" class="whitespace-nowrap">
            tells <.listener page={@page} />
          </span>
          <span :if={@page.usual_ms} class="whitespace-nowrap">
            · usually {Activity.duration(@page.usual_ms)}
          </span>
          <.domain_tag :if={@focus == :all} domain={@r.domain} class="ml-1 align-text-bottom" />
          <.instance_tag :if={@instance} name={@instance} variant={:pill} whole />
        </span>
        <span id="command-author" class="block text-meta text-graphite">{author(@page, @now)}</span>
      </:description>
      <:actions :if={!@r.deleted_at}>
        <.button
          intent={:tertiary}
          id="command-edit"
          type="button"
          phx-click="edit"
        >
          <.icon name="hero-pencil-mini" class="size-4" /> Edit
        </.button>
        <.button
          :if={!@open}
          id="command-run-now"
          type="button"
          phx-click="run_now"
          phx-disable-with="Starting"
          disabled={@tapping?}
        >
          <.icon name="hero-play-mini" class="size-4" /> Run now
        </.button>
        <.button
          :if={@open}
          id="command-stop"
          type="button"
          phx-click="stop"
          disabled={@tapping? or Run.state(@open) == :stopping}
        >
          <.icon name="hero-stop-mini" class="size-4" /> Stop
        </.button>
        <.switch
          :if={@r.cron}
          id="command-switch"
          on={@r.enabled}
          label={"Run #{@r.name} on schedule"}
          phx-click="toggle"
        />
      </:actions>
    </.page_head>
    """
  end

  attr :page, :map, required: true

  defp listener(assigns) do
    assigns = assign(assigns, :agent, assigns.page.people[assigns.page.routine.agent_id])

    ~H"""
    <%= if @agent do %>
      <.agent_mark mark={@agent.mark} size={20} class="mx-0.5 align-text-bottom" />{@agent.name}
    <% else %>
      you on Home
    <% end %>
    """
  end

  defp next_words(%{routine: %{enabled: false} = routine} = page, _now) do
    note = if routine.pause_note, do: ": " <> routine.pause_note, else: ""
    if page.paused_by, do: "paused by #{page.paused_by}#{note}", else: "paused" <> note
  end

  defp next_words(%{routine: %{next_run_at: nil}}, _now), do: "no next run"
  defp next_words(%{routine: %{next_run_at: at}}, now), do: "next " <> Stamp.at(at, now)

  defp author(%{routine: %{proposed_by_agent_id: nil}}, _now), do: "Written by you"

  defp author(%{routine: routine, people: people}, now),
    do:
      "Written by #{name(people, routine.proposed_by_agent_id)}, approved #{Stamp.at(routine.inserted_at, now)}"

  defp name(people, id), do: if(person = people[id], do: person.name, else: "Unknown agent")

  defp deleted(assigns) do
    ~H"""
    <div
      id="command-deleted"
      class="mb-5 flex flex-wrap items-center gap-3 rounded-xl border border-line bg-raised px-4 py-3"
    >
      <p class="min-w-0 flex-1 text-body-sm text-ink">Deleted. It goes for good after a day.</p>
      <.button id="command-restore" type="button" intent={:recovery} size="sm" phx-click="restore">
        Restore
      </.button>
    </div>
    """
  end

  attr :page, :map, required: true
  attr :now, DateTime, required: true

  attr :instance, :string, required: true

  defp failing(assigns) do
    ~H"""
    <.failure
      id="command-failing"
      failure={run_failure(broken(@page))}
      there={@instance}
      class="mb-5 rounded-xl border border-line bg-raised px-4 py-3"
    >
      {failing_words(@page.routine, @now)}
    </.failure>
    """
  end

  defp failing_words(routine, now) do
    good =
      if routine.last_success_at,
        do: "Last good run #{Stamp.at(routine.last_success_at, now)}.",
        else: "It has no good run yet."

    cond do
      routine.missed_runs >= Limits.missed_in_a_row() ->
        "It missed its last #{routine.missed_runs} slots. #{good}"

      routine.failed_runs > 1 ->
        "Failing since #{Stamp.stamp(routine.failing_since, now)}, #{routine.failed_runs} runs in a row. #{good}"

      true ->
        "Failing since #{Stamp.stamp(routine.failing_since, now)}. #{good}"
    end
  end

  # The run Diagnose starts from: the newest one that broke.
  defp broken(%{runs: runs, run: run}),
    do: Enum.find(runs, run, &(Run.state(&1) in [:failed, :timed_out, :missed, :interrupted]))

  attr :page, :map, required: true
  attr :now, DateTime, required: true
  attr :base, :string, required: true, doc: "the path of a linked routine's page, or nil"

  # On the desk the strip stands over the list, and the list stands beside the run. On
  # the phone the strip is the one button that opens the list as a sheet.
  defp run_list(assigns) do
    ~H"""
    <aside
      aria-label="Runs"
      class="grid min-w-0 grid-cols-1 gap-3 panel:sticky panel:top-8 panel:w-72 panel:shrink-0"
    >
      <.run_strip
        id="command-strip"
        runs={@page.runs}
        max={30}
        current={@page.run.id}
        base={@base}
        patch
        open={open_sheet("command-runs")}
        now={@now}
      />
      <.sheet
        id="command-runs"
        desk={:flow}
        trigger="#command-strip-open"
        focus="#command-runs-close"
        detents={[:medium, :large]}
        pad={false}
        aria-label="Runs"
      >
        <div class="flex items-center justify-between gap-2 px-4 pb-2 desk:hidden">
          <h2 class="flex items-center gap-2 text-body font-semibold text-ink">
            Runs
            <.badge tone={:quiet}>{length(@page.runs)}</.badge>
          </h2>
          <.icon_button
            id="command-runs-close"
            icon="hero-x-mark"
            label="Close runs"
            phx-click={close_sheet("command-runs")}
          />
        </div>
        <ol
          id="command-run-list"
          class="min-h-0 min-w-0 flex-1 divide-y divide-line overflow-y-auto overscroll-contain px-4 pb-safe-sheet desk:max-h-40 desk:rounded-xl desk:border desk:border-line desk:bg-raised desk:px-0 desk:pb-0 panel:max-h-under-tabs"
        >
          <li :for={run <- @page.runs}>
            <.link
              id={"command-run-" <> run.id}
              patch={run_path(@base, run)}
              phx-click={close_sheet("command-runs")}
              aria-current={run.id == @page.run.id && "true"}
              data-row-link
              class={[
                "grid gap-0.5 px-3 py-2.5 hover:bg-hover max-desk:active:bg-hover",
                current_bar(:row)
              ]}
            >
              <span class="flex items-center justify-between gap-2">
                <.lamp kind={lamp_kind(Run.state(run))} variant={:text}>{state_word(run)}</.lamp>
                <span class="shrink-0 text-meta text-ink-2 tabular-nums">
                  {Stamp.stamp(run.started_at || run.scheduled_for || run.inserted_at, @now)}
                </span>
              </span>
              <span class="text-meta text-graphite">{row_words(run, @page.people)}</span>
            </.link>
          </li>
        </ol>
      </.sheet>
    </aside>
    """
  end

  defp state_word(run) do
    case Run.state(run) do
      :ok -> "Finished"
      :failed -> "Failed"
      :timed_out -> "At its limit"
      :stopped -> "Stopped"
      :interrupted -> "Interrupted"
      :missed -> "Skipped"
      :ended -> "Ended"
      :running -> "Running"
      :waiting -> "Waits for its next try"
      :stopping -> "Stopping"
      :starting -> "Starting"
    end
  end

  defp row_words(run, people) do
    code = if Run.state(run) == :failed and run.exit_code, do: "Exit code #{run.exit_code}"

    [length_words(run), trigger_words(run, people), code]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp length_words(%Run{started_at: %DateTime{} = from, finished_at: %DateTime{} = to}),
    do: Activity.duration(DateTime.diff(to, from, :millisecond))

  defp length_words(_run), do: nil

  defp trigger_words(%Run{trigger: "scheduled"}, _people), do: "On schedule"
  defp trigger_words(%Run{trigger: "test"}, _people), do: "Test"

  defp trigger_words(%Run{trigger: "agent"} = run, people),
    do: "By " <> name(people, run.asked_by_agent_id)

  defp trigger_words(_run, _people), do: "By you"

  attr :page, :map, required: true
  attr :now, DateTime, required: true
  attr :instance, :string, required: true

  defp run_head(assigns) do
    %{page: %{run: run} = page} = assigns
    state = Run.state(run)

    assigns =
      assign(assigns,
        run: run,
        failed?: state == :failed,
        # The strip above the runs offers it for the newest failure.
        diagnose?:
          state in [:failed, :timed_out] and
            (page.routine.failing_since == nil or broken(page).id != run.id)
      )

    ~H"""
    <p :if={@page.gone?} id="command-run-gone" class="text-body-sm text-ink-2">
      That run is no longer kept. This is the newest one.
    </p>
    <div class="flex min-w-0 flex-wrap items-start justify-between gap-x-4 gap-y-2">
      <div class="grid min-w-0 gap-1">
        <h2 class="text-body-sm font-semibold">
          <.state_line
            id="command-run-state"
            run={@run}
            now={@now}
            updating?={@page.updating?}
            short
          />
        </h2>
        <p
          :if={@failed? && @run.last_line}
          id="command-run-last-line"
          class="font-mono text-caption wrap-anywhere text-ink desk:hidden"
        >
          {@run.last_line}
        </p>
        <p id="command-run-facts" class="text-body-sm text-ink-2">
          {run_facts(@run, @page.people, @now)}
        </p>
        <p :if={@run.tell_note} id="command-run-note" class="text-body-sm text-ink">
          {@run.tell_note}
        </p>
        <p :if={@run.restarts > 0} id="command-run-restarts" class="text-body-sm text-ink-2">
          Kept running through {counted(@run.restarts, "Ontic update")}.
        </p>
        <p :if={@run.slots_passed > 0} id="command-run-slots" class="text-body-sm text-ink-2">
          {counted(@run.slots_passed, "later run")} {if @run.slots_passed == 1,
            do: "was",
            else: "were"} skipped while it ran.
        </p>
      </div>
      <.diagnose
        :if={@diagnose?}
        id="command-run-diagnose"
        failure={run_failure(@run)}
        there={@instance}
      />
    </div>
    """
  end

  attr :page, :map, required: true
  attr :now, DateTime, required: true
  attr :instance, :string, required: true

  defp said(assigns) do
    %{page: %{run: run} = page} = assigns

    assigns =
      assign(assigns,
        run: run,
        said: headline(run.result) && run.result,
        told: told(page, assigns.now)
      )

    ~H"""
    <div :if={@said || @told} id="command-said" class="grid min-w-0 grid-cols-1 gap-2">
      <h3 :if={@said} class="text-meta font-semibold text-graphite">What it said</h3>
      <div
        :if={@said}
        id="command-run-result"
        class="max-h-96 min-w-0 overflow-y-auto rounded-lg border border-line bg-raised px-4 py-3 text-body wrap-anywhere whitespace-pre-wrap text-ink"
        phx-no-format
      >{@said}</div>
      <div :if={@told} class="flex flex-wrap items-center gap-x-3 gap-y-1">
        <p id="command-run-told" class="min-w-0 text-body-sm text-ink-2">{@told}</p>
        <.button
          :if={@run.tell == "sent" && @run.tell_thread_id}
          id="command-run-thread"
          size="sm"
          navigate={
            if @instance,
              do: Remote.thread_path(@instance, @run.tell_thread_id),
              else: "/chat/" <> @run.tell_thread_id
          }
        >
          Open thread
        </.button>
        <.button
          :if={@run.tell in ["same", "failed"]}
          id="command-run-send"
          type="button"
          size="sm"
          phx-click="send_again"
          phx-disable-with="Sending"
        >
          {if @run.tell == "same", do: "Send it anyway", else: "Send again"}
        </.button>
      </div>
    </div>
    """
  end

  defp counted(1, noun), do: "1 " <> noun
  defp counted(n, noun), do: "#{n} #{noun}s"

  defp run_facts(run, people, now) do
    state = Run.state(run)

    [
      trigger_words(run, people),
      if(run.retries > 0 and state not in [:waiting, :missed],
        do: "Try #{run.attempt} of #{run.retries + 1}"
      ),
      if(run.started_at, do: "Started #{Stamp.at(run.started_at, now)}"),
      if(state == :missed, do: "Was due #{Stamp.at(run.scheduled_for || run.finished_at, now)}"),
      if(state == :timed_out, do: "Ended #{Stamp.at(run.finished_at, now)}")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  # Who heard about the run, in one line. An open run has told nobody yet.
  defp told(%{run: %Run{finished_at: nil}}, _now), do: nil

  defp told(%{run: %Run{tell: "pending"}} = page, _now), do: "Sending it to #{reader(page)}"

  defp told(%{run: %Run{tell: "sent"} = run} = page, now),
    do: "#{reader(page)} got it #{Stamp.at(run.told_at, now)}"

  defp told(%{run: %Run{tell: "same"} = run, routine: routine}, now) do
    if routine.told_at && DateTime.before?(routine.told_at, run.finished_at),
      do: "Same text as #{Stamp.at(routine.told_at, now)}, so nobody was told",
      else: "Same text as before, so nobody was told"
  end

  defp told(%{run: %Run{tell: "home", seen_at: nil}}, _now), do: "Waiting for you on Home"
  defp told(%{run: %Run{tell: "home"}}, _now), do: "You put it away on Home"

  defp told(%{run: %Run{tell: "failed"} = run} = page, _now) do
    why = if run.tell_error, do: " (#{String.trim_trailing(run.tell_error, ".")})", else: ""
    "Could not reach #{reader(page)}, so it is on Home.#{why}"
  end

  defp told(%{run: %Run{trigger: "test"}}, _now), do: "A test tells nobody."
  defp told(%{run: run} = page, now), do: run |> Run.state() |> untold(page, now)

  defp untold(:ok, _page, _now), do: "Nothing to report. No agent was started."

  defp untold(state, %{run: run, routine: routine} = page, now)
       when state in [:failed, :timed_out] do
    cond do
      routine.failing_since == nil or DateTime.before?(run.finished_at, routine.failing_since) ->
        nil

      routine.agent_id == nil ->
        "Waiting for you on Home"

      routine.failure_told_at ->
        "#{reader(page)} was told #{Stamp.at(routine.failure_told_at, now)}, so nobody was told again"

      true ->
        nil
    end
  end

  defp untold(_state, _page, _now), do: nil

  # A run an agent started answers that agent, and every other run the routine's.
  defp reader(%{run: run, routine: routine, people: people}),
    do: name(people, run.asked_by_agent_id || routine.agent_id)

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :source, :map, required: true, doc: "the run, or the routine that never ran"
  attr :names_only?, :boolean, default: false
  attr :changed?, :boolean, default: false

  defp what_ran(assigns) do
    lines = assigns.source.script |> String.trim_trailing("\n") |> String.split("\n")
    assigns = assign(assigns, start: start(lines), count: length(lines))

    ~H"""
    <section aria-labelledby={@id <> "-title"} class="group grid min-w-0 grid-cols-1 gap-1.5">
      <header class="-mr-2.5 flex min-w-0 flex-wrap items-center gap-x-1">
        <h3 id={@id <> "-title"} class="mr-auto text-meta font-semibold text-graphite">{@title}</h3>
        <.button
          id={@id <> "-copy"}
          type="button"
          intent={:tertiary}
          size="xs"
          data-copy={copy_text(@source)}
        >
          <.icon name="hero-document-duplicate-micro" class="size-3.5 text-icon" />
          <span data-copy-label>Copy command</span>
        </.button>
        <.disclosure_button
          id={@id <> "-toggle"}
          controls={@id}
          show={if @count == 1, do: "Show", else: "Show #{@count} lines"}
          hide="Hide"
          display="grid"
        />
      </header>
      <p
        id={@id <> "-start"}
        class="line-clamp-3 font-mono text-caption wrap-anywhere whitespace-pre-wrap text-ink-2 under-open:hidden desk:text-meta"
        phx-no-format
      >{@start}</p>
      <div id={@id} class="hidden min-w-0 grid-cols-1 gap-3">
        <p :if={@changed?} id={@id <> "-changed"} class="text-body-sm text-ink-2">
          The routine's command has changed since this run.
        </p>
        <.script_block id={@id <> "-script"} script={@source.script} />
        <dl class="grid gap-x-6 gap-y-2 text-body-sm text-ink desk:grid-cols-2">
          <div class="grid min-w-0 content-start gap-0.5">
            <dt class="text-meta font-semibold text-graphite">Folder</dt>
            <dd class="font-mono text-code wrap-anywhere">{@source.folder}</dd>
          </div>
          <div class="grid min-w-0 content-start gap-0.5">
            <dt class="text-meta font-semibold text-graphite">Time limit</dt>
            <dd>{limit_words(@source.time_limit_minutes)}</dd>
          </div>
          <div
            :if={@source.environment != ""}
            class="grid min-w-0 content-start gap-0.5 desk:col-span-2"
          >
            <dt class="text-meta font-semibold text-graphite">
              Environment<span :if={@names_only?} class="font-normal">, names only</span>
            </dt>
            <dd
              id={@id <> "-environment"}
              class="font-mono text-code wrap-anywhere whitespace-pre-wrap"
              phx-no-format
            >{@source.environment}</dd>
          </div>
        </dl>
      </div>
    </section>
    """
  end

  # The first lines that do something, past "#!" and comments.
  defp start(lines) do
    lines
    |> Enum.drop_while(&(not (&1 =~ ~r/\A\s*[^#\s]/)))
    |> Enum.take(3)
    |> Enum.join("\n")
  end

  defp problem(reason, id) do
    Diagnose.failure(
      what: "Reading a command routine",
      error: inspect(reason),
      at: DateTime.utc_now(),
      records: [{"command routine", id}],
      modules: ["Ontic.CommandRoutines", "OnticWeb.CommandRoutineLive"],
      page: "/schedules/commands/" <> id
    )
  end
end
