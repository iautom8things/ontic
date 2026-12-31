defmodule OnticWeb.MemoryLive.Linked do
  @moduledoc """
  The facts or decisions of one linked machine on /memory (ontic.web.shell.req.linked_memory), or
  with `project` those of one project on its page there (ontic.web.project.req.linked_facts), all
  of them or a `list` (ontic.web.project.req.linked_truth_lists).
  It asks that machine through `OnticWeb.LinkedMemory` when it opens, when a filter changes and
  after each tap. A row opens in its place with Confirm, Correct and Retract. One that this
  machine has too opens here, since both keep it the same.
  """
  use OnticWeb, :live_component

  import OnticWeb.FactComponents, only: [fact_lamps: 1, fact_row: 1, marks: 1]

  alias Ontic.Fleet.Remote
  alias Ontic.Stamp
  alias OnticWeb.{Glyphs, LinkedMemory, MemoryThings}

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       wanted: nil,
       writes: 0,
       merge?: false,
       rows: nil,
       next: nil,
       error: nil,
       open: nil,
       correcting: nil,
       busy?: false,
       acting?: false,
       said: nil
     )}
  end

  # What the page did there with one of them, or nil when only the list may be another.
  @impl Phoenix.LiveComponent
  def update(%{said: said}, socket),
    do: {:ok, socket |> assign(said: said, open: nil, correcting: nil) |> read()}

  def update(assigns, socket) do
    params = Map.take(assigns, [:tab, :q, :domain, :review, :project, :list, :subject])
    wanted = {assigns.machine, params}
    writes = assigns[:writes] || 0
    changed? = {wanted, writes} != {socket.assigns.wanted, socket.assigns.writes}
    socket = assign(socket, Map.take(assigns, [:id, :machine, :tab, :glyphs, :writes, :merge?]))

    if changed?,
      do:
        {:ok,
         socket
         |> assign(wanted: wanted, rows: nil, next: nil, open: nil, correcting: nil, said: nil)
         |> read()},
      else: {:ok, socket}
  end

  defp read(socket, from \\ nil) do
    {machine, params} = socket.assigns.wanted

    socket
    |> assign(busy?: true, error: nil)
    |> start_async(:read, fn ->
      {from, LinkedMemory.read(machine, Map.put(params, :after, from))}
    end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:read, {:ok, {from, {:ok, page}}}, socket) do
    before = if from, do: socket.assigns.rows, else: []
    {machine, params} = socket.assigns.wanted
    if page.about, do: send(self(), {:linked_subject, machine, params.subject, page.about})
    {:noreply, socket |> assign(rows: before ++ page.rows, next: page.next) |> was_read()}
  end

  def handle_async(:read, {:ok, {_from, {:error, why}}}, socket),
    do: {:noreply, socket |> assign(error: why) |> was_read()}

  def handle_async(:read, {:exit, _reason}, socket),
    do: {:noreply, socket |> assign(error: "That did not work. Try again.") |> was_read()}

  def handle_async(:act, answer, socket), do: acted(answer, assign(socket, acting?: false))

  # An Undo can go out while the list is read, and then the rows still wait for it.
  defp was_read(socket), do: assign(socket, busy?: socket.assigns.acting?)

  defp acted({:ok, {id, done, {:ok, change}}}, socket) do
    said = %{
      text: "#{done} on #{socket.assigns.machine}.",
      undo: change && %{id: id, change: change}
    }

    {:noreply, socket |> assign(said: said, open: nil, correcting: nil) |> read()}
  end

  defp acted({:ok, {_id, _done, {:error, why}}}, socket),
    do: {:noreply, socket |> assign(said: %{text: why, undo: nil}, correcting: nil) |> read()}

  defp acted({:exit, _reason}, socket) do
    text = "That did not finish. Look at the row before you try again."
    {:noreply, socket |> assign(said: %{text: text, undo: nil}) |> read()}
  end

  @impl Phoenix.LiveComponent
  def handle_event("open", %{"id" => id}, socket) do
    open = if socket.assigns.open != id, do: id
    {:noreply, assign(socket, open: open, correcting: nil)}
  end

  def handle_event("more", _params, %{assigns: %{next: next}} = socket),
    do: {:noreply, if(next, do: read(socket, next), else: socket)}

  def handle_event("retry", _params, socket), do: {:noreply, read(socket)}

  def handle_event("correct", _params, socket) do
    case open_row(socket) do
      nil -> {:noreply, socket}
      row -> {:noreply, assign(socket, correcting: to_form(%{"value" => row.value}, as: :linked))}
    end
  end

  def handle_event("cancel", _params, socket), do: {:noreply, assign(socket, correcting: nil)}

  def handle_event("save", %{"linked" => %{"value" => value}}, socket),
    do: {:noreply, act(socket, open_row(socket), "Corrected", %{ask: "correct", value: value})}

  def handle_event("confirm", _params, socket),
    do: {:noreply, act(socket, open_row(socket), "Confirmed", %{ask: "confirm"})}

  def handle_event("retire", _params, socket) do
    row = open_row(socket)
    {:noreply, act(socket, row, row && ended(row.fact), %{ask: "retire"})}
  end

  # It says itself what it takes back, so it needs no list and does not wait for one.
  def handle_event("undo", _params, %{assigns: %{said: %{undo: %{} = undo}}} = socket) do
    row = %{fact: %{id: undo.id}, seen: nil}
    {:noreply, send_act(socket, row, "Undone", %{ask: "undo", change: undo.change})}
  end

  def handle_event("undo", _params, socket), do: {:noreply, socket}

  defp open_row(%{assigns: %{rows: rows, open: id}}),
    do: Enum.find(rows || [], &(&1.fact.id == id))

  defp act(socket, nil, _done, _params), do: socket

  # One tap goes out at a time, and none twice.
  defp act(%{assigns: %{busy?: true}} = socket, _row, _done, _params), do: socket
  defp act(socket, row, done, params), do: send_act(socket, row, done, params)

  defp send_act(%{assigns: %{acting?: true}} = socket, _row, _done, _params), do: socket

  defp send_act(%{assigns: %{machine: machine}} = socket, row, done, params) do
    params = Map.merge(params, %{id: row.fact.id, seen: row.seen})
    # What was undone once has no Undo of its own.
    kept = &if(params.ask == "undo", do: with({:ok, _change} <- &1, do: {:ok, nil}), else: &1)

    socket
    |> assign(busy?: true, acting?: true, said: nil)
    |> start_async(:act, fn ->
      {row.fact.id, done, machine |> LinkedMemory.act(params) |> kept.()}
    end)
  end

  defp ended(%{predicate: "agreement"}), do: "Retired"
  defp ended(_fact), do: "Retracted"

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="min-w-0">
      <.said said={@said} target={@myself} />

      <%= cond do %>
        <% @error -> %>
          <.away why={@error} target={@myself} />
        <% @rows == nil -> %>
          <.asking machine={@machine} />
        <% @rows == [] -> %>
          <.empty_state
            id="linked-memory-empty"
            icon={if(@tab == "decisions", do: "hero-scale", else: "hero-book-open")}
          >
            {empty(@wanted, @tab)}
          </.empty_state>
        <% true -> %>
          <ul
            id="linked-memory-rows"
            class="flex flex-col gap-0.5 rounded-xl border border-line bg-raised p-1.5 shadow-hairline"
          >
            <li :for={row <- @rows}>
              <.fact_row
                :if={row.here}
                fact={%{row.fact | ref: row.here}}
                statement={row.statement}
                glyph={glyph(row, @glyphs)}
                sub={sub(row) <> " · Also on this machine"}
                href={~p"/memory?#{%{"fact" => row.here}}"}
                changed_by={row.changed_by}
              />
              <.row
                :if={!row.here}
                row={row}
                id={"linked-fact-" <> Remote.key(@machine, row.fact.id)}
                glyph={glyph(row, @glyphs)}
                machine={@machine}
                open={@open == row.fact.id}
                correcting={@open == row.fact.id && @correcting}
                busy?={@busy?}
                merge={@merge? && row.subject && MemoryThings.merge_path(row.subject, @machine)}
                target={@myself}
              />
            </li>
          </ul>
          <.button
            :if={@next}
            id="linked-memory-more"
            intent={:secondary}
            phx-click="more"
            phx-target={@myself}
            disabled={@busy?}
            class="mt-3"
          >
            Show more
          </.button>
      <% end %>
    </div>
    """
  end

  attr :said, :map,
    default: nil,
    doc: "what a tap did there as `text`, with `undo` when it can be"

  attr :target, :any, required: true

  @doc "What the last tap did on the other machine. `undo` takes it back."
  def said(assigns) do
    ~H"""
    <div
      :if={@said}
      id="linked-memory-said"
      role="status"
      class="mb-3 flex flex-wrap items-center gap-3 rounded-lg bg-well px-3 py-2 text-body-sm text-ink"
    >
      <span class="min-w-0 flex-1 wrap-anywhere">{@said.text}</span>
      <.button
        :if={@said.undo}
        id="linked-memory-undo"
        intent={:recovery}
        size="sm"
        phx-click="undo"
        phx-target={@target}
      >
        Undo
      </.button>
    </div>
    """
  end

  attr :why, :string, required: true
  attr :target, :any, required: true

  @doc "Why the other machine shows nothing. `retry` asks it again."
  def away(assigns) do
    ~H"""
    <.empty_state id="linked-memory-away" icon="hero-server-stack">
      {@why}
      <:action>
        <.button
          id="linked-memory-retry"
          intent={:secondary}
          phx-click="retry"
          phx-target={@target}
        >
          Try again
        </.button>
      </:action>
    </.empty_state>
    """
  end

  attr :machine, :string, required: true

  def asking(assigns) do
    ~H"""
    <div id="linked-memory-loading" class="flex items-center gap-2 py-8 text-body-sm text-graphite">
      <.spinner size="sm" /> Asking {@machine}
    </div>
    """
  end

  attr :row, :map, required: true
  attr :id, :string, required: true
  attr :glyph, :atom, required: true
  attr :machine, :string, required: true
  attr :open, :boolean, required: true
  attr :correcting, :any, required: true
  attr :busy?, :boolean, required: true
  attr :merge, :any, required: true, doc: "where its thing is merged with another, or nothing"
  attr :target, :any, required: true

  defp row(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-click="open"
      phx-value-id={@row.fact.id}
      phx-target={@target}
      aria-expanded={to_string(@open)}
      class="flex min-h-(--o-row) w-full items-center gap-3 rounded-lg px-3 py-2.5 text-left transition-colors duration-(--o-dur-fast) hover:bg-hover"
    >
      <span class="grid size-7 shrink-0 place-items-center rounded-md bg-well" aria-hidden="true">
        <Glyphs.kind_glyph kind={@glyph} marks={marks(@row.fact)} class="size-3.5" />
      </span>
      <span class="flex min-w-0 flex-1 flex-col gap-0.5">
        <span class="text-body-sm leading-body-sm wrap-anywhere text-ink">{@row.statement}</span>
        <span class="truncate text-meta text-graphite">{sub(@row)}</span>
      </span>
      <span class="hidden shrink-0 items-center gap-3 sm:flex">
        <.fact_lamps fact={@row.fact} changed_by={@row.changed_by} />
      </span>
      <.icon
        name={if(@open, do: "hero-chevron-up-mini", else: "hero-chevron-down-mini")}
        class="size-4 shrink-0 text-icon"
      />
    </button>
    <div :if={@open} id={@id <> "-open"} class="grid gap-3 px-3 pt-1 pb-3 sm:pl-13">
      <span class="flex flex-wrap items-center gap-3 sm:hidden">
        <.fact_lamps fact={@row.fact} changed_by={@row.changed_by} />
      </span>
      <.form
        :if={@correcting}
        for={@correcting}
        id="linked-correct"
        phx-submit="save"
        phx-target={@target}
        class="grid gap-2"
      >
        <label for="linked-correct-value" class="text-meta font-semibold text-graphite">
          {if @row.fact.predicate == "agreement", do: "Change decision", else: "Correct the value"}
        </label>
        <.input
          bare
          field={@correcting[:value]}
          id="linked-correct-value"
          autocomplete="off"
          phx-mounted={JS.focus()}
        />
        <p class="text-meta text-graphite">
          The old value stays in the history on {@machine}, and agents there stop reading it.
        </p>
        <span class="flex flex-wrap gap-2">
          <.button id="linked-correct-save" type="submit" size="sm" disabled={@busy?}>Save</.button>
          <.button
            id="linked-correct-cancel"
            type="button"
            intent={:tertiary}
            size="sm"
            phx-click="cancel"
            phx-target={@target}
          >
            Cancel
          </.button>
        </span>
      </.form>
      <span :if={!@correcting && (@row.acts != [] or @merge)} class="flex flex-wrap gap-2">
        <.button
          :for={act <- @row.acts}
          id={"linked-fact-" <> to_string(act)}
          intent={if(act == :confirm, do: :primary, else: :tertiary)}
          size="sm"
          phx-click={to_string(act)}
          phx-target={@target}
          disabled={@busy?}
        >
          {act_words(act, @row.fact)}
        </.button>
        <.button :if={@merge} id="linked-fact-merge" intent={:tertiary} size="sm" patch={@merge}>
          Merge with another
        </.button>
      </span>
      <p :if={@row.fact.status == :conflict} class="text-meta text-graphite">
        Two values disagree. Its card on Home settles that.
      </p>
      <p
        :if={@row.fact.retired_at != nil or @row.fact.status == :replaced}
        class="text-meta text-graphite"
      >
        It no longer holds on {@machine}.
      </p>
    </div>
    """
  end

  defp act_words(:confirm, _fact), do: "Confirm"
  defp act_words(:correct, %{predicate: "agreement"}), do: "Change"
  defp act_words(:correct, _fact), do: "Correct"
  defp act_words(:retire, %{predicate: "agreement"}), do: "Retire"
  defp act_words(:retire, _fact), do: "Retract"

  defp empty({machine, %{list: "attention", q: ""}}, _tab),
    do: "No decision needs attention on #{machine}."

  defp empty({machine, %{list: "history", q: ""}}, _tab),
    do: "No decision was replaced on #{machine} yet."

  defp empty({machine, %{list: "" <> _, q: ""}}, _tab), do: "#{machine} has no such facts now."

  defp empty({machine, %{project: _, q: ""}}, tab),
    do: "No #{tab} in this project on #{machine} yet."

  defp empty({machine, _params}, tab), do: "#{machine} has no #{tab} that match."

  defp glyph(row, glyphs), do: Map.get(glyphs, row.kind, :note)

  defp sub(%{fact: fact} = row) do
    at = row.superseded || (fact.inserted_at && Stamp.stamp(fact.inserted_at))
    [row.project || "Global", at] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
  end
end
