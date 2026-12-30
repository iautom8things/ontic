defmodule OnticWeb.Components.DraftText do
  @moduledoc """
  The text of a waiting draft on its card, with its versions (ontic.attention.draft_edit): where
  it goes, "Version N of M", what changed against the agent's text, Undo and Edit by hand.

  It takes its own taps, so the card works the same in a thread, on Home, in the dialog and in
  the workbench. A save goes to `Ontic.Holds.Draft.revise/5` off the page's process, since mcpd
  has to give back the draft's card first. Nothing is sent by it.

  While they write, the card's buttons and its note give way (app.css, `o-draft-editing`). The
  text they typed lives in the browser until it is saved or they cancel, one copy for each
  version it was begun on.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.Controls, only: [disclosure_button: 1]

  alias Ontic.{Attention, Repo}
  alias Ontic.Holds.{Draft, Hold, Sender}
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.Home

  @labels %{
    "body" => "Message",
    "summary" => "Title",
    "description" => "Description",
    "comment" => "Comment"
  }
  @order ~w(summary description body comment)

  @doc "Whether the card draws this in place of the plain text: there is a button or a version."
  @spec shows?(Hold.t()) :: boolean()
  def shows?(%Hold{} = hold), do: hold.revision > 0 or edits?(hold)

  defp edits?(hold), do: Draft.texts(hold) != %{} and Sender.takes_back?(hold)

  @impl Phoenix.LiveComponent
  def mount(socket),
    do: {:ok, assign(socket, editing: nil, busy: nil, problem: nil, versions: [], hold: nil)}

  @impl Phoenix.LiveComponent
  def update(%{hold: hold} = assigns, socket) do
    # A page can draw an older copy of the hold for a moment after a save.
    hold = if newer?(socket.assigns.hold, hold), do: socket.assigns.hold, else: hold
    {:ok, socket |> assign(id: assigns.id, card: assigns.card) |> put_hold(hold)}
  end

  defp newer?(%Hold{id: id, revision: had}, %Hold{id: id, revision: now}), do: had > now
  defp newer?(_none, _hold), do: false

  defp put_hold(socket, hold) do
    versions =
      cond do
        hold.revision == 0 ->
          []

        socket.assigns.hold && socket.assigns.hold.revision == hold.revision ->
          socket.assigns.versions

        true ->
          Draft.versions(hold)
      end

    assign(socket,
      hold: hold,
      versions: versions,
      edits?: edits?(hold),
      undo: Draft.before(versions)
    )
  end

  @impl Phoenix.LiveComponent
  def handle_event("edit", _params, socket),
    do: {:noreply, assign(socket, editing: socket.assigns.hold.revision, problem: nil)}

  def handle_event("cancel", _params, socket),
    do: {:noreply, assign(socket, editing: nil, problem: nil)}

  def handle_event(_event, _params, %{assigns: %{busy: busy}} = socket) when busy != nil,
    do: {:noreply, socket}

  def handle_event("save", %{"text" => %{} = texts}, socket),
    do: {:noreply, revise(socket, :save, socket.assigns.editing, texts)}

  # The version they saw, so an Undo never takes back a change they have not read.
  def handle_event("undo", %{"revision" => seen}, %{assigns: %{undo: %{fields: texts}}} = socket),
    do: {:noreply, revise(socket, :undo, String.to_integer(seen), texts)}

  def handle_event(_late, _params, socket), do: {:noreply, socket}

  defp revise(socket, what, base, texts) do
    %{hold: %{ref: ref}} = socket.assigns
    actor = Shell.actor()

    socket
    |> assign(busy: what, problem: nil)
    |> start_async(:revise, fn -> Draft.revise(ref, actor, base, texts) end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:revise, {:ok, {:ok, hold}}, socket) do
    :ok = Attention.broadcast()

    {:noreply,
     socket
     |> push_event("draft-saved", %{id: socket.assigns.id})
     |> assign(editing: nil, busy: nil)
     |> put_hold(hold)}
  end

  # Another change came first. Their text stays in the field, and a second Save replaces that
  # change, which the card shows by then.
  def handle_async(:revise, {:ok, {:error, :changed}}, socket) do
    hold = Repo.get!(Hold, socket.assigns.hold.id) |> Hold.current()

    {:noreply,
     socket
     |> assign(busy: nil, editing: socket.assigns.editing && hold.revision)
     |> assign(problem: "The draft changed meanwhile. Read it above before you go on.")
     |> put_hold(hold)}
  end

  def handle_async(:revise, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, busy: nil, problem: Home.message(reason))}

  def handle_async(:revise, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, busy: nil, problem: "That did not finish. Try again.")}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        last: List.last(assigns.versions),
        changes: changes(assigns.versions),
        fields: for(field <- @order, is_map_key(Draft.texts(assigns.hold), field), do: field),
        labels: @labels
      )

    ~H"""
    <div id={@id} class={["grid min-w-0 gap-2", @editing && "o-draft-editing"]}>
      <p
        id={@card <> "-body"}
        class="rounded-md bg-well px-3 py-2.5 text-body-sm whitespace-pre-wrap text-ink wrap-anywhere"
        phx-no-format
      >{@hold.payload["body"]}</p>
      <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
        <p :if={@last} id={@id <> "-version"} class="text-meta text-graphite">
          Version {@last.n + 1} of {length(@versions)}, {by(@last)}
        </p>
        <.disclosure_button
          :if={@changes != []}
          id={@id <> "-show"}
          controls={@id <> "-changes"}
          show="Show changes"
          hide="Hide changes"
          display="grid"
        />
        <.button
          :if={@undo && @edits? && @editing == nil}
          id={@id <> "-undo"}
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click="undo"
          phx-target={@myself}
          phx-value-revision={@hold.revision}
          disabled={@busy != nil}
        >
          {if @busy == :undo, do: "Undoing…", else: "Undo"}
        </.button>
        <.button
          :if={@edits? && @editing == nil}
          id={@id <> "-edit"}
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click="edit"
          phx-target={@myself}
          disabled={@busy != nil}
        >
          Edit by hand
        </.button>
      </div>
      <div
        :if={@changes != []}
        id={@id <> "-changes"}
        class="hidden min-w-0 gap-2 rounded-md border border-line px-3 py-2.5"
      >
        <div :for={{field, parts} <- @changes} class="grid min-w-0 gap-1">
          <p :if={length(@fields) > 1} class="text-caption font-semibold text-graphite">
            {@labels[field]}
          </p>
          <p
            id={@id <> "-diff-" <> field}
            class="text-body-sm whitespace-pre-wrap text-ink wrap-anywhere"
            phx-no-format
          ><.part :for={{kind, text} <- parts} kind={kind} text={text} /></p>
        </div>
      </div>
      <form
        :if={@editing != nil}
        id={@id <> "-form"}
        phx-hook=".DraftEdit"
        phx-submit="save"
        phx-target={@myself}
        data-card={@id}
        data-draft={"ontic:draft:edit:#{@hold.id}:#{@editing}"}
        class="grid min-w-0 gap-2"
      >
        <div id={@id <> "-fields"} phx-update="ignore" class="grid min-w-0 gap-2">
          <label :for={field <- @fields} class="grid min-w-0 gap-1">
            <span class="text-meta font-semibold text-ink">{@labels[field]}</span>
            <.input
              bare
              type="textarea"
              rows={if field == "summary", do: 1, else: 4}
              id={@id <> "-field-" <> field}
              name={"text[#{field}]"}
              value={@hold.payload[field]}
            />
          </label>
        </div>
        <div class="flex justify-end gap-2">
          <.button
            id={@id <> "-cancel"}
            type="button"
            safe
            data-cancel
            phx-click="cancel"
            phx-target={@myself}
            disabled={@busy != nil}
          >
            Cancel
          </.button>
          <.button id={@id <> "-save"} type="submit" intent={:primary} disabled={@busy != nil}>
            {if @busy == :save, do: "Saving…", else: "Save"}
          </.button>
        </div>
      </form>
      <p :if={@problem} id={@id <> "-problem"} role="alert" class="text-meta text-ink">
        {@problem}
      </p>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".DraftEdit">
        import {dropDraft, readDraft, typeDraft} from "@/js/stored_drafts.js"

        export default {
          mounted() {
            this.fields = [...this.el.querySelectorAll("textarea")]
            const typed = readDraft(this.el.dataset.draft)
            if (typed) for (const field of this.fields) field.value = typed[field.name] ?? field.value
            this.fields[0]?.focus()
            this.el.addEventListener("input", () => typeDraft(this.el.dataset.draft, this.typed()))
            this.el.addEventListener("keydown", e => {
              if (e.isComposing || e.key !== "Enter" || !(e.metaKey || e.ctrlKey)) return
              e.preventDefault()
              const save = this.el.querySelector("[type=submit]")
              if (!save.disabled) this.el.requestSubmit(save)
            })
            this.el.querySelector("[data-cancel]").addEventListener("click", () => dropDraft(this.el.dataset.draft))
            this.handleEvent("draft-saved", ({id}) => {
              if (id === this.el.dataset.card) dropDraft(this.el.dataset.draft)
            })
          },
          // Another version came: the text goes on as a change to that one.
          beforeUpdate() { this.was = this.el.dataset.draft },
          updated() {
            if (this.was === this.el.dataset.draft) return
            dropDraft(this.was)
            typeDraft(this.el.dataset.draft, this.typed())
          },
          typed() { return Object.fromEntries(this.fields.map(field => [field.name, field.value])) },
        }
      </script>
    </div>
    """
  end

  attr :kind, :atom, required: true
  attr :text, :string, required: true

  defp part(%{kind: :eq} = assigns), do: ~H"{@text}"

  defp part(%{kind: :ins} = assigns),
    do: ~H|<ins class="rounded-sm bg-diff-add text-diff-add-ink no-underline">{@text}</ins>|

  defp part(%{kind: :del} = assigns),
    do: ~H|<del class="rounded-sm bg-diff-del text-diff-del-ink">{@text}</del>|

  defp by(%{by: :agent}), do: "as the agent wrote it"
  defp by(%{by: :owner}), do: "changed by you"
  defp by(%{by: :card}), do: "changed as you asked"

  # Each changed field as its words, kept, added or taken out, against the agent's own text.
  defp changes([first | _] = versions) do
    last = List.last(versions)

    for field <- @order,
        was = first.fields[field] || "",
        now = last.fields[field] || "",
        was != now do
      {field,
       List.myers_difference(words(was), words(now))
       |> Enum.map(fn {k, v} -> {k, Enum.join(v)} end)}
    end
  end

  defp changes([]), do: []

  defp words(text), do: Regex.split(~r/\s+|[^\w\s]/u, text, include_captures: true, trim: true)
end
