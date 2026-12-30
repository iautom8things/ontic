defmodule OnticWeb.Components.DraftText do
  @moduledoc """
  The text of a waiting draft on its card, with its versions (ontic.attention.draft_edit): where
  it goes, "Version N of M", what changed against the agent's text, Undo and Edit by hand.

  It takes its own taps, so the card works the same in a thread, on Home, in the dialog and in
  the workbench. A save goes to `Ontic.Holds.Draft.revise/5` off the page's process, since mcpd
  has to give back the draft's card first. Nothing is sent by it. The draft of a linked machine
  is changed on that machine, and its old versions are read from there once the card is drawn
  (ontic.attention.linked_draft_edit).

  While they write, the card's buttons and its note give way (app.css, `o-draft-editing`). The
  text they typed lives in the browser until it is saved or they cancel, one copy for each
  version it was begun on.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.Controls, only: [disclosure_button: 1]

  alias Ontic.{Attention, Repo}
  alias Ontic.Fleet.Remote
  alias Ontic.Holds.{Draft, Hold}
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.Home

  @labels %{
    "body" => "Message",
    "summary" => "Title",
    "description" => "Description",
    "comment" => "Comment"
  }
  @order ~w(summary description body comment)

  @doc """
  Whether the card draws this in place of the plain text: there is a button or a version.
  `edits?` is what a linked machine says of its draft, nil for one of this machine.
  """
  @spec shows?(Hold.t(), boolean() | nil) :: boolean()
  def shows?(%Hold{} = hold, edits?), do: hold.revision > 0 or edits?(hold, edits?)

  @doc "What a field of a draft is called on its card."
  @spec label(String.t()) :: String.t()
  def label(field), do: @labels[field] || field

  @doc "Said when the draft changed since they read it."
  @spec changed() :: String.t()
  def changed, do: "The draft changed meanwhile. Read it above before you go on."

  defp edits?(hold, nil), do: Draft.edits?(hold)
  defp edits?(hold, there?), do: there? and Draft.texts(hold) != %{}

  @impl Phoenix.LiveComponent
  def mount(socket),
    do: {:ok, assign(socket, editing: nil, busy: nil, problem: nil, versions: [], hold: nil)}

  # `there` names a linked machine and its row, and `edits` is what `shows?/2` takes.
  @impl Phoenix.LiveComponent
  def update(%{hold: hold} = assigns, socket) do
    # A page can draw an older copy of the hold for a moment after a save.
    hold = if newer?(socket.assigns.hold, hold), do: socket.assigns.hold, else: hold
    socket = assign(socket, Map.take(assigns, [:id, :card, :there, :edits]))
    {:ok, put_hold(socket, hold)}
  end

  defp newer?(%Hold{ref: ref, revision: had}, %Hold{ref: ref, revision: now}), do: had > now
  defp newer?(_none, _hold), do: false

  defp put_hold(%{assigns: %{hold: had, there: there}} = socket, hold) do
    cond do
      hold.revision == 0 ->
        put_hold(socket, hold, [])

      had && had.revision == hold.revision ->
        put_hold(socket, hold, socket.assigns.versions)

      there == nil ->
        put_hold(socket, hold, Draft.versions(hold))

      true ->
        socket |> put_hold(hold, []) |> start_async(:versions, fn -> latest(there, hold) end)
    end
  end

  defp put_hold(socket, hold, versions) do
    assign(socket,
      hold: hold,
      versions: versions,
      edits?: edits?(hold, socket.assigns.edits),
      undo: Draft.before(versions)
    )
  end

  # The draft as it is now, with its versions.
  defp latest(nil, %Hold{id: id}) do
    hold = Hold |> Repo.get!(id) |> Hold.current()
    {:ok, {hold, Draft.versions(hold)}}
  end

  defp latest({instance, row}, _hold), do: Remote.draft_versions(instance, row)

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
    %{hold: hold, there: there} = socket.assigns
    actor = Shell.actor()

    socket
    |> assign(busy: what, problem: nil)
    |> start_async(:revise, fn ->
      with {:error, :changed} <- change(there, hold.ref, actor, base, texts),
           {:ok, latest} <- latest(there, hold),
           do: {:changed, latest}
    end)
  end

  @doc "Saves new text over version `base`, here or on the linked machine and row `there`."
  def change(nil, ref, actor, base, texts), do: Draft.revise(ref, actor, base, texts)

  def change({instance, row}, _ref, _actor, base, texts),
    do: Remote.revise_draft(instance, row, base, texts)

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
  def handle_async(:revise, {:ok, {:changed, {hold, versions}}}, socket) do
    {:noreply,
     socket
     |> assign(busy: nil, editing: socket.assigns.editing && hold.revision)
     |> assign(problem: changed())
     |> put_hold(hold, versions)}
  end

  def handle_async(:revise, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, busy: nil, problem: why(reason, socket.assigns.there))}

  def handle_async(:revise, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, busy: nil, problem: "That did not finish. Try again.")}

  # Without them the card says which version it shows, and no more.
  def handle_async(:versions, {:ok, {:ok, {hold, versions}}}, socket),
    do: {:noreply, put_hold(socket, hold, versions)}

  def handle_async(:versions, _failed, socket), do: {:noreply, socket}

  @doc "Why `change/5` saved nothing, in words."
  def why(reason, nil), do: Home.message(reason)

  def why(reason, _there) when reason in [:gone, :not_found],
    do: "This draft no longer waits there. Your edit was not saved."

  def why(reason, {instance, _row}), do: Home.remote_refusal(reason, "revise", instance)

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
        <p :if={@hold.revision > 0} id={@id <> "-version"} class="text-meta text-graphite">
          Version {@hold.revision + 1} of {@hold.revision + 1}{@last && ", " <> by(@last)}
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
        data-draft={"ontic:draft:edit:#{draft_key(@there, @hold)}:#{@editing}"}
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

  defp draft_key(nil, hold), do: hold.id
  defp draft_key({instance, row}, _hold), do: "#{instance}:#{row}"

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
