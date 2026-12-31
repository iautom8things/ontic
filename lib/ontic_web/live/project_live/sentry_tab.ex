defmodule OnticWeb.ProjectLive.SentryTab do
  @moduledoc """
  The Sentry tab of a project (ontic.web.project.req.sentry_tab): one bar for each error over time,
  colored by who had it. A project of this machine and one of a linked machine draw the same map
  (`Ontic.Sentry.Chart`), so both look alike.

  The titles are asked for each time the tab opens, on the machine with the login, and stand in the
  page alone. Until they come, and when they do not, a row goes by its short id.
  """
  use OnticWeb, :html

  import Phoenix.LiveView,
    only: [attach_hook: 4, connected?: 1, put_private: 3, start_async: 3]

  import OnticWeb.Components.Surfaces, only: [sheet: 1]

  alias Ontic.{Events, Sentry, Stamp}
  alias Ontic.Bw.Boards
  alias Ontic.Events.Linked
  alias Ontic.Fleet.Tickets
  alias Ontic.Sentry.{Answers, Chart, Link, Setup}
  alias OnticWeb.LinkedSentry

  @again_ms to_timeout(minute: 1)
  @groups ~w(you pm fix quiet closed)

  @new %{
    chart: nil,
    titles: %{},
    silent: [],
    note: nil,
    days: 2,
    open: nil,
    setup: nil,
    busy?: false,
    said: nil,
    # When the titles were asked for, and for which issues.
    asked_at: nil,
    asked_for: MapSet.new()
  }

  @doc "What the page has before the tab was opened."
  def new, do: @new

  @doc "Reads the chart and asks for the titles, for a project here or, with `instance`, there."
  def load(socket) do
    socket = hook(socket)
    read(socket)
  end

  defp read(%{assigns: %{instance: name, slug: slug}} = socket) do
    if connected?(socket),
      do: start_async(socket, :sentry_chart, fn -> LinkedSentry.read(name, slug) end),
      else: socket
  end

  defp read(%{assigns: %{project: project}} = socket),
    do: socket |> change(chart: Chart.read(project), note: nil) |> new_titles()

  # Sentry counts these requests on the login of the watch. So they go out for the first errors the
  # page shows and for new ones, once a minute at most, and never with a plain reload.
  defp new_titles(%{assigns: %{sentry: %{chart: %{"lanes" => lanes}} = sentry}} = socket) do
    issues = for %{"issue" => issue} <- lanes, into: MapSet.new(), do: issue
    now = System.monotonic_time(:millisecond)
    rested? = sentry.asked_at == nil or now - sentry.asked_at >= @again_ms

    if connected?(socket) and rested? and not MapSet.subset?(issues, sentry.asked_for),
      do: socket |> change(asked_at: now, asked_for: issues) |> titles(),
      else: socket
  end

  defp titles(%{assigns: %{instance: name, slug: slug}} = socket),
    do: start_async(socket, :sentry_titles, fn -> LinkedSentry.read_titles(name, slug) end)

  defp titles(%{assigns: %{project: project}} = socket),
    do: start_async(socket, :sentry_titles, fn -> LinkedSentry.titles(project) end)

  defp hook(socket) do
    if socket.private[:sentry_hooked] do
      socket
    else
      if connected?(socket), do: Process.send_after(self(), :sentry_again, @again_ms)

      socket
      |> put_private(:sentry_hooked, true)
      |> attach_hook(:sentry, :handle_event, &handle_event/3)
      |> attach_hook(:sentry, :handle_info, &handle_info/2)
      |> attach_hook(:sentry, :handle_async, &handle_async/3)
    end
  end

  @doc false
  def handle_event("sentry-days", %{"days" => days}, socket),
    do: {:halt, change(socket, days: if(days == "7", do: 7, else: 2))}

  def handle_event("sentry-open", %{"id" => id}, socket),
    do: {:halt, change(socket, open: id, said: nil)}

  def handle_event("sentry-close", _params, socket),
    do: {:halt, change(socket, open: nil, setup: nil)}

  def handle_event("sentry-setup", _params, socket) do
    if socket.assigns[:instance],
      do: {:halt, change(socket, setup: %{there: true})},
      else: {:halt, set_up(socket)}
  end

  # What they picked stays while the logins of other machines come in.
  def handle_event("sentry-form", params, %{assigns: %{sentry: %{setup: %{logins: _}}}} = socket),
    do: {:halt, change_setup(socket, picked: Map.take(params, ~w(login place board)))}

  def handle_event(
        "sentry-watch",
        params,
        %{assigns: %{sentry: %{setup: %{logins: logins}}}} = socket
      ) do
    project = socket.assigns.project
    login = Enum.find(logins, &(key(&1) == params["login"]))
    board = Enum.find_value(boards(), fn {path, _name} -> path == params["board"] && path end)
    named = String.trim(params["place"] || "")

    if login && board do
      login = Map.take(login, [:machine, :provider, :workspace, :login])

      {:halt,
       socket
       |> change(busy?: true)
       |> start_async(:sentry_watch, fn -> Setup.watch(project, login, named, board) end)}
    else
      {:halt, refused(socket, "Pick a Sentry login and a board.")}
    end
  end

  def handle_event(
        "sentry-turn-on",
        %{"id" => id},
        %{assigns: %{project: %{id: project_id}}} = socket
      ) do
    said =
      with %Link{} = link <- Ontic.Repo.get_by(Link, id: id, project_id: project_id),
           do: Sentry.activate(link.id, link.home_gen)

    note =
      case said do
        {:ok, {:error, why}} -> why
        {:error, :not_home} -> "Another machine watches this Sentry project now."
        _on_or_gone -> nil
      end

    {:halt, socket |> read() |> change(note: note)}
  end

  def handle_event(
        "sentry-stop",
        %{"id" => id},
        %{assigns: %{project: %{id: project_id}}} = socket
      ) do
    case Ontic.Repo.get_by(Link, id: id, project_id: project_id) do
      nil ->
        {:halt, socket}

      link ->
        {:halt,
         socket
         |> change(busy?: true)
         |> start_async(:sentry_watch, fn -> Setup.stop(link, "Stopped by the owner.") end)}
    end
  end

  # The answer goes in as the PM's would, for this one issue.
  def handle_event(
        "sentry-answer",
        %{"answer" => answer},
        %{assigns: %{project: %{id: project_id}, sentry: %{chart: %{"lanes" => lanes}}}} = socket
      ) do
    lane = Enum.find(lanes, &(&1["id"] == socket.assigns.sentry.open))

    with %{"question" => "" <> _ = code, "watch" => id, "short_id" => short} <- lane,
         %{} = fields <- answer(answer),
         %Link{} = link <- Ontic.Repo.get_by(Link, id: id, project_id: project_id) do
      answers = [Map.put(fields, "incident", short)]

      {:halt,
       socket
       |> change(busy?: true)
       |> start_async(:sentry_answer, fn -> Answers.take({:owner, link}, code, answers) end)}
    else
      _answered_or_gone -> {:halt, read(socket)}
    end
  end

  def handle_event(_event, _params, socket), do: {:cont, socket}

  # "start_agent" is for the PM alone until something starts a worker for it.
  defp answer("have_it"), do: %{"answer" => "have_it"}
  defp answer("later"), do: %{"answer" => "later", "hours" => 24}
  defp answer("noise"), do: %{"answer" => "noise"}
  defp answer(_other), do: nil

  @doc false
  def handle_info(:sentry_again, socket) do
    Process.send_after(self(), :sentry_again, @again_ms)
    {:halt, if(socket.assigns[:tab] == "sentry", do: read(socket), else: socket)}
  end

  def handle_info(_message, socket), do: {:cont, socket}

  @doc false
  def handle_async(:sentry_chart, {:ok, {:ok, chart}}, socket),
    do: {:halt, socket |> change(chart: chart, note: nil) |> new_titles()}

  def handle_async(:sentry_chart, {:ok, {:gone, why}}, socket),
    do: {:halt, change(socket, chart: nil, note: why)}

  def handle_async(:sentry_chart, {:ok, {:error, why}}, socket),
    do: {:halt, change(socket, note: why)}

  # When one did not answer, the next minute asks again.
  def handle_async(:sentry_titles, {:ok, found}, socket) do
    socket = if found.silent == [], do: socket, else: change(socket, asked_for: MapSet.new())
    titles = Map.merge(socket.assigns.sentry.titles, found.titles)
    {:halt, change(socket, titles: titles, silent: found.silent)}
  end

  def handle_async({:sentry_logins, machine}, answer, socket) do
    case socket.assigns.sentry.setup do
      %{logins: logins, asking: asking} ->
        more = with {:ok, more} <- answer, do: more, else: (_exit -> [])
        {:halt, change_setup(socket, logins: logins ++ more, asking: asking -- [machine])}

      _closed ->
        {:halt, socket}
    end
  end

  def handle_async(:sentry_answer, {:ok, {:ok, %{"lines" => lines}}}, socket),
    do: {:halt, socket |> read() |> change(busy?: false, said: Enum.join(lines, " "))}

  def handle_async(:sentry_answer, {:ok, {:error, why}}, socket),
    do: {:halt, socket |> read() |> change(busy?: false, said: why)}

  def handle_async(:sentry_answer, {:exit, _reason}, socket),
    do: {:halt, change(socket, busy?: false, said: "That did not work. Try again.")}

  def handle_async(:sentry_watch, {:ok, {:ok, _link}}, socket),
    do: {:halt, socket |> change(setup: nil, busy?: false, asked_at: nil) |> read()}

  def handle_async(:sentry_watch, {:ok, {:error, why}}, socket), do: {:halt, refused(socket, why)}

  def handle_async(:sentry_watch, {:exit, _reason}, socket),
    do: {:halt, refused(socket, "That did not work. Try again.")}

  def handle_async(name, {:exit, _reason}, socket) when name in [:sentry_chart, :sentry_titles],
    do: {:halt, change(socket, note: "That did not work. Open the tab again.")}

  def handle_async(_name, _answer, socket), do: {:cont, socket}

  defp change(socket, changes), do: update(socket, :sentry, &Map.merge(&1, Map.new(changes)))

  defp change_setup(socket, changes),
    do: change(socket, setup: Map.merge(socket.assigns.sentry.setup, Map.new(changes)))

  # They can have closed the sheet meanwhile.
  defp refused(%{assigns: %{sentry: %{setup: nil}}} = socket, why),
    do: change(socket, busy?: false, note: why)

  defp refused(socket, why), do: socket |> change(busy?: false) |> change_setup(error: why)

  ## What a watch can be made of

  # The sheet opens with the logins here. Each other machine is asked on its own, so one that sleeps
  # holds up nothing, and one that does not answer adds none.
  defp set_up(socket) do
    here =
      for %{provider: "sentry", domain: :work, reader: ""} = source <- Events.connected(),
          do: Map.take(source, [:machine, :provider, :workspace, :login])

    machines = linked_machines()
    setup = %{logins: here, asking: machines, boards: boards(), picked: %{}, error: nil}

    for machine <- machines, reduce: change(socket, setup: setup) do
      socket -> start_async(socket, {:sentry_logins, machine}, fn -> there(machine) end)
    end
  end

  defp there(machine) do
    case Linked.logins(machine, :work) do
      {:ok, logins} -> for %{provider: "sentry"} = login <- logins, do: login
      _silent -> []
    end
  end

  defp linked_machines do
    for %{enabled: true, name: name, allowed_domains: domains} <- Ontic.Fleet.Store.list(),
        :work in domains,
        do: name
  end

  defp key(login), do: Enum.join([login.machine, login.workspace, login.login], "|")

  defp login_name(%{machine: ""} = login), do: login.workspace
  defp login_name(login), do: "#{login.workspace} on #{login.machine}"

  defp boards do
    for %{path: path, domain: :work, name: name} <- Boards.entries(), do: {path, name}
  end

  ## Rendering

  attr :sentry, :map, required: true
  attr :instance, :string, default: nil
  attr :pm, :string, default: nil

  def tab(assigns) do
    chart = assigns.sentry.chart
    now = (chart && time(chart["at"])) || DateTime.utc_now()
    lanes = if chart, do: shown(chart["lanes"], assigns.sentry.days, now), else: []

    assigns =
      assign(assigns,
        chart: chart,
        now: now,
        lanes: lanes,
        watches: (chart && chart["watches"]) || [],
        view: view(assigns.sentry.days, now),
        needs: Enum.count(lanes, &(&1["group"] == "you")),
        opened: chart && Enum.find(chart["lanes"], &(&1["id"] == assigns.sentry.open)),
        pm: assigns.pm || "the PM"
      )

    ~H"""
    <section id="sentry-tab" class="grid min-w-0 grid-cols-1 gap-4">
      <p :if={@sentry.note} id="sentry-note" class="text-body-sm wrap-anywhere text-graphite">
        {@sentry.note}
      </p>
      <p
        :if={@chart == nil and @sentry.note == nil}
        id="sentry-loading"
        class="flex items-center gap-2 text-body-sm text-graphite"
      >
        <.spinner size="sm" /> Loading
      </p>
      <.start :if={@chart && @watches == []} instance={@instance} />
      <.head
        :if={@watches != []}
        needs={@needs}
        watches={@watches}
        days={@sentry.days}
        now={@now}
      />
      <.trial
        :for={watch <- @watches}
        :if={watch["status"] == "shadow"}
        watch={watch}
        pm={@pm}
        instance={@instance}
      />
      <p :for={why <- @sentry.silent} class="text-meta wrap-anywhere text-graphite" data-silent>
        {why}
      </p>
      <.legend :if={@lanes != []} lanes={@lanes} />
      <.empty_state
        :if={@watches != [] and @lanes == []}
        id="sentry-none"
        icon="hero-check-circle"
      >
        No errors in {if @sentry.days == 2, do: "the last 2 days", else: "the last 7 days"}.
      </.empty_state>
      <.lanes
        :if={@lanes != []}
        lanes={@lanes}
        releases={@chart["releases"]}
        titles={@sentry.titles}
        view={@view}
        now={@now}
        pm={@pm}
      />
      <p :if={@chart && @chart["more"] > 0} class="text-meta text-graphite">
        {@chart["more"]} older ones are not shown.
      </p>
      <.details
        :if={@opened}
        lane={@opened}
        title={@sentry.titles[@opened["issue"]]}
        now={@now}
        pm={@pm}
        instance={@instance}
        busy?={@sentry.busy?}
        said={@sentry.said}
      />
      <.setup
        :if={@sentry.setup}
        setup={@sentry.setup}
        watches={@watches}
        busy?={@sentry.busy?}
        instance={@instance}
        pm={@pm}
      />
    </section>
    """
  end

  attr :instance, :string, default: nil

  defp start(assigns) do
    ~H"""
    <.empty_state id="sentry-start" icon="hero-bug-ant">
      No Sentry project is watched. Ontic can follow its errors here and ask the project's PM about
      new ones.{if @instance, do: " Set it up on #{@instance}."}
      <:action>
        <.button :if={@instance == nil} id="sentry-begin" phx-click="sentry-setup">
          Watch a Sentry project
        </.button>
      </:action>
    </.empty_state>
    """
  end

  attr :needs, :integer, required: true
  attr :watches, :list, required: true
  attr :days, :integer, required: true
  attr :now, :any, required: true

  defp head(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-x-4 gap-y-2">
      <h2
        id="sentry-needs"
        data-needs={@needs}
        class={[
          "flex items-center gap-2 text-title font-bold",
          if(@needs > 0, do: "text-turn-ink", else: "text-ink")
        ]}
      >
        <.icon
          name={if @needs > 0, do: "hero-hand-raised-solid", else: "hero-check-circle-solid"}
          class={["size-6 shrink-0", @needs == 0 && "text-live-ink"]}
        />
        {needs(@needs)}
      </h2>
      <div class="ml-auto flex items-center gap-3">
        <span id="sentry-read" class="text-meta text-graphite">{read_words(@watches, @now)}</span>
        <.segmented
          id="sentry-days"
          label="Time"
          value={to_string(@days)}
          name="days"
          on_pick="sentry-days"
          size="sm"
          options={[%{value: "2", label: "2 days"}, %{value: "7", label: "7 days"}]}
        />
        <.icon_button
          id="sentry-gear"
          icon="hero-cog-6-tooth-mini"
          label="What is watched"
          phx-click="sentry-setup"
        />
      </div>
    </div>
    """
  end

  defp needs(0), do: "Nothing needs you"
  defp needs(1), do: "1 needs you"
  defp needs(n), do: "#{n} need you"

  defp read_words(watches, now) do
    case for(%{"read_at" => "" <> at} <- watches, do: time(at)) do
      [] -> "Not read yet"
      read -> "Read " <> Stamp.ago(Enum.min(read, DateTime), now)
    end
  end

  attr :watch, :map, required: true
  attr :pm, :string, required: true

  attr :instance, :string, default: nil

  # A watch that only looks. What it would have asked is drawn as what it would ask. After three days
  # the owner can turn it on (`Ontic.Sentry.can_activate/2`).
  defp trial(assigns) do
    ~H"""
    <div
      id={"sentry-trial-" <> @watch["id"]}
      class="grid gap-1 rounded-obj border border-line bg-raised p-4 text-body-sm"
    >
      <p class="font-semibold text-ink">
        {@watch["name"]}: Ontic only looks for now. It asks nobody and files nothing.
      </p>
      <p class="wrap-anywhere text-graphite">{@watch["tally"]}</p>
      <div :if={@watch["ready"]} class="mt-2 grid justify-items-start gap-2">
        <p class="text-ink-2">
          Turned on, it asks {@pm} about each new error. What stays unanswered becomes a ticket.
        </p>
        <.button
          :if={@instance == nil}
          id={"sentry-turn-on-" <> @watch["id"]}
          intent={:primary}
          phx-click="sentry-turn-on"
          phx-value-id={@watch["id"]}
          phx-disable-with="Turning on"
        >
          Turn on
        </.button>
        <span :if={@instance} class="text-meta text-graphite">Turn it on on {@instance}.</span>
      </div>
    </div>
    """
  end

  attr :lanes, :list, required: true

  defp legend(assigns) do
    counts = Enum.frequencies_by(assigns.lanes, & &1["group"])
    looks? = Enum.all?(assigns.lanes, & &1["shadow"])
    groups = for g <- @groups, g != "you", n = counts[g], do: {g, n, legend_word(g, looks?)}
    assigns = assign(assigns, groups: groups)

    ~H"""
    <ul id="sentry-legend" class="flex flex-wrap gap-x-5 gap-y-1 text-meta text-ink-2">
      <li :for={{group, n, word} <- @groups} class="flex items-center gap-1.5">
        <i aria-hidden="true" class={["size-3 rounded-sm", paint(group)]}></i> {n} {word}
      </li>
    </ul>
    """
  end

  defp legend_word("pm", true), do: "it would ask about"
  defp legend_word("pm", _asks), do: "PM decides"
  defp legend_word("fix", _asks), do: "being fixed"
  defp legend_word("quiet", _asks), do: "live, quiet"
  defp legend_word("closed", _asks), do: "closed"

  attr :lanes, :list, required: true
  attr :releases, :list, required: true
  attr :titles, :map, required: true
  attr :view, :any, required: true
  attr :now, :any, required: true
  attr :pm, :string, required: true

  # On the desktop the names stand at the left of the time. On the phone each name stands above
  # its bar, so the bars have the whole width.
  defp lanes(assigns) do
    assigns =
      assign(assigns,
        marks: marks(assigns.releases, assigns.view),
        days: day_marks(assigns.view, assigns.now)
      )

    ~H"""
    <div id="sentry-lanes" class="relative pt-11 pb-6">
      <div class="pointer-events-none absolute inset-0 grid desk:grid-cols-4" aria-hidden="true">
        <span class="max-desk:hidden"></span>
        <div class="relative desk:col-span-3">
          <span
            :for={mark <- @marks}
            data-release={mark.version}
            class="absolute top-0 bottom-6 border-l border-dotted border-graphite"
            style={"left:#{mark.x}%"}
          >
            <b
              data-side={mark.side}
              class={[
                "absolute bg-canvas px-1 text-caption font-semibold whitespace-nowrap text-ink-2",
                "data-[side=left]:right-0 data-[side=right]:left-0",
                if(mark.low?, do: "top-5", else: "top-0")
              ]}
            >
              {mark.version}
            </b>
          </span>
          <span
            class="absolute top-11 bottom-6 border-l-2 border-ink"
            style={"left:#{x(@now, @view)}%"}
          >
          </span>
          <span
            :for={{label, at} <- @days}
            class="absolute bottom-0 -translate-x-1/2 text-caption whitespace-nowrap text-graphite"
            style={"left:#{at}%"}
          >
            {label}
          </span>
          <b
            class="absolute bottom-0 -translate-x-1/2 text-caption font-semibold text-ink"
            style={"left:#{x(@now, @view)}%"}
          >
            Now
          </b>
        </div>
      </div>
      <ol>
        <li :for={lane <- @lanes}>
          <button
            type="button"
            id={"sentry-lane-" <> lane["id"]}
            data-group={lane["group"]}
            phx-click="sentry-open"
            phx-value-id={lane["id"]}
            aria-label={spoken(lane, @titles, @now, @pm)}
            class="grid min-h-(--o-hit) w-full items-center gap-y-1 border-t border-line py-1.5 text-left hover:bg-hover desk:grid-cols-4"
          >
            <span class="relative flex min-w-0 items-baseline justify-between gap-3 bg-canvas pr-3 desk:block">
              <b class="line-clamp-2 min-w-0 text-meta font-semibold wrap-anywhere text-ink">
                {name(lane, @titles)}
              </b>
              <span class={[
                "shrink-0 text-caption",
                if(lane["group"] == "you", do: "font-semibold text-turn-ink", else: "text-graphite")
              ]}>
                {next(lane, @now, @pm)}
              </span>
            </span>
            <span class="relative h-6 min-w-0 overflow-hidden desk:col-span-3">
              <i
                :for={bar <- bars(lane, @view, @now)}
                data-who={bar.who}
                class={["absolute", bar.shape, paint(bar.who)]}
                style={"left:#{bar.x}%;width:#{bar.w}%"}
              >
              </i>
            </span>
          </button>
        </li>
      </ol>
    </div>
    """
  end

  defp spoken(lane, titles, now, pm),
    do: "#{name(lane, titles)}. #{group(lane["group"], lane["shadow"])}. #{next(lane, now, pm)}"

  @doc "How a lane is called: by its title, by what the repo knows of it, or by its short id."
  def name(lane, titles) do
    cond do
      title = titles[lane["issue"]] -> title
      lane["type"] -> Enum.join(Enum.reject([lane["type"], lane["file"]], &is_nil/1), " ")
      true -> lane["short_id"]
    end
  end

  ## The time

  # A little after now, so that a time at which something ends can be seen.
  defp view(days, now) do
    ahead = if days == 2, do: 4, else: 12
    {DateTime.add(now, -days, :day), DateTime.add(now, ahead, :hour)}
  end

  defp x(at, {from, to}) do
    share = DateTime.diff(at, from) / DateTime.diff(to, from) * 100
    share |> max(0.0) |> min(100.0) |> Float.round(2)
  end

  defp shown(lanes, days, now) do
    from = DateTime.add(now, -days, :day)

    Enum.filter(lanes, fn lane ->
      lane["group"] == "you" or
        Enum.any?(["last_seen", "closed_at", "until"], fn key ->
          at = time(lane[key])
          at != nil and DateTime.after?(at, from)
        end)
    end)
  end

  # Two that stand close to each other take two lines, and one at the right end stands to its left.
  defp marks(releases, {from, _to} = view) do
    seen =
      for %{"version" => version, "at" => at} <- releases,
          at = time(at),
          DateTime.after?(at, from),
          do: {version, at}

    seen
    |> Enum.with_index()
    |> Enum.map(fn {{version, at}, n} ->
      x = x(at, view)
      %{version: version, x: x, low?: rem(n, 2) == 1, side: if(x > 60, do: "left", else: "right")}
    end)
  end

  defp day_marks({from, _to} = view, now) do
    days = DateTime.diff(now, from, :day)

    for back <- (days - 1)..0//-1,
        at = midnight(now, back),
        DateTime.after?(at, from),
        at = x(at, view),
        at < x(now, view) - 8,
        do: {day_word(back, now), at}
  end

  defp midnight(now, back) do
    local = Stamp.local(now)
    seconds = local.hour * 3600 + local.minute * 60 + local.second
    DateTime.add(now, -(seconds + back * 86_400))
  end

  defp day_word(0, _now), do: "Today"

  defp day_word(back, now),
    do: now |> Stamp.local_date() |> Date.add(-back) |> Calendar.strftime("%a")

  # One bar from its first to its last event, in the color of who had it, and a thin line for the
  # hours in which its fix is live and nothing may come.
  defp bars(lane, view, now) do
    last = time(lane["last_seen"]) || now
    spans = for %{"at" => at, "who" => who} <- lane["spans"], at = time(at), do: {at, who}
    ends = Enum.drop(Enum.map(spans, &elem(&1, 0)), 1) ++ [last]

    thick =
      for {{at, who}, until} <- Enum.zip(spans, ends),
          who not in ["quiet", "closed"],
          bar = bar(at, earlier(until, last), who, "top-1 h-4 rounded-sm min-w-2", view),
          do: bar

    thick ++ quiet(lane, view, now)
  end

  defp quiet(%{"live_at" => "" <> live} = lane, view, now) do
    live = time(live)
    until = time(lane["closed_at"]) || time(lane["until"]) || now
    who = if lane["group"] == "closed", do: "closed", else: "quiet"
    line = "top-2.5 h-1 rounded-full"

    [
      bar(live, earlier(until, now), who, line, view),
      DateTime.after?(until, now) && bar(now, until, "ahead", line, view)
    ]
    |> Enum.filter(& &1)
  end

  defp quiet(_lane, _view, _now), do: []

  defp bar(from, to, who, shape, {first, _last} = view) do
    if DateTime.after?(to, first) do
      x = x(from, view)
      %{who: who, x: x, w: Float.round(max(x(to, view) - x, 0.4), 2), shape: shape}
    end
  end

  defp earlier(a, b), do: if(DateTime.before?(a, b), do: a, else: b)

  defp paint("you"), do: "bg-turn"
  defp paint("pm"), do: "bg-graphite"
  defp paint("fix"), do: "bg-chart-series-1"
  defp paint("quiet"), do: "bg-live"
  defp paint("ahead"), do: "bg-live opacity-40"
  defp paint(_closed), do: "bg-line-strong"

  ## Words

  defp group("you", _looks?), do: "Needs you"
  defp group("pm", true), do: "Ontic would ask"
  defp group("pm", _asks), do: "PM decides"
  defp group("fix", _looks?), do: "Being fixed"
  defp group("quiet", _looks?), do: "Live, quiet"
  defp group(_closed, _looks?), do: "Closed"

  @doc "What comes next for a lane, in a few words."
  def next(%{"group" => "you"}, _now, _pm), do: "Nobody is on it"
  def next(%{"group" => "pm", "shadow" => true}, _now, _pm), do: "Would be asked"

  def next(%{"group" => "pm"} = lane, now, _pm) do
    cond do
      lane["nobody"] ->
        "Nobody was asked"

      at = time(lane["snoozed_until"]) ->
        "PM looks " <> Stamp.at(at, now)

      lane["state"] == "asked" and lane["due_at"] ->
        "PM until " <> Stamp.at(time(lane["due_at"]), now)

      true ->
        "PM is asked soon"
    end
  end

  def next(%{"group" => "fix"} = lane, _now, _pm) do
    cond do
      lane["merged"] -> "Merged. Live?"
      lane["worker"] && lane["pr"] -> "Worker, PR #{lane["pr"]}"
      lane["worker"] -> "A worker is on it"
      lane["pr"] -> "PR #{lane["pr"]}"
      true -> "Somebody is on it"
    end
  end

  def next(%{"group" => "quiet"} = lane, now, _pm) do
    if lane["state"] == "watching" and lane["until"],
      do: "Closes " <> Stamp.at(time(lane["until"]), now),
      else: "Fix is live"
  end

  def next(%{"state" => "known_noise"}, _now, _pm), do: "Ignored"

  def next(lane, now, _pm) do
    by = if lane["closed_reason"] == "by_hand", do: "You closed it", else: "Closed"
    if at = time(lane["closed_at"]), do: by <> " " <> Stamp.at(at, now), else: by
  end

  attr :lane, :map, required: true
  attr :title, :string, default: nil
  attr :now, :any, required: true
  attr :pm, :string, required: true
  attr :instance, :string, default: nil
  attr :busy?, :boolean, required: true
  attr :said, :string, default: nil

  defp details(assigns) do
    assigns = assign(assigns, steps: steps(assigns.lane, assigns.pm))

    ~H"""
    <.sheet
      id="sentry-details"
      width={:panel}
      desk={:drawer}
      close="sentry-close"
      detents={[:large]}
      pad={false}
      role="dialog"
      aria-labelledby="sentry-details-title"
    >
      <header class="flex shrink-0 items-center justify-between gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5">
        <span class="flex items-center gap-2 text-body-sm font-semibold text-ink">
          <i aria-hidden="true" class={["size-3 rounded-sm", paint(@lane["group"])]}></i>
          {group(@lane["group"], @lane["shadow"])}
        </span>
        <.icon_button
          id="sentry-details-close"
          icon="hero-x-mark-mini"
          label="Close"
          size="sm"
          phx-click="sentry-close"
        />
      </header>
      <div class="grid min-h-0 flex-1 content-start gap-5 overflow-y-auto overscroll-contain px-4 pt-4 pb-6">
        <div>
          <h2 id="sentry-details-title" class="text-lead font-semibold wrap-anywhere text-ink">
            {@title || name(@lane, %{})}
          </h2>
          <p class="text-meta wrap-anywhere text-graphite">
            {Enum.join(Enum.filter([@lane["short_id"], @lane["type"], @lane["file"]], & &1), " · ")}
          </p>
        </div>
        <dl class="grid grid-cols-3 gap-2 text-meta text-graphite">
          <div :for={{number, word} <- numbers(@lane, @now)}>
            <dd class="text-lead font-bold text-ink tabular-nums">{number}</dd>
            <dt>{word}</dt>
          </div>
        </dl>
        <p :if={@said} id="sentry-said" role="status" class="text-body-sm wrap-anywhere text-ink">
          {@said}
        </p>
        <.answers :if={@lane["question"]} lane={@lane} instance={@instance} busy?={@busy?} />
        <ol class="grid gap-2 border-l border-line pl-4 text-body-sm">
          <li :for={{words, at} <- @steps} class="flex items-baseline justify-between gap-3">
            <span class="wrap-anywhere text-ink">{words}</span>
            <time class="shrink-0 text-meta text-graphite">{Stamp.at(at, @now)}</time>
          </li>
        </ol>
        <p :if={@lane["ticket_error"]} class="text-meta wrap-anywhere text-graphite">
          {@lane["ticket_error"]}
        </p>
        <p class="flex flex-wrap gap-x-4 gap-y-2 text-meta">
          <a
            :if={match?("https://" <> _, @lane["url"])}
            id="sentry-link"
            href={@lane["url"]}
            target="_blank"
            rel="noopener noreferrer"
            class="inline-flex min-h-(--o-hit) items-center gap-1 text-ink-2 underline"
          >
            Sentry <.icon name="hero-arrow-top-right-on-square-micro" class="size-4" />
          </a>
          <.link
            :if={@lane["ticket"] && @lane["board"]}
            id="sentry-ticket"
            navigate={ticket_path(@lane, @instance)}
            class="inline-flex min-h-(--o-hit) items-center text-ink-2 underline"
          >
            Ticket {@lane["ticket"]}
          </.link>
          <span
            :if={@lane["ticket"] && @lane["board"] == nil}
            class="inline-flex min-h-(--o-hit) items-center text-graphite"
          >
            Ticket {@lane["ticket"]}
          </span>
          <a
            :if={@lane["pr"] && @lane["repo"]}
            id="sentry-pr"
            href={"https://github.com/#{@lane["repo"]}/pull/#{@lane["pr"]}"}
            target="_blank"
            rel="noopener noreferrer"
            class="inline-flex min-h-(--o-hit) items-center gap-1 text-ink-2 underline"
          >
            PR {@lane["pr"]} <.icon name="hero-arrow-top-right-on-square-micro" class="size-4" />
          </a>
        </p>
      </div>
    </.sheet>
    """
  end

  attr :lane, :map, required: true
  attr :instance, :string, default: nil
  attr :busy?, :boolean, required: true

  # What the PM can answer, for the owner too.
  defp answers(assigns) do
    ~H"""
    <div id="sentry-answers" class="grid gap-3">
      <p :if={@lane["nobody"]} class="text-body-sm wrap-anywhere text-graphite">{@lane["nobody"]}</p>
      <p :if={@instance} class="text-body-sm text-graphite">Answer it on {@instance}.</p>
      <div :if={@instance == nil} class="grid grid-cols-3 gap-2">
        <.button
          :for={{answer, words} <- answer_words()}
          id={"sentry-answer-" <> answer}
          intent={if @lane["group"] == "you" and answer == "have_it", do: :primary, else: :secondary}
          phx-click="sentry-answer"
          phx-value-answer={answer}
          disabled={@busy?}
        >
          {words}
        </.button>
      </div>
    </div>
    """
  end

  defp answer_words do
    [
      {"have_it", "I have it"},
      {"later", "Ask in a day"},
      {"noise", "Ignore"}
    ]
  end

  defp ticket_path(%{"board" => board, "ticket" => id}, nil), do: ~p"/tickets/#{board}/#{id}"

  defp ticket_path(%{"board" => board, "ticket" => id}, instance),
    do: ~p"/tickets/#{Tickets.slug(instance, board)}/#{id}"

  defp numbers(lane, now) do
    last = time(lane["last_seen"])

    [
      {lane["count"], if(lane["count"] == 1, do: "error", else: "errors")},
      {lane["users"], if(lane["users"] == 1, do: "user", else: "users")},
      {(last && Stamp.ago(last, now)) || "Never", "last one"}
    ]
  end

  # Its history, the newest at the end.
  defp steps(lane, pm) do
    first = if at = time(lane["first_seen"]), do: [{"First error", at}], else: []

    {lines, _asked} =
      Enum.flat_map_reduce(lane["log"], 0, fn line, asked ->
        asked = if line["to"] == "asked", do: asked + 1, else: 0

        words =
          if lane["nobody"], do: unasked(line, asked), else: step(line, asked, lane["shadow"], pm)

        at = time(line["at"])
        {if(words && at, do: [{words, at}], else: []), asked}
      end)

    first ++ lines
  end

  # A question that had nobody to go to.
  defp unasked(%{"to" => "asked"}, 1), do: "Nobody was asked"
  defp unasked(%{"to" => "asked"}, 2), do: nil
  defp unasked(%{"to" => "asked"}, _more), do: "Ticket filed"
  defp unasked(line, asked), do: step(line, asked, false, nil)

  defp step(%{"from" => nil}, _asked, _looks?, _pm), do: nil
  defp step(%{"to" => "new"}, _asked, _looks?, _pm), do: "Came back"
  defp step(%{"to" => "asked"}, _asked, true, pm), do: "Would have asked #{pm}"
  defp step(%{"to" => "asked"}, 1, _looks?, pm), do: "Asked #{pm}"
  defp step(%{"to" => "asked"}, 2, _looks?, _pm), do: "Reminded"
  defp step(%{"to" => "asked"}, _more, _looks?, _pm), do: "No answer, ticket filed"
  defp step(%{"to" => "being_fixed"}, _asked, _looks?, _pm), do: "Somebody is on it"
  defp step(%{"to" => "fix_deployed"}, _asked, _looks?, _pm), do: "Fix first seen running"
  defp step(%{"to" => "watching"}, _asked, _looks?, _pm), do: "Quiet hours began"
  defp step(%{"to" => "closed"}, _asked, _looks?, _pm), do: "Closed"
  defp step(%{"to" => "known_noise"}, _asked, _looks?, _pm), do: "Ignored"
  defp step(_other, _asked, _looks?, _pm), do: nil

  attr :setup, :map, required: true
  attr :watches, :list, required: true
  attr :busy?, :boolean, required: true
  attr :instance, :string, default: nil
  attr :pm, :string, required: true

  defp setup(assigns) do
    ~H"""
    <.sheet
      id="sentry-setup"
      width={:panel}
      desk={:drawer}
      close="sentry-close"
      detents={[:large]}
      pad={false}
      role="dialog"
      aria-labelledby="sentry-setup-title"
    >
      <header class="flex shrink-0 items-center justify-between gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5">
        <h2 id="sentry-setup-title" class="text-lead font-semibold text-ink">What is watched</h2>
        <.icon_button
          id="sentry-setup-close"
          icon="hero-x-mark-mini"
          label="Close"
          size="sm"
          phx-click="sentry-close"
        />
      </header>
      <div class="grid min-h-0 flex-1 content-start gap-5 overflow-y-auto overscroll-contain px-4 pt-4 pb-6">
        <ul :if={@watches != []} class="grid gap-3">
          <li
            :for={watch <- @watches}
            id={"sentry-watched-" <> watch["id"]}
            class="flex items-center justify-between gap-3"
          >
            <span class="min-w-0 text-body-sm">
              <b class="block font-semibold wrap-anywhere text-ink">
                {watch["name"]}, {watch["environment"]}
              </b>
              <span class="text-meta text-graphite">
                Asks from {watch["min_events"]} errors or {watch["min_users"]} users
              </span>
            </span>
            <.button
              :if={@instance == nil}
              size="sm"
              phx-click="sentry-stop"
              phx-value-id={watch["id"]}
              data-confirm={"Stop watching #{watch["name"]}? What is here stays."}
              disabled={@busy?}
            >
              Stop
            </.button>
          </li>
        </ul>
        <p :if={@instance} class="text-body-sm text-graphite">Change this on {@instance}.</p>
        <.form
          :if={@instance == nil}
          for={%{}}
          as={:watch}
          id="sentry-watch-form"
          phx-change="sentry-form"
          phx-submit="sentry-watch"
          class="grid gap-4"
        >
          <.failure :if={@setup.error} id="sentry-setup-error" failure={%{}} linked>
            {@setup.error}
          </.failure>
          <p
            :if={@setup.asking != []}
            id="sentry-asking"
            class="flex items-center gap-2 text-body-sm text-graphite"
          >
            <.spinner size="sm" /> Asking {Enum.join(@setup.asking, ", ")} for Sentry logins
          </p>
          <p
            :if={@setup.logins == [] and @setup.asking == []}
            id="sentry-no-login"
            class="text-body-sm text-graphite"
          >
            No Sentry login is turned on. Turn one on in Settings, under Services.
          </p>
          <.picker
            :if={@setup.logins != []}
            id="sentry-login"
            name="login"
            label="Sentry login"
            value={@setup.picked["login"] || @setup.logins |> hd() |> key()}
            options={for login <- @setup.logins, do: {login_name(login), key(login)}}
          />
          <.input
            id="sentry-place"
            name="place"
            type="text"
            label="Sentry project and environment"
            value={@setup.picked["place"]}
            placeholder="checkout-api/production"
            autocomplete="off"
            required
          />
          <p :if={@setup.boards == []} id="sentry-no-board" class="text-body-sm text-graphite">
            This machine has no work board. Add one on the Board tab first.
          </p>
          <.picker
            :if={@setup.boards != []}
            id="sentry-board"
            name="board"
            label="Board that notes who watches"
            value={@setup.picked["board"] || @setup.boards |> hd() |> elem(0)}
            options={for {path, name} <- @setup.boards, do: {name, path}}
          />
          <p class="text-meta text-graphite">
            All your machines look at one ticket on this board first, so no error is asked about twice.
            For the first days Ontic only shows here what it would ask {@pm}. It wakes nobody and
            files nothing.
          </p>
          <.button
            type="submit"
            id="sentry-watch"
            disabled={@busy? or @setup.logins == [] or @setup.boards == []}
          >
            {if @busy?, do: "Asking your machines", else: "Start watching"}
          </.button>
        </.form>
      </div>
    </.sheet>
    """
  end

  defp time(nil), do: nil

  defp time(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end
end
