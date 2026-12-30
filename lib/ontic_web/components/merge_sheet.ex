defmodule OnticWeb.Components.MergeSheet do
  @moduledoc """
  The owner makes two things one (ontic.web.memory.merge): they find the other one, pick which of
  the two stays, read what the merge does and merge. Below stand the things merged into this one
  before, each with Take back.

  `/memory` opens it on the thing `node_id`. It sends `{:merge_sheet, :close}`,
  `{:merge_sheet, {:merged, merge}}` with what `Ontic.Ontology.merge_nodes/3` answers, and
  `{:merge_sheet, :taken_back}` to the page.
  """
  use OnticWeb, :live_component

  alias Ontic.Ontology
  alias Ontic.Ontology.Merging

  @impl Phoenix.LiveComponent
  def update(%{node_id: id}, %{assigns: %{node_id: id}} = socket), do: {:ok, socket}

  def update(%{node_id: id}, socket) do
    {:ok,
     socket
     |> assign(node_id: id, this: Merging.choice(id), words: "", other: nil, stays: nil)
     |> assign(preview: nil, error: nil, before: Merging.merged_into(id))
     |> find("")}
  end

  @impl Phoenix.LiveComponent
  def handle_event("close", _params, socket), do: {:noreply, tell(socket, :close)}

  def handle_event("find", %{"words" => words}, socket), do: {:noreply, find(socket, words)}

  def handle_event("pick", %{"id" => id}, %{assigns: %{this: this}} = socket) do
    case Enum.find(socket.assigns.found, &(&1.id == id)) do
      nil ->
        {:noreply, find(socket, socket.assigns.words)}

      other ->
        {stays, _goes} = Merging.order(this.id, id, Merging.own([this.id, id]))
        {:noreply, socket |> assign(other: other, error: nil) |> stays(stays)}
    end
  end

  def handle_event("another", _params, socket),
    do: {:noreply, socket |> assign(other: nil, error: nil) |> find(socket.assigns.words)}

  def handle_event("stays", %{"stays" => id}, %{assigns: %{this: this, other: other}} = socket)
      when id in [this.id, other.id],
      do: {:noreply, stays(socket, id)}

  def handle_event("merge", _params, %{assigns: %{other: %{}}} = socket) do
    {stays, goes} = sides(socket.assigns)

    case Ontology.merge_nodes(:owner, stays.id, goes.id) do
      {:ok, merge} -> {:noreply, tell(socket, {:merged, merge})}
      {:error, reason} -> {:noreply, assign(socket, error: refused(reason))}
    end
  end

  def handle_event("take-back", %{"id" => id}, socket) do
    case Ontology.unmerge(:owner, id) do
      {:ok, _merge} ->
        {:noreply, tell(socket, :taken_back)}

      {:error, _changed_or_gone} ->
        {:noreply, assign(socket, error: too_late())}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @doc "Why a merge cannot be taken back any more, in words."
  @spec too_late() :: String.t()
  def too_late,
    do: "Some of these facts changed after the merge, so it can no longer be taken back."

  defp find(%{assigns: %{this: nil}} = socket, words), do: assign(socket, words: words, found: [])

  defp find(%{assigns: %{this: this}} = socket, words),
    do: assign(socket, words: words, found: Merging.candidates(this.id, words))

  defp stays(socket, id) do
    socket = assign(socket, stays: id)
    {stays, goes} = sides(socket.assigns)
    assign(socket, preview: Merging.preview(stays.id, goes.id))
  end

  defp sides(%{this: this, other: other, stays: id}),
    do: if(id == this.id, do: {this, other}, else: {other, this})

  defp tell(socket, what) do
    send(self(), {:merge_sheet, what})
    socket
  end

  defp refused(:both_projects),
    do: "Each one belongs to a project, so they stay apart. Archive one project first."

  defp refused(:decision_changed), do: "Both hold a decision, so they stay apart."

  defp refused(_reason), do: "One of them changed just now. Nothing was merged. Pick again."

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

          <p :if={!@this} id="merge-sheet-gone" class="text-body-sm text-graphite">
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
            <ul id="merge-preview" class="grid gap-1.5 text-body-sm text-ink-2">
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
          >
            Merge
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
