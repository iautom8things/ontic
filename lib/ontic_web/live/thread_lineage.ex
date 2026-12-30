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
  alias OnticWeb.ShellComponents
  alias OnticWeb.ThreadLive.Lineage

  import OnticWeb.ThreadComponents, only: [clock: 1]

  @every 5_000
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
       looks: 0,
       limit: Record.page(),
       completed?: false,
       unfolded: MapSet.new(),
       timer: nil,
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
        {:ok, socket |> assign(now: nil, record: nil) |> look() |> wait()}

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
    send_update_after(socket.assigns.myself, [look: timer], @every)
    assign(socket, timer: timer)
  end

  defp look(socket) do
    asked = Map.take(socket.assigns, [:place, :threads, :focus])
    start_async(socket, :now, fn -> Lineage.now(asked) end)
  end

  defp read(%{assigns: %{now: now, limit: limit} = assigns} = socket) do
    asked = assigns |> Map.take([:place, :focus]) |> Map.put(:key, now.key)
    start_async(socket, :record, fn -> Lineage.record(asked, limit: limit) end)
  end

  @impl Phoenix.LiveComponent
  # One that ended or was put away has no row any more, and then the record has it.
  def handle_async(:now, {:ok, now}, %{assigns: %{now: before, record: record}} = socket) do
    looks = socket.assigns.looks + 1
    read? = record == nil or looks >= @looks or keys(now) != keys(before)
    socket = assign(socket, now: now, looks: if(read?, do: 0, else: looks))
    {:noreply, if(read?, do: read(socket), else: socket)}
  end

  def handle_async(:record, {:ok, record}, socket), do: {:noreply, assign(socket, record: record)}

  # What stands there stays until the next look.
  def handle_async(_read, {:exit, _reason}, socket), do: {:noreply, socket}

  defp keys(nil), do: []
  defp keys(now), do: for(member <- now.running ++ now.idle, do: {member.key, member.presence})

  @impl Phoenix.LiveComponent
  def handle_event("completed", _params, socket),
    do: {:noreply, update(socket, :completed?, &(!&1))}

  def handle_event("more", _params, socket),
    do: {:noreply, socket |> update(:limit, &(&1 + Record.page())) |> read()}

  def handle_event("native", %{"id" => id}, socket) do
    {:noreply,
     update(socket, :unfolded, fn ids ->
       if id in ids, do: MapSet.delete(ids, id), else: MapSet.put(ids, id)
     end)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, shown(assigns))

    ~H"""
    <div id={@id} class="peer" data-any={@any?}>
      <section
        :if={@any?}
        id="workbench-lineage"
        aria-labelledby="workbench-lineage-title"
        class={["pb-2", !@alone && "mt-2 border-t border-line pt-1"]}
      >
        <div class="flex min-h-(--o-hit) items-center justify-between gap-2 desk:min-h-(--o-row)">
          <h3 id="workbench-lineage-title" class="text-meta font-semibold text-ink-2">Lineage</h3>
          <ShellComponents.badge :if={@live > 0} tone={:quiet}>{@live} live</ShellComponents.badge>
        </div>

        <div :if={@parent} id="lineage-parent">
          <.part_head label="Spawned by" />
          <.member member={@parent} parent />
        </div>
        <div :if={@running != []} id="lineage-running">
          <.part_head label="Running" count={length(@running)} />
          <.member :for={member <- @running} member={member} />
        </div>
        <div :if={@idle != []} id="lineage-idle">
          <.part_head label={Presence.word(:idle)} count={length(@idle)} />
          <.member :for={member <- @idle} member={member} />
        </div>
        <div :if={@natives != []} id="lineage-native">
          <.part_head label="Native subagents" count={length(@natives)} />
          <.native_agent
            :for={item <- @natives}
            item={item}
            unfolded={item.work_id in @unfolded}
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
            <.member :for={member <- @completed} member={member} />
            <.button
              :if={@total > length(@completed)}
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

  # The rows and the record can name one twice for a moment, as when it ends. What runs counts.
  defp shown(%{now: now, record: record, native: native, limit: limit}) do
    now = now || %{parent: nil, running: [], idle: [], over: []}
    record = record || %{parent: nil, waiting: [], completed: [], total: 0, native: []}
    {queued, snoozed} = Enum.split_with(record.waiting, &(&1.presence != :snoozed))
    running = Enum.uniq_by(now.running ++ queued, & &1.key)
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
      total: length(now.over) + record.total - (length(all) - length(completed)),
      any?: parent != nil or running != [] or idle != [] or natives != [] or completed != []
    }
  end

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
  attr :parent, :boolean, default: false

  defp member(%{member: %{path: nil}} = assigns) do
    ~H"""
    <div id={dom(@member)} data-lineage={@member.key} class={row()}>
      <.member_words member={@member} parent={@parent} />
    </div>
    """
  end

  # The one they go to opens with its own workbench, so the way back is in the same place. On
  # the phone the sheet would cover what they came for.
  defp member(assigns) do
    ~H"""
    <.link
      id={dom(@member)}
      data-control
      data-item
      data-lineage={@member.key}
      data-phone-href={@member.path}
      patch={@member.path <> "?workbench=all"}
      class={[row(), "rounded-md hover:bg-hover"]}
    >
      <.member_words member={@member} parent={@parent} />
    </.link>
    """
  end

  defp row, do: "flex h-13 w-full min-w-0 items-center gap-2.5 max-desk:h-(--o-row-lg)"

  defp dom(member), do: "lineage-" <> Regex.replace(~r/[^A-Za-z0-9_-]/, member.key, "-")

  attr :member, :map, required: true
  attr :parent, :boolean, required: true

  defp member_words(assigns) do
    ~H"""
    <span class="grid size-4 shrink-0 place-items-center" aria-hidden="true">
      <.icon :if={@parent} name="hero-arrow-up-micro" class="size-4 text-icon" />
      <.state :if={!@parent} member={@member} />
    </span>
    <span class="grid min-w-0 flex-1">
      <span class={[
        "truncate text-body-sm",
        if(@member.outcome, do: "text-ink-2", else: "font-semibold text-ink")
      ]}>
        {@member.name}
      </span>
      <span
        :if={@member.harness || @member.model || says(@member)}
        class="flex min-w-0 items-center gap-1.5 text-caption text-graphite"
      >
        <Marks.harness_mark :if={@member.harness} harness={@member.harness} class="size-3" />
        <span :if={model(@member)} class="min-w-0 truncate">{model(@member)}</span>
        <span :if={says(@member)} class="shrink-0 whitespace-nowrap">
          <span :if={model(@member)} aria-hidden="true">·</span> {says(@member)}
        </span>
        <span :if={@member[:tool]} class="min-w-0 flex-1 truncate">
          <span aria-hidden="true">·</span>
          <span class="font-mono text-ink-2">{@member.tool}</span>
        </span>
      </span>
    </span>
    <Marks.instance_tag :if={@member.host} name={@member.host} variant={:pill} class="max-w-24" />
    <.clock
      :if={!@parent && @member.presence == :working && @member.since}
      id={dom(@member) <> "-clock"}
      since={@member.since}
      long
      class="shrink-0 text-caption text-graphite"
    />
    """
  end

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

  defp says(%{outcome: word, at: at}) when is_binary(word),
    do: if(at, do: word <> " · " <> Ontic.Stamp.stamp(at, DateTime.utc_now()), else: word)

  defp says(%{presence: :queued}), do: "Queued"
  defp says(%{presence: :snoozed}), do: "Snoozed"
  defp says(%{presence: state}) when state in [:waiting, :stuck], do: Presence.word(state)
  defp says(_working_or_idle), do: nil

  defp gone?(word), do: word not in ~w(Finished Merged Answered Settled Archived Completed)

  attr :item, :map, required: true
  attr :unfolded, :boolean, required: true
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
          <span class="truncate text-body-sm font-semibold text-ink">{@item.name || "Subagent"}</span>
          <span class="truncate text-caption text-graphite tabular-nums">{native_words(@item)}</span>
        </span>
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
          {@item.summary || @item.last_action ||
            if(@item.status == :running, do: Presence.word(:working), else: "It left no summary.")}
        </p>
      </div>
    </div>
    """
  end

  defp native_words(item) do
    uses = item.tool_uses || 0

    [
      item[:model] && OnticWeb.ThreadComponents.subagent_words(item),
      if(!item[:model], do: item.agent_type),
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
