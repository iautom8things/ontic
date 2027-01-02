defmodule OnticWeb.ThreadLineage do
  @moduledoc """
  The workbench's Lineage: who started this thread, what it started that runs or is idle, its
  program's own subagents, and what is over behind one line (ontic.web.threads.req.lineage).

  It is a component of its own because it looks again every few seconds while it is open, and
  that must draw nothing else in the workbench or the thread again. Closed, it reads nothing.
  """
  use OnticWeb, :live_component

  alias Ontic.Agents.Presence
  alias Ontic.Harness.Models
  alias Ontic.Threads.Lineage, as: Record
  alias OnticWeb.Components.Marks
  alias OnticWeb.FlowView
  alias OnticWeb.ShellComponents
  alias OnticWeb.ThreadLive.Lineage

  import OnticWeb.ThreadComponents, only: [clock: 1]

  @every 5_000
  # While nothing runs, since a thread that starts or ends says so by itself (`threads`).
  @quiet 30_000
  # The record is read again after so many looks, also when no row says that something ended.
  @looks 6
  @live [:working, :waiting]
  @dots %{working: "o-live-dot bg-live shadow-glow-live", stuck: "bg-stuck"}

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       place: nil,
       now: nil,
       record: nil,
       doing: %{},
       looks: 0,
       limit: Record.page(),
       completed?: false,
       unfolded: MapSet.new(),
       turned: MapSet.new(),
       timer: nil,
       quiet?: false,
       ruled: false,
       below?: false
     )}
  end

  @impl Phoenix.LiveComponent
  def update(%{look: timer}, %{assigns: %{timer: timer, open: true}} = socket),
    do: {:ok, socket |> look() |> wait()}

  def update(%{look: _stopped}, socket), do: {:ok, socket}

  def update(assigns, %{assigns: before} = socket) do
    socket = assign(socket, assigns)
    now = socket.assigns

    cond do
      not now.open or not connected?(socket) ->
        {:ok, assign(socket, timer: nil)}

      now.place != before.place or now.focus != before[:focus] ->
        {:ok, socket |> assign(now: nil, record: nil, doing: %{}) |> look() |> wait()}

      before.timer == nil ->
        {:ok, socket |> look() |> wait()}

      now.threads != before[:threads] ->
        {:ok, look(socket)}

      true ->
        {:ok, socket}
    end
  end

  defp wait(socket) do
    timer = make_ref()
    quiet? = quiet?(socket.assigns)
    send_update_after(socket.assigns.myself, [look: timer], if(quiet?, do: @quiet, else: @every))
    assign(socket, timer: timer, quiet?: quiet?)
  end

  defp quiet?(%{now: nil}), do: false

  defp quiet?(%{now: now, record: record}),
    do: now.running == [] and (record == nil or record.waiting == [])

  defp look(socket) do
    asked = Map.take(socket.assigns, [:place, :threads, :focus])
    start_async(socket, :now, fn -> Lineage.now(asked) end)
  end

  defp read(%{assigns: assigns} = socket) do
    asked = asked(assigns)
    start_async(socket, :record, fn -> {asked, Lineage.newest(asked)} end)
  end

  defp asked(%{now: now} = assigns),
    do: assigns |> Map.take([:place, :focus]) |> Map.put(:key, now.key)

  @impl Phoenix.LiveComponent
  # One that ended or was put away has no row any more, and then the record has it. The record
  # alone says how far a flow is.
  def handle_async(:now, {:ok, now}, %{assigns: %{now: before, record: record}} = socket) do
    looks = socket.assigns.looks + 1
    flows? = record != nil and Enum.any?(record.waiting, &(&1.kind == :flow))
    quiet? = socket.assigns.quiet?
    read? = record == nil or flows? or quiet? or looks >= @looks or keys(now) != keys(before)
    # What a worker on a linked machine does now stands in its row.
    if Enum.any?(now.running, &(&1.kind == :worker and &1.host != nil)),
      do: Ontic.Fleet.Peer.look()

    socket = assign(socket, now: now, looks: if(read?, do: 0, else: looks))
    # Something runs again, so the long pause is over.
    socket = if quiet? and not quiet?(socket.assigns), do: wait(socket), else: socket
    {:noreply, socket |> ask() |> then(&if(read?, do: read(&1), else: &1))}
  end

  def handle_async(:doing, {:ok, doing}, socket), do: {:noreply, assign(socket, doing: doing)}

  # A page of the thread or the focus before is dropped.
  def handle_async(page, {:ok, {asked, read}}, %{assigns: assigns} = socket)
      when page in [:record, :further] do
    if assigns.now != nil and asked(assigns) == asked,
      do: {:noreply, assign(socket, record: Lineage.put(assigns.record, read))},
      else: {:noreply, socket}
  end

  # What stands there stays until the next look.
  def handle_async(_read, {:exit, _reason}, socket), do: {:noreply, socket}

  # After the rows, so a machine that is slow to answer holds none of them up.
  defp ask(%{assigns: %{now: now, record: record}} = socket) do
    steps = for flow <- (record && record.waiting) || [], do: steps(flow)
    members = List.flatten([now.running | steps])
    start_async(socket, :doing, fn -> Lineage.doing(members) end)
  end

  defp steps(flow), do: for(phase <- flow[:phases] || [], member <- phase.members, do: member)

  defp keys(nil), do: []
  defp keys(now), do: for(member <- now.running ++ now.idle, do: {member.key, member.presence})

  @impl Phoenix.LiveComponent
  def handle_event("completed", _params, socket),
    do: {:noreply, update(socket, :completed?, &(!&1))}

  def handle_event("more", _params, %{assigns: %{record: %{} = record} = assigns} = socket) do
    asked = asked(assigns)

    {:noreply,
     socket
     |> update(:limit, &(&1 + Record.page()))
     |> start_async(:further, fn -> {asked, Lineage.further(asked, record)} end)}
  end

  def handle_event("more", _params, socket), do: {:noreply, socket}

  def handle_event("native", %{"id" => id}, socket),
    do: {:noreply, update(socket, :unfolded, &turn(&1, id))}

  def handle_event("flow", %{"id" => id}, socket),
    do: {:noreply, update(socket, :turned, &turn(&1, id))}

  # Only what a row here offers, so the page stops nothing that this thread does not show.
  def handle_event("stop_member", %{"id" => key}, socket) do
    %{running: running, idle: idle} = shown(socket.assigns)
    member = Enum.find(running ++ idle, &(&1.key == key))

    if stop = member && Lineage.stop(member, socket.assigns.place),
      do: send(self(), {:stop_one, stop})

    {:noreply, socket}
  end

  defp turn(ids, id), do: if(id in ids, do: MapSet.delete(ids, id), else: MapSet.put(ids, id))

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, shown(assigns))
    assigns = assign(assigns, room: room(assigns.running, assigns.place))

    ~H"""
    <div id={@id} class="peer" data-any={@any?}>
      <section
        :if={@any?}
        id="workbench-lineage"
        aria-labelledby="workbench-lineage-title"
        class={["@container pb-2", (@ruled || !@alone) && "mt-2 border-t border-line pt-1"]}
      >
        <div class="flex min-h-(--o-hit) items-center justify-between gap-2 desk:min-h-(--o-row)">
          <h3 id="workbench-lineage-title" class="text-meta font-semibold text-ink-2">Lineage</h3>
          <ShellComponents.badge :if={@live > 0} tone={:quiet}>{@live} live</ShellComponents.badge>
        </div>

        <div :if={@parent} id="lineage-parent">
          <.part_head label="Spawned by" />
          <.member member={@parent} parent place={@place} />
        </div>
        <div :if={@running != []} id="lineage-running">
          <.part_head label="Running" count={length(@running)} />
          <.entry
            :for={member <- @running}
            member={member}
            turned={@turned}
            target={@myself}
            place={@place}
            room={@room}
          />
        </div>
        <div :if={@idle != []} id="lineage-idle">
          <.part_head label={Presence.word(:idle)} count={length(@idle)} />
          <.member :for={member <- @idle} member={member} target={@myself} place={@place} />
        </div>
        <div :if={@natives != []} id="lineage-native">
          <.part_head label="Native subagents" count={length(@natives)} />
          <.native_agent
            :for={item <- @natives}
            item={item}
            unfolded={item.work_id in @unfolded}
            transcript={@transcript && @transcript.(item.work_id)}
            target={@myself}
          />
        </div>
        <div :if={@total > 0}>
          <.button
            id="lineage-completed-toggle"
            type="button"
            intent={:tertiary}
            size="sm"
            aria-expanded={to_string(@completed?)}
            aria-controls="lineage-completed"
            phx-click="completed"
            phx-target={@myself}
            class="-ml-2"
          >
            <.icon name="hero-chevron-right-micro" class={["size-4", @completed? && "rotate-90"]} />
            {if @completed?, do: "Hide", else: "Show"} {@total} completed
          </.button>
          <div :if={@completed?} id="lineage-completed">
            <.entry
              :for={member <- @completed}
              member={member}
              turned={@turned}
              target={@myself}
              place={@place}
            />
            <.button
              :if={@more?}
              id="lineage-more"
              type="button"
              intent={:tertiary}
              size="sm"
              phx-click="more"
              phx-target={@myself}
              class="-ml-2"
            >
              Show more
            </.button>
          </div>
        </div>
      </section>
      <.empty_state
        :if={@alone and !@below? and @record != nil and !@any?}
        id="workbench-empty"
        icon="hero-check-circle"
      >
        Nothing waits for you in this thread.
      </.empty_state>
    </div>
    """
  end

  # What stands behind the clock of a row here. A row without it leaves its room, so that all
  # clocks end in one place.
  defp room(members, place) do
    %{
      arrow?: Enum.any?(members, &match?(%{phases: [_ | _]}, &1)),
      stop?: Enum.any?(members, &Lineage.stop(&1, place))
    }
  end

  # The rows and the record can name one twice for a moment, as when it ends. What runs counts.
  defp shown(%{now: now, record: record, native: native, limit: limit, doing: doing}) do
    now = now || %{parent: nil, running: [], idle: [], over: []}

    record =
      record || %{parent: nil, waiting: [], completed: [], total: 0, native: [], more?: false}

    {queued, snoozed} = Enum.split_with(record.waiting, &(&1.presence != :snoozed))
    # A flow's step is a helper too, and stands under its flow.
    in_flows = MapSet.new(Enum.flat_map(queued, &steps/1), &Lineage.id/1)

    running =
      now.running
      |> Enum.reject(&(Lineage.id(&1) in in_flows))
      |> Enum.concat(queued)
      |> Enum.uniq_by(& &1.key)
      |> Enum.map(&put_tool(&1, doing))

    busy = MapSet.new(running, & &1.key)

    all = Enum.uniq_by(now.over ++ record.completed, & &1.key)
    completed = Enum.reject(all, &(&1.key in busy))
    over = MapSet.new(completed, & &1.key)

    idle =
      (now.idle ++ snoozed)
      |> Enum.uniq_by(& &1.key)
      |> Enum.reject(&(&1.key in over or &1.key in busy))

    # What ran last leaves its row here until the next turn.
    natives = Enum.uniq_by(native ++ record.native, & &1.work_id)
    parent = now.parent || record.parent
    parent = if parent && parent.path == nil && record.parent, do: record.parent, else: parent

    %{
      parent: parent,
      running: running,
      idle: idle,
      natives: natives,
      live: Enum.count(running, &(&1.presence in @live)),
      completed: completed |> Enum.sort_by(&at/1, {:desc, DateTime}) |> Enum.take(limit),
      more?: record.more? or length(completed) > limit,
      total: length(now.over) + record.total - (length(all) - length(completed)),
      any?: parent != nil or running != [] or idle != [] or natives != [] or completed != []
    }
  end

  defp put_tool(%{phases: phases} = flow, doing) do
    put = &Enum.map(&1, fn member -> put_tool(member, doing) end)
    %{flow | phases: for(phase <- phases, do: %{phase | members: put.(phase.members)})}
  end

  defp put_tool(member, doing), do: Map.put_new(member, :tool, nil) |> tool(doing)

  defp tool(%{tool: nil, presence: :working} = member, doing),
    do: %{member | tool: doing[Lineage.id(member)]}

  defp tool(member, _doing), do: member

  defp at(member), do: member.at || ~U[1970-01-01 00:00:00Z]

  attr :label, :string, required: true
  attr :count, :integer, default: nil

  defp part_head(assigns) do
    ~H"""
    <h4 class="flex min-h-7 items-center justify-between text-caption font-semibold text-graphite">
      {@label}<span :if={@count} class="tabular-nums">{@count}</span>
    </h4>
    """
  end

  attr :member, :map, required: true
  attr :turned, :any, required: true
  attr :target, :any, required: true
  attr :place, :any, required: true
  attr :room, :map, default: %{}

  # A flow has no thread of its own, so its row opens where it stands. One that runs starts open.
  defp entry(%{member: %{phases: [_ | _]}} = assigns) do
    assigns =
      assign(assigns,
        open?: is_nil(assigns.member.outcome) != assigns.member.key in assigns.turned
      )

    ~H"""
    <div>
      <.stoppable member={@member} target={@target} place={@place} room={@room}>
        <button
          id={dom(@member)}
          type="button"
          data-control
          data-item
          data-lineage={@member.key}
          aria-expanded={to_string(@open?)}
          aria-controls={dom(@member) <> "-phases"}
          phx-click="flow"
          phx-value-id={@member.key}
          phx-target={@target}
          class={[row(), "cursor-pointer rounded-md text-left hover:bg-hover"]}
        >
          <.member_words member={@member} parent={false} place={@place} />
          <.icon
            name="hero-chevron-down-micro"
            class={["size-4 shrink-0 text-icon", @open? && "rotate-180"]}
          />
        </button>
      </.stoppable>
      <ol :if={@open?} id={dom(@member) <> "-phases"} class="mb-2 ml-2 border-l border-line pl-4">
        <li :for={phase <- @member.phases}>
          <h5 class="flex min-h-7 items-center justify-between text-caption text-graphite">
            {phase.name}<span>{phase_word(phase.state)}</span>
          </h5>
          <.member :for={member <- phase.members} member={member} place={@place} room={@room} />
        </li>
        <li :if={path = Lineage.card(@member)}>
          <.button
            id={dom(@member) <> "-card"}
            intent={:tertiary}
            size="sm"
            navigate={path}
            class="-ml-2"
          >
            Open the full card
          </.button>
        </li>
      </ol>
    </div>
    """
  end

  defp entry(assigns),
    do: ~H"<.member member={@member} target={@target} place={@place} room={@room} />"

  attr :member, :map, required: true
  attr :target, :any, required: true
  attr :place, :any, required: true
  attr :room, :map, required: true
  slot :inner_block, required: true

  # A worker or a flow that is not over has Stop beside its row, where it works at once.
  defp stoppable(assigns) do
    stop = assigns.target && Lineage.stop(assigns.member, assigns.place)
    assigns = assign(assigns, stop: stop, word: stop && word(elem(stop, 0)))

    ~H"""
    {if !@stop and !@room[:stop?], do: render_slot(@inner_block)}
    <div :if={@stop || @room[:stop?]} class="flex min-w-0 items-center gap-1">
      {render_slot(@inner_block)}
      <span :if={!@stop} class="w-(--o-control-sm) shrink-0 max-desk:w-(--o-hit)"></span>
      <.icon_button
        :if={@stop}
        id={dom(@member) <> "-stop"}
        icon={if @word == "Dismiss", do: "hero-x-mark-micro", else: "hero-stop-micro"}
        label={@word <> " " <> @member.name}
        title={@word}
        size="sm"
        phx-click="stop_member"
        phx-value-id={@member.key}
        phx-target={@target}
      />
    </div>
    """
  end

  defp phase_word(:running), do: Presence.word(:working)
  defp phase_word(:pending), do: "Queued"
  defp phase_word(state), do: state |> to_string() |> String.capitalize()

  defp word(:flow), do: "Cancel"
  defp word(act), do: String.capitalize(act)

  attr :member, :map, required: true
  attr :parent, :boolean, default: false
  attr :target, :any, default: nil, doc: "with it the row has its Stop"
  attr :place, :any, default: nil
  attr :room, :map, default: %{}

  defp member(%{member: %{path: nil}} = assigns) do
    ~H"""
    <.stoppable member={@member} target={nil} place={@place} room={@room}>
      <div id={dom(@member)} data-lineage={@member.key} class={row()}>
        <.member_words
          member={@member}
          parent={@parent}
          place={@place}
          arrow={@room[:arrow?]}
        />
      </div>
    </.stoppable>
    """
  end

  # The one they go to opens with its own workbench, so the way back is in the same place. On
  # the phone the sheet would cover what they came for.
  defp member(assigns) do
    ~H"""
    <.stoppable member={@member} target={@target} place={@place} room={@room}>
      <.link
        id={dom(@member)}
        data-control
        data-item
        data-lineage={@member.key}
        data-phone-href={@member.path}
        patch={@member.path <> "?workbench=all"}
        class={[row(), "rounded-md hover:bg-hover"]}
      >
        <.member_words
          member={@member}
          parent={@parent}
          place={@place}
          arrow={@room[:arrow?]}
        />
      </.link>
    </.stoppable>
    """
  end

  # In the narrow card of a pair a row grows by a line before it cuts a name, a model or a tool.
  defp row,
    do:
      "flex h-13 w-full min-w-0 items-center gap-2.5 max-desk:h-(--o-row-lg) desk:@max-sm:h-auto desk:@max-sm:min-h-13 desk:@max-sm:flex-wrap desk:@max-sm:gap-y-0.5 desk:@max-sm:py-1.5"

  defp dom(member), do: "lineage-" <> Regex.replace(~r/[^A-Za-z0-9_-]/, member.key, "-")

  attr :member, :map, required: true
  attr :parent, :boolean, required: true
  attr :place, :any, required: true
  attr :arrow, :boolean, default: false, doc: "keeps the room of the arrow that other rows have"

  defp member_words(assigns) do
    ~H"""
    <span class="grid size-4 shrink-0 place-items-center" aria-hidden="true">
      <.icon :if={@parent} name="hero-arrow-up-micro" class="size-4 text-icon" />
      <.state :if={!@parent} member={@member} />
    </span>
    <span class="grid min-w-0 flex-1">
      <span class={[
        "truncate text-body-sm desk:@max-sm:whitespace-normal",
        if(@member.outcome, do: "text-ink-2", else: "font-semibold text-ink")
      ]}>
        {@member.name}
      </span>
      <span
        :if={@member.harness || @member.model || says(@member)}
        class="flex min-w-0 items-center gap-x-1 text-caption text-graphite desk:@max-sm:flex-wrap"
      >
        <Marks.harness_mark :if={@member.harness} harness={@member.harness} class="mr-0.5 size-3" />
        <span :if={model(@member)} class="min-w-0 truncate">{model(@member)}</span>
        <span :if={says(@member)} class="shrink-0 whitespace-nowrap">
          <span :if={model(@member)} aria-hidden="true">·</span> {says(@member)}
        </span>
        <span :if={@member[:tool]} class="min-w-0 flex-1 truncate desk:@max-sm:flex-auto">
          <span aria-hidden="true" class="desk:@max-sm:hidden">·</span>
          <span class="font-mono text-ink-2">{@member.tool}</span>
        </span>
      </span>
    </span>
    <%!-- There the machine has a line of its own, under the words. --%>
    <span
      :if={elsewhere?(@member, @place)}
      class="order-1 hidden basis-full desk:@max-sm:block"
      aria-hidden="true"
    >
    </span>
    <Marks.instance_tag
      :if={elsewhere?(@member, @place)}
      name={@member.host}
      variant={:pill}
      class="max-w-24 desk:@max-sm:order-1 desk:@max-sm:ml-6.5"
    />
    <.clock
      :if={!@parent && @member.presence == :working && @member.since}
      id={dom(@member) <> "-clock"}
      since={@member.since}
      long
      class="shrink-0 text-caption text-graphite"
    />
    <span :if={@arrow} class="size-4 shrink-0"></span>
    """
  end

  # The page of a linked thread names its machine in the header, so a row names another one alone.
  defp elsewhere?(%{host: host}, {host, _slug}), do: false
  defp elsewhere?(%{host: host}, _place), do: host != nil

  attr :member, :map, required: true

  defp state(%{member: %{outcome: word}} = assigns) when is_binary(word) do
    ~H"""
    <.icon
      name={if gone?(@member.outcome), do: "hero-x-mark-micro", else: "hero-check-micro"}
      class="size-4 text-icon"
    />
    """
  end

  defp state(assigns) do
    ~H"""
    <%!-- Waiting on the owner has the diamond it has everywhere. --%>
    <i :if={@member.presence == :waiting} class="size-2 rotate-45 rounded-2xs bg-turn-ink"></i>
    <i :if={@member.presence != :waiting} class={["size-2 rounded-round", dot(@member.presence)]}></i>
    """
  end

  defp dot(presence), do: @dots[presence] || "border border-line-strong"

  # A name as Claude Opus 5.6 · High repeats what the mark beside it says.
  defp model(%{model: nil}), do: nil
  defp model(%{harness: nil, model: model}), do: model

  defp model(%{harness: harness, model: model}),
    do: String.replace_prefix(model, Models.name(harness) <> " ", "")

  defp says(%{phases: [_ | _] = phases, outcome: nil} = flow) do
    done = Enum.count(phases, &(&1.state == :completed))

    said = [
      flow.mode && FlowView.mode_label(flow.mode),
      "#{done} of #{length(phases)} stages done"
    ]

    said |> Enum.filter(& &1) |> Enum.join(" · ")
  end

  defp says(%{outcome: word, at: at}) when is_binary(word),
    do: if(at, do: word <> " · " <> Ontic.Stamp.stamp(at, DateTime.utc_now()), else: word)

  defp says(%{presence: :queued}), do: "Queued"
  defp says(%{presence: :snoozed}), do: "Snoozed"
  defp says(%{presence: state}) when state in [:waiting, :stuck], do: Presence.word(state)
  defp says(_working_or_idle), do: nil

  defp gone?(word), do: word not in ~w(Finished Merged Answered Settled Archived Completed)

  attr :item, :map, required: true
  attr :unfolded, :boolean, required: true
  attr :transcript, :string, default: nil, doc: "the page with its drawer open"
  attr :target, :any, required: true

  # It has no thread of its own, so its row opens where it stands.
  defp native_agent(assigns) do
    ~H"""
    <div>
      <button
        id={"lineage-native-" <> @item.work_id}
        type="button"
        data-control
        data-item
        aria-expanded={to_string(@unfolded)}
        aria-controls={"lineage-native-" <> @item.work_id <> "-more"}
        phx-click="native"
        phx-value-id={@item.work_id}
        phx-target={@target}
        class={[row(), "cursor-pointer rounded-md text-left hover:bg-hover"]}
      >
        <span class="grid size-4 shrink-0 place-items-center" aria-hidden="true">
          <i
            :if={@item.status == :running}
            class="o-live-dot size-2 rounded-round bg-live shadow-glow-live"
          >
          </i>
          <.icon
            :if={@item.status != :running}
            name={if @item.status == :completed, do: "hero-check-micro", else: "hero-x-mark-micro"}
            class="size-4 text-icon"
          />
        </span>
        <span class="grid min-w-0 flex-1">
          <span class="truncate text-body-sm font-semibold text-ink desk:@max-sm:whitespace-normal">
            {@item.name || "Subagent"}
          </span>
          <span class="truncate text-caption text-graphite tabular-nums desk:@max-sm:whitespace-normal">
            {native_words(@item)}
          </span>
        </span>
        <.clock
          :if={@item.status == :running && @item.started_at}
          id={"lineage-native-" <> @item.work_id <> "-clock"}
          since={@item.started_at}
          long
          class="shrink-0 text-caption text-graphite"
        />
        <.icon
          name="hero-chevron-down-micro"
          class={["size-4 shrink-0 text-icon", @unfolded && "rotate-180"]}
        />
      </button>
      <div
        :if={@unfolded}
        id={"lineage-native-" <> @item.work_id <> "-more"}
        class="mb-2 ml-6.5 grid gap-1 rounded-md bg-well px-3 py-2 text-meta wrap-anywhere text-ink-2"
      >
        <p>
          {native_says(@item)}
        </p>
        <.button
          :if={@transcript}
          id={"lineage-native-" <> @item.work_id <> "-open"}
          intent={:tertiary}
          size="sm"
          patch={@transcript}
          class="-ml-3 justify-self-start"
        >
          {if @item.kind == :workflow, do: "Open workflow", else: "Open transcript"}
        </.button>
      </div>
    </div>
    """
  end

  # A tool that Ontic does not know has no words, and never shows its wire name.
  defp native_says(%{summary: summary}) when is_binary(summary), do: summary

  defp native_says(%{status: :running, last_action: tool}),
    do: (tool && Ontic.Activity.doing(tool)) || Presence.word(:working)

  defp native_says(_over), do: "It left no summary."

  defp native_words(item) do
    uses = item.tool_uses || 0

    [
      item.agent_type,
      OnticWeb.ThreadComponents.subagent_words(item),
      if(uses > 0, do: "#{uses} #{if uses == 1, do: "tool", else: "tools"}"),
      if((item.tokens || 0) > 0, do: OnticWeb.ThreadComponents.tokens(item.tokens) <> " tokens")
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
    |> case do
      "" -> if item.status == :running, do: Presence.word(:working), else: "Finished"
      words -> words
    end
  end
end
