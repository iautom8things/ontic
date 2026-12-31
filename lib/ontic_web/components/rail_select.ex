defmodule OnticWeb.RailSelect do
  @moduledoc """
  Select mode in the rail and on /threads (ontic.web.shell.req.row_select): a checkbox on
  each row that can be put away, and one bar with Settle, Snooze, Pin and Done.

  `selecting` is nil outside the mode. In it, `slugs` are the rows picked and `note` says why
  the row they last tapped cannot be. The checkbox stands where the row's mark is
  (`.o-row-pick` in app.css), so no row moves, and the whole row is its target.

  Settle, Snooze and Pin go to the picked rows that are on the page and still can be put away,
  through `OnticWeb.RailTriage.tuck_all/2`. The mode stays on until Done or Escape.
  """
  use OnticWeb, :html

  alias OnticWeb.{RailTree, RailTriage}

  @type selecting :: nil | %{slugs: MapSet.t(String.t()), note: {String.t(), String.t()} | nil}

  @none %{slugs: MapSet.new(), note: nil}

  @doc "Runs one of the mode's events on a socket that keeps `selecting`."
  @spec event(String.t(), map(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def event("select_mode", _params, socket),
    do: assign(socket, :selecting, if(socket.assigns.selecting, do: nil, else: @none))

  def event(_event, _params, %{assigns: %{selecting: nil}} = socket), do: socket

  def event("select_row", %{"slug" => slug}, %{assigns: %{selecting: %{slugs: slugs}}} = socket) do
    slugs = if slug in slugs, do: MapSet.delete(slugs, slug), else: MapSet.put(slugs, slug)
    assign(socket, :selecting, %{slugs: slugs, note: nil})
  end

  def event("select_why", %{"name" => name, "why" => why}, socket),
    do: assign(socket, :selecting, %{socket.assigns.selecting | note: {name, why}})

  # The picks stay while a linked machine still answers for the batch before.
  def event("select_tuck", params, socket) do
    if RailTriage.tucking?(socket) do
      note = {"The last batch is still running.", "Try again in a moment."}
      assign(socket, :selecting, %{socket.assigns.selecting | note: note})
    else
      params |> RailTriage.tuck_all(socket) |> assign(:selecting, @none)
    end
  end

  @doc "Why `row` cannot be put away now, or nil when it can."
  @spec why_not(map()) :: String.t() | nil
  def why_not(%{offline: true, instance: name}), do: Ontic.Fleet.Reach.away(name)
  def why_not(%{tuck: :settled}), do: "It is settled already."
  def why_not(%{tuck: :snoozed}), do: "It is snoozed already."
  def why_not(%{ref: ref}) when is_binary(ref), do: "A worker cannot be settled."

  def why_not(%{instance: name, acts?: acts?}) when is_binary(name) and acts? != true,
    do: "Open it on #{name} to change it."

  def why_not(%{slug: "plain"}), do: "This chat always stays in the sidebar."
  def why_not(%{presence: :stuck}), do: "It is stuck. Dismiss or retry it."
  def why_not(%{presence: :waiting}), do: "It waits for you."
  def why_not(%{presence: :working}), do: "It is still working."

  def why_not(row),
    do: if(RailTree.works_below?(row), do: "What it started is still working.")

  @doc "The rows of `list` (`OnticWeb.RailList.list/2`) that are picked and can be put away."
  @spec chosen(map(), selecting()) :: [map()]
  def chosen(_list, nil), do: []

  def chosen(list, %{slugs: slugs}) do
    entries =
      list.pins.entries ++
        ((list.needs && list.needs.entries) || []) ++
        Enum.flat_map(list.days, & &1.entries) ++ list.aside ++ list.elsewhere

    entries
    |> Enum.flat_map(fn
      {:row, row} -> [row]
      {:group, group} -> group.members
      {:failures, failures} -> failures.rows
    end)
    |> RailTree.rows()
    |> Enum.filter(&(&1.slug in slugs and why_not(&1) == nil))
    |> Enum.uniq_by(& &1.slug)
  end

  attr :id, :string, required: true
  attr :selecting, :any, required: true
  attr :target, :any, default: nil
  attr :words, :boolean, default: false, doc: "reads Select, for the phone's bar"
  attr :class, :any, default: nil

  @doc "The quiet button that starts the mode and, pressed again, ends it."
  def toggle(%{words: true} = assigns) do
    ~H"""
    <.button
      id={@id}
      type="button"
      intent={:tertiary}
      aria-pressed={to_string(@selecting != nil)}
      phx-click={JS.push("select_mode", push(@target))}
      class={["aria-pressed:bg-hover", @class]}
    >
      Select
    </.button>
    """
  end

  def toggle(assigns) do
    ~H"""
    <.icon_button
      id={@id}
      icon="hero-check-micro"
      label="Select threads"
      title="Select threads"
      size="sm"
      aria-pressed={to_string(@selecting != nil)}
      phx-click={JS.push("select_mode", push(@target))}
      class={["o-select-icon aria-pressed:bg-hover", @class]}
    />
    """
  end

  attr :row, :map, required: true
  attr :dom, :string, required: true, doc: "the id of the row's link"
  attr :selecting, :any, required: true
  attr :target, :any, default: nil

  @doc "What a row carries in the mode, over its link and under its own buttons."
  def box(assigns) do
    assigns = assign(assigns, :why, why_not(assigns.row))

    ~H"""
    <input
      :if={!@why}
      type="checkbox"
      id={@dom <> "-pick"}
      class="o-row-pick"
      checked={@row.slug in @selecting.slugs}
      aria-label={"Select " <> @row.label}
      phx-click={JS.push("select_row", [value: %{slug: @row.slug}] ++ push(@target))}
    />
    <button
      :if={@why}
      type="button"
      id={@dom <> "-why"}
      class="o-row-pick"
      aria-disabled="true"
      aria-label={"Cannot select #{@row.label}. #{@why}"}
      title={@why}
      phx-click={JS.push("select_why", [value: %{name: @row.label, why: @why}] ++ push(@target))}
    >
    </button>
    """
  end

  attr :id, :string, required: true
  attr :rows, :list, required: true, doc: "chosen/2"
  attr :note, :any, default: nil, doc: "{name, why} of the row they last tapped in vain"
  attr :target, :any, default: nil
  attr :class, :any, default: nil, doc: "where it stands over the list"

  @doc "The one bar of the mode."
  def bar(assigns) do
    ask = fn rows -> Enum.map(rows, &Map.put(RailTriage.ask(&1), :name, &1.label)) end
    unpinned = Enum.reject(assigns.rows, &(&1[:pinned?] == true))
    pinned? = assigns.rows != [] and unpinned == []

    # Pin leaves out what is pinned already, so its Undo takes no older pin away.
    assigns =
      assign(assigns,
        count: length(assigns.rows),
        pinned?: pinned?,
        pins: ask.(if(pinned?, do: assigns.rows, else: unpinned)),
        ask: ask.(assigns.rows)
      )

    ~H"""
    <div
      id={@id}
      role="toolbar"
      aria-label="Selected threads"
      class={["layer-sticky border-t border-line bg-raised px-3 py-2", @class]}
    >
      <div :if={@note} id={@id <> "-note"} role="status" class="pb-1.5 text-meta">
        <p class="truncate font-medium text-ink">{elem(@note, 0)}</p>
        <p class="truncate text-ink-2" title={elem(@note, 1)}>{elem(@note, 1)}</p>
      </div>
      <%!-- The narrowest sidebar is 260 px. All four stay inside it, whatever the font. --%>
      <div class="flex flex-wrap items-center gap-1 @max-sm:-mx-1 @max-sm:[&_button:not([role=menuitem])]:px-1.5 @max-xs:[&_button:not([role=menuitem])]:px-1 @max-2xs:[&_button:not([role=menuitem])]:text-caption">
        <p id={@id <> "-count"} role="status" class="sr-only">{@count} picked</p>
        <.button
          id={@id <> "-settle"}
          type="button"
          size="sm"
          disabled={@count == 0}
          phx-click={tuck(@ask, @target, %{do: "settle"})}
        >
          Settle{if @count > 0, do: " #{@count}"}
        </.button>
        <.button
          :if={@count == 0}
          intent={:tertiary}
          id={@id <> "-no-snooze"}
          type="button"
          size="sm"
          disabled
        >
          Snooze
        </.button>
        <.menu
          :if={@count > 0}
          id={@id <> "-snooze"}
          label="Snooze until"
          title
          class="static! [&>[role=menu]]:right-auto [&>[role=menu]]:left-2 [&>[role=menu]]:min-w-0"
        >
          <:trigger
            label="Snooze"
            hide_chevron
            class="o-button min-h-(--o-control-sm) rounded-md border border-transparent px-3 text-meta font-medium text-ink-2 hover:bg-hover hover:text-ink max-desk:min-h-(--o-hit)"
          >
            Snooze
          </:trigger>
          <:item
            id={@id <> "-hour"}
            icon={Ontic.Icons.of(:time, :mini)}
            on_pick={tuck(@ask, @target, %{do: "snooze", pick: "hour"})}
          >
            In 1 hour
          </:item>
          <:item
            id={@id <> "-tomorrow"}
            icon="hero-sun-mini"
            on_pick={tuck(@ask, @target, %{do: "snooze", pick: "tomorrow"})}
          >
            Tomorrow at {Ontic.Stamp.wall("09:00")}
          </:item>
          <:item
            id={@id <> "-monday"}
            icon="hero-calendar-mini"
            on_pick={tuck(@ask, @target, %{do: "snooze", pick: "monday"})}
          >
            Next Monday at {Ontic.Stamp.wall("09:00")}
          </:item>
        </.menu>
        <.button
          id={@id <> "-pin"}
          intent={:tertiary}
          type="button"
          size="sm"
          disabled={@count == 0}
          phx-click={tuck(@pins, @target, %{do: if(@pinned?, do: "unpin", else: "pin")})}
        >
          {if(@pinned?, do: "Unpin", else: "Pin")}
        </.button>
        <.button
          id={@id <> "-done"}
          type="button"
          intent={:tertiary}
          size="sm"
          class="ml-auto"
          data-select-done
          phx-click={JS.push("select_mode", push(@target))}
        >
          Done
        </.button>
      </div>
    </div>
    """
  end

  defp tuck(rows, target, what),
    do: JS.push("select_tuck", [value: Map.put(what, :rows, rows)] ++ push(target))

  defp push(nil), do: []
  defp push(target), do: [target: target]
end
