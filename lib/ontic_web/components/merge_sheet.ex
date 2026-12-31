defmodule OnticWeb.Components.MergeSheet do
  @moduledoc """
  The owner makes two things one (ontic.web.memory.merge): they find the other one, pick which of
  the two stays, read what the merge does and merge. Below stand the things merged into this one
  before, each with Take back.

  `/memory` opens it on the thing `node_id` of this machine or of a linked `machine`
  (`OnticWeb.MemoryThings`). It sends `{:merge_sheet, :close}`, `{:merge_sheet, {:merged, merged}}`
  with what `OnticWeb.MemoryThings.merge/4` answers, and `{:merge_sheet, :taken_back}` to the page.
  """
  use OnticWeb, :live_component

  alias Ontic.Ontology.Merging
  alias OnticWeb.MemoryThings

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, node_id: nil, machine: nil)}

  @impl Phoenix.LiveComponent
  def update(%{node_id: id} = assigns, socket) do
    machine = assigns[:machine]

    if {id, machine} == {socket.assigns.node_id, socket.assigns.machine},
      do: {:ok, socket},
      else:
        {:ok,
         socket
         |> assign(node_id: id, machine: machine, this: nil, found: nil, before: [], words: "")
         |> assign(other: nil, stays: nil, preview: nil, error: nil, busy?: false)
         |> find("")}
  end

  @impl Phoenix.LiveComponent
  def handle_event("close", _params, socket), do: {:noreply, tell(socket, :close)}

  def handle_event("find", %{"words" => words}, socket),
    do: {:noreply, socket |> assign(error: nil) |> find(words)}

  def handle_event("pick", %{"id" => id}, %{assigns: %{this: this}} = socket) do
    case Enum.find(socket.assigns.found || [], &(&1.id == id)) do
      nil ->
        {:noreply, find(socket, socket.assigns.words)}

      other ->
        own = for %{own?: true, id: id} <- [this, other], into: MapSet.new(), do: id
        {stays, _goes} = Merging.order(this.id, id, own)
        {:noreply, socket |> assign(other: other, error: nil) |> stays(stays)}
    end
  end

  def handle_event("another", _params, socket),
    do: {:noreply, socket |> assign(other: nil, error: nil) |> find(socket.assigns.words)}

  def handle_event("stays", %{"stays" => id}, %{assigns: %{this: this, other: other}} = socket)
      when id in [this.id, other.id],
      do: {:noreply, stays(socket, id)}

  # It sends the preview that it shows, so nothing else is merged.
  def handle_event("merge", _params, %{assigns: %{preview: %{}, busy?: false}} = socket) do
    %{machine: machine, preview: preview} = socket.assigns
    {stays, goes} = sides(socket.assigns)

    {:noreply,
     act(socket, :merge, fn -> MemoryThings.merge(machine, stays.id, goes.id, preview) end)}
  end

  def handle_event("take-back", %{"id" => id}, %{assigns: %{busy?: false}} = socket) do
    machine = socket.assigns.machine
    {:noreply, act(socket, :take_back, fn -> MemoryThings.take_back(machine, id) end)}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp find(%{assigns: %{machine: machine, node_id: id}} = socket, words) do
    socket
    |> assign(words: words)
    |> ask(:thing, fn -> MemoryThings.thing(machine, id, words) end)
  end

  defp stays(%{assigns: %{machine: machine}} = socket, id) do
    socket = assign(socket, stays: id, preview: nil)
    {stays, goes} = sides(socket.assigns)
    ask(socket, :preview, fn -> MemoryThings.preview(machine, stays.id, goes.id) end)
  end

  defp sides(%{this: this, other: other, stays: id}),
    do: if(id == this.id, do: {this, other}, else: {other, this})

  # One tap goes out at a time, and none twice.
  defp act(socket, name, ask), do: socket |> assign(busy?: true, error: nil) |> ask(name, ask)

  # This machine answers at once. The page does not wait for another one.
  defp ask(%{assigns: %{machine: nil}} = socket, name, ask), do: answered(socket, name, ask.())
  defp ask(socket, name, ask), do: start_async(socket, name, ask)

  @impl Phoenix.LiveComponent
  def handle_async(name, {:ok, answer}, socket), do: {:noreply, answered(socket, name, answer)}

  def handle_async(_name, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, busy?: false, error: "That did not work. Try again.")}

  defp answered(socket, :thing, {:ok, thing}), do: assign(socket, thing)
  defp answered(socket, :preview, {:ok, preview}), do: assign(socket, preview: preview)

  defp answered(socket, :merge, {:ok, merged}),
    do: socket |> assign(busy?: false) |> tell({:merged, merged})

  defp answered(socket, :take_back, :ok),
    do: socket |> assign(busy?: false) |> tell(:taken_back)

  # What a merge would do now is read again, since it can be why this one was refused.
  defp answered(socket, :merge, {:error, why}),
    do: socket |> assign(busy?: false, error: why) |> stays(socket.assigns.stays)

  defp answered(socket, _name, {:error, why}), do: assign(socket, busy?: false, error: why)

  defp tell(socket, what) do
    send(self(), {:merge_sheet, what})
    socket
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div>
      <.sheet
        id="merge-sheet"
        width={:panel}
        desk={:drawer}
        close={JS.push("close", target: @myself)}
        detents={[:large]}
        pad={false}
        role="dialog"
        aria-labelledby="merge-sheet-title"
      >
        <header class="flex shrink-0 items-center justify-between gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5">
          <h2 id="merge-sheet-title" class="min-w-0 truncate text-lead font-semibold text-ink">
            Merge {if(@this, do: @this.name, else: "this")}
          </h2>
          <.icon_button
            id="merge-sheet-close"
            icon="hero-x-mark-mini"
            label="Close"
            size="sm"
            phx-click="close"
            phx-target={@myself}
          />
        </header>

        <div class="grid min-h-0 flex-1 content-start gap-5 overflow-y-auto overscroll-contain px-4 pt-4 pb-6">
          <.refusal :if={@error} id="merge-sheet-error">{@error}</.refusal>

          <div
            :if={!@found && !@error}
            id="merge-loading"
            class="flex items-center gap-2 py-8 text-body-sm text-graphite"
          >
            <.spinner size="sm" /> Asking {@machine}
          </div>

          <p :if={@found && !@this} id="merge-sheet-gone" class="text-body-sm text-graphite">
            This one is part of another one already.
          </p>

          <form
            :if={@this && !@other}
            id="merge-find"
            phx-change="find"
            phx-submit="find"
            phx-target={@myself}
            class="grid gap-3"
          >
            <.input
              id="merge-words"
              name="words"
              value={@words}
              label="What is the same as this?"
              placeholder="Name"
              autocomplete="off"
              phx-debounce="200"
            />
            <p :if={@found == []} id="merge-none" class="text-body-sm text-graphite">
              {if String.trim(@words) == "",
                do: "Nothing has a name like this one. Type the other name.",
                else: "Nothing of the same kind has this name."}
            </p>
            <ul
              :if={@found != []}
              id="merge-found"
              class="flex flex-col divide-y divide-line overflow-hidden rounded-lg border border-line"
            >
              <li :for={choice <- @found}>
                <button
                  id={"merge-pick-" <> choice.id}
                  type="button"
                  data-control
                  phx-click="pick"
                  phx-value-id={choice.id}
                  phx-target={@myself}
                  class="flex min-h-(--o-hit) w-full items-center gap-3 px-3 py-2 text-left transition-colors duration-(--o-dur-fast) hover:bg-hover focus-visible:ring-2 focus-visible:ring-focus focus-visible:ring-inset"
                >
                  <span class="min-w-0 flex-1">
                    <span class="block text-body-sm font-semibold text-ink wrap-anywhere">
                      {choice.name}
                    </span>
                    <span class="block text-meta text-graphite">{about(choice)}</span>
                  </span>
                  <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
                </button>
              </li>
            </ul>
          </form>

          <form
            :if={@this && @other}
            id="merge-stays"
            phx-change="stays"
            phx-submit="merge"
            phx-target={@myself}
            class="grid gap-4"
          >
            <.radio_list id="merge-which" legend="Which one stays?">
              <.radio_card
                :for={choice <- [@this, @other]}
                id={"merge-stays-" <> choice.id}
                name="stays"
                value={choice.id}
                label={choice.name}
                description={about(choice)}
                checked={@stays == choice.id}
                in_list
              />
            </.radio_list>
            <ul :if={@preview} id="merge-preview" class="grid gap-1.5 text-body-sm text-ink-2">
              <li :for={line <- lines(@preview, sides(assigns))}>{line}</li>
            </ul>
          </form>

          <section :if={@before != [] && !@other} id="merge-before" class="grid gap-1.5">
            <h3 class="text-meta font-semibold text-graphite">Merged into it before</h3>
            <ul class="flex flex-col divide-y divide-line rounded-lg border border-line">
              <li :for={one <- @before} class="flex items-center gap-3 px-3 py-2">
                <span class="min-w-0 flex-1">
                  <span class="block text-body-sm font-semibold text-ink wrap-anywhere">
                    {one.name}
                  </span>
                  <span class="block text-meta text-graphite">{Ontic.Stamp.stamp(one.at)}</span>
                </span>
                <.button
                  id={"merge-take-back-" <> one.id}
                  size="sm"
                  phx-click="take-back"
                  phx-value-id={one.id}
                  phx-target={@myself}
                  phx-disable-with="Taking back"
                  disabled={@busy?}
                  aria-label={"Take back the merge of " <> one.name}
                >
                  Take back
                </.button>
              </li>
            </ul>
          </section>
        </div>

        <footer
          :if={@other}
          class="flex shrink-0 items-center justify-end gap-2 border-t border-line bg-raised px-4 pt-3 pb-safe-sheet desk:rounded-b-xl desk:pb-3"
        >
          <.button
            id="merge-another"
            type="button"
            intent={:tertiary}
            phx-click="another"
            phx-target={@myself}
          >
            Pick another
          </.button>
          <.button
            id="merge-submit"
            type="submit"
            form="merge-stays"
            intent={:primary}
            phx-disable-with="Merging"
            disabled={@busy? or !@preview}
          >
            {if @machine, do: "Merge on #{@machine}", else: "Merge"}
          </.button>
        </footer>
      </.sheet>
    </div>
    """
  end

  defp about(%{own?: true} = choice), do: "The project itself, " <> facts(choice.facts)

  defp about(%{project: nil} = choice), do: "In no project, " <> facts(choice.facts)
  defp about(choice), do: "In #{choice.project}, " <> facts(choice.facts)

  defp facts(1), do: "1 fact"
  defp facts(n), do: "#{n} facts"

  defp lines(preview, {stays, goes}) do
    [
      if(preview.moves == 0,
        do: "#{goes.name} has no facts to move.",
        else: "#{facts(preview.moves)} #{verb(preview.moves, "moves", "move")} to #{stays.name}."
      ),
      preview.doubles > 0 &&
        "#{preview.doubles} of them #{verb(preview.doubles, "is", "are")} there already and " <>
          "#{verb(preview.doubles, "becomes", "become")} one with it.",
      preview.loops > 0 &&
        "#{facts(preview.loops)} between the two #{verb(preview.loops, "ends", "end")}.",
      preview.clashes != [] &&
        "Both have their own #{Enum.join(preview.clashes, ", ")}. The newer one stays, or a " <>
          "conflict waits for you.",
      "#{goes.name} stays as another name of #{stays.name}."
    ]
    |> Enum.filter(& &1)
  end

  defp verb(1, one, _many), do: one
  defp verb(_n, _one, many), do: many
end
