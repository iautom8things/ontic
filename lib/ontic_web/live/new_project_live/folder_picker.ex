defmodule OnticWeb.NewProjectLive.FolderPicker do
  @moduledoc """
  The sheet where the owner picks a folder of this machine or a linked one
  (ontic.web.project.req.folder_picker): for the project itself (`use` `:source`), or to put a new folder in
  (`use` `:parent`). A dialog on the desk, a sheet on the phone.

  One tap picks a row, and a double click, its chevron or Enter opens it. Every folder is read in a task
  of its own, and only the last one that was asked for shows. The page gets `{:folder_picked, use, pick, names}`
  or `:folder_picker_closed`.
  """
  use OnticWeb, :live_component

  import OnticWeb.NewProjectLive.Steps, only: [chip: 1, path: 1]

  alias OnticWeb.NewProjectLive.Folders

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       machines: Folders.machines(),
       machine: nil,
       # The folder that shows, and the path that is being read.
       list: nil,
       reading: nil,
       why: nil,
       # The path of the picked row, or of the folder to pick once it is read.
       picked: nil,
       q: "",
       hidden?: false,
       # What is being typed in place of the way down: a path, or the name of a new folder.
       typing: nil,
       typing_why: nil
     )}
  end

  @impl Phoenix.LiveComponent
  def update(%{at: at} = assigns, %{assigns: %{machine: nil}} = socket) do
    socket = assign(socket, id: assigns.id, use: assigns.use)
    here = hd(socket.assigns.machines)

    case {assigns.use, at} do
      {:source, %{machine: machine, entry: entry}} ->
        {:ok,
         socket |> assign(machine: machine, picked: entry.path) |> read(Path.dirname(entry.path))}

      {:parent, %{machine: machine, entry: entry}} ->
        {:ok, socket |> assign(machine: machine) |> read(entry.path)}

      {_use, nil} ->
        {:ok, socket |> assign(machine: here) |> read(nil)}
    end
  end

  def update(_assigns, socket), do: {:ok, socket}

  defp read(%{assigns: %{machine: machine, hidden?: hidden?}} = socket, path) do
    socket
    |> assign(reading: {machine, path, hidden?}, why: nil)
    |> start_async(:read, fn ->
      {{machine, path, hidden?}, Folders.list(machine, path, hidden?)}
    end)
  end

  ## Events

  @impl Phoenix.LiveComponent
  # Escape leaves the field first, then the sheet.
  def handle_event("close", _params, %{assigns: %{typing: typing}} = socket) when typing != nil,
    do: {:noreply, assign(socket, typing: nil, typing_why: nil)}

  def handle_event("close", _params, socket) do
    send(self(), :folder_picker_closed)
    {:noreply, socket}
  end

  def handle_event("machine", %{"machine" => machine}, socket) do
    if machine in socket.assigns.machines and machine != socket.assigns.machine,
      do:
        {:noreply,
         socket
         |> assign(machine: machine, list: nil, picked: nil, q: "", typing: nil, typing_why: nil)
         |> read(nil)},
      else: {:noreply, socket}
  end

  def handle_event("open", %{"path" => path}, socket),
    do: {:noreply, socket |> assign(picked: nil, q: "", typing: nil) |> read(path)}

  # The folder one came from stays picked.
  def handle_event("up", _params, %{assigns: %{list: %{crumbs: crumbs, folder: folder}}} = socket) do
    case Enum.at(crumbs, -2) do
      %{path: path} when length(crumbs) > 1 ->
        {:noreply, socket |> assign(picked: folder.path, q: "", typing: nil) |> read(path)}

      _top ->
        {:noreply, socket}
    end
  end

  def handle_event("up", _params, socket), do: {:noreply, socket}

  def handle_event("pick", %{"path" => path}, socket) do
    if find(socket.assigns.list, path),
      do: {:noreply, assign(socket, picked: path)},
      else: {:noreply, socket}
  end

  def handle_event("filter", %{"q" => q}, socket) do
    socket = assign(socket, q: q)
    first = List.first(rows(socket.assigns))
    kept? = Enum.any?(rows(socket.assigns), &(&1.path == socket.assigns.picked))

    cond do
      kept? -> {:noreply, socket}
      String.trim(q) != "" and first != nil -> {:noreply, assign(socket, picked: first.path)}
      true -> {:noreply, assign(socket, picked: nil)}
    end
  end

  def handle_event("hidden", _params, socket) do
    socket = assign(socket, hidden?: not socket.assigns.hidden?)
    {:noreply, read(socket, socket.assigns.list && socket.assigns.list.folder.path)}
  end

  def handle_event("type", %{"what" => what}, socket) when what in ~w(path folder) do
    what = String.to_existing_atom(what)
    typing = if socket.assigns.typing != what, do: what
    {:noreply, assign(socket, typing: typing, typing_why: nil)}
  end

  def handle_event("go", %{"path" => path}, socket),
    do: {:noreply, socket |> assign(picked: nil, q: "", typing_why: nil) |> read(path)}

  def handle_event("make", %{"name" => name}, %{assigns: %{list: %{folder: parent}}} = socket) do
    machine = socket.assigns.machine

    {:noreply,
     socket
     |> assign(typing_why: nil)
     |> start_async(:make, fn -> {parent.path, Folders.make(machine, parent.path, name)} end)}
  end

  def handle_event("choose", _params, %{assigns: %{list: %{} = list}} = socket) do
    entry = target(socket.assigns)

    if against(socket.assigns) == nil do
      pick = %{machine: socket.assigns.machine, entry: entry}
      # What is in a picked row was not read, so the page that makes the folder says it.
      names = if entry.path == list.folder.path, do: Folders.names(list), else: []
      send(self(), {:folder_picked, socket.assigns.use, pick, names})
    end

    {:noreply, socket}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  ## Answers

  @impl Phoenix.LiveComponent
  def handle_async(:read, {:ok, {asked, answer}}, %{assigns: %{reading: asked}} = socket) do
    case answer do
      {:ok, list} ->
        picked = if find(list, socket.assigns.picked), do: socket.assigns.picked
        typing = if socket.assigns.typing != :path, do: socket.assigns.typing
        {:noreply, assign(socket, reading: nil, list: list, picked: picked, typing: typing)}

      {:error, why} when socket.assigns.typing == :path ->
        {:noreply, assign(socket, reading: nil, typing_why: why)}

      {:error, why} ->
        {:noreply, assign(socket, reading: nil, why: why)}
    end
  end

  def handle_async(:read, {:ok, _older}, socket), do: {:noreply, socket}

  def handle_async(:read, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, reading: nil, why: "The folder was not read. Try again.")}

  def handle_async(:make, {:ok, {parent, {:ok, entry, _note}}}, socket),
    do: {:noreply, socket |> assign(typing: nil, q: "", picked: entry.path) |> read(parent)}

  def handle_async(:make, {:ok, {_parent, {:error, why}}}, socket),
    do: {:noreply, assign(socket, typing_why: why)}

  def handle_async(:make, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, typing_why: "The folder was not made. Try again.")}

  ## What shows

  defp rows(%{list: nil}), do: []

  defp rows(%{list: list, q: q}) do
    q = q |> String.trim() |> String.downcase()
    Enum.filter(list.entries, &String.contains?(String.downcase(&1.name), q))
  end

  defp find(nil, _path), do: nil
  defp find(list, path), do: Enum.find(list.entries, &(&1.path == path))

  # What Choose folder takes: the picked row, else the folder that shows.
  defp target(%{list: nil}), do: nil
  defp target(%{list: list, picked: picked}), do: find(list, picked) || list.folder

  # Why the folder cannot be chosen, or nil.
  defp against(%{use: use, machine: machine, list: list} = assigns) do
    entry = target(assigns)
    Folders.refusal(use, machine, entry, entry == list.folder and length(list.crumbs) == 1)
  end

  defp about(entry) do
    [
      cond do
        entry.git? and entry.branch -> "Git repo on #{entry.branch}"
        entry.git? -> "Git repo"
        true -> "No Git repo"
      end,
      if(entry.domain, do: domain_word(entry.domain), else: "No domain"),
      if(entry.bw?, do: "bw board"),
      if(entry.spec?, do: ".spec")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        rows: rows(assigns),
        target: target(assigns),
        against: assigns.list && against(assigns),
        crumbs: if(assigns.list, do: assigns.list.crumbs, else: []),
        places: if(assigns.list, do: assigns.list.places, else: [])
      )

    ~H"""
    <div id={@id} class="contents">
      <.sheet
        id="folder-sheet"
        close={JS.push("close", target: @myself)}
        back={@typing != nil}
        desk={:dialog}
        width={:panel}
        detents={[:large]}
        search={false}
        pad={false}
        focus="#folder-list"
        role="dialog"
        aria-modal="true"
        aria-labelledby="folder-h"
        class="desk:h-155! desk:w-(--o-layout-object)!"
      >
        <header class="flex shrink-0 flex-wrap items-center gap-x-3 gap-y-1.5 pr-2 pb-2.5 pl-4 desk:pt-3 desk:pr-3 desk:pl-5">
          <h2 id="folder-h" class="min-w-0 flex-1 text-lead font-semibold tracking-snug text-ink">
            {if @use == :source, do: "Choose a folder", else: "Choose where to put it"}
          </h2>
          <.segmented
            :if={match?([_here, _other | _], @machines)}
            id="folder-machine"
            label="Machine"
            name="machine"
            value={@machine}
            on_pick="machine"
            phx-target={@myself}
            size="sm"
            wrap
            options={for machine <- @machines, do: %{value: machine, label: machine}}
            class="font-mono max-desk:order-last max-desk:mr-2 max-desk:basis-full"
          />
          <.icon_button
            id="folder-close"
            icon="hero-x-mark"
            label="Close"
            phx-click={JS.push("close", target: @myself)}
          />
        </header>
        <div class="flex shrink-0 flex-wrap items-center gap-2 px-4 pb-2.5 desk:flex-nowrap desk:px-5">
          <.icon_button
            id="folder-up"
            icon="hero-arrow-up-mini"
            label="Up"
            tone={:secondary}
            phx-click="up"
            phx-target={@myself}
            disabled={length(@crumbs) < 2}
          />
          <form
            :if={@typing == :path}
            id="folder-go"
            phx-submit="go"
            phx-target={@myself}
            class="flex min-w-0 flex-1 gap-2 max-desk:order-first max-desk:basis-full"
          >
            <.input
              bare
              id="folder-path"
              name="path"
              value={@list && @list.folder.display_path <> "/"}
              errors={List.wrap(@typing_why)}
              class="font-mono"
              aria-label="Path"
              autocomplete="off"
              autocapitalize="off"
              spellcheck="false"
              phx-mounted={JS.focus()}
            />
            <.button id="folder-go-button" type="submit">Go</.button>
          </form>
          <nav
            :if={@typing != :path}
            id="folder-crumbs"
            aria-label="Path"
            class="scrollbar-hidden flex min-w-0 flex-1 items-center overflow-x-auto text-icon max-desk:order-first max-desk:basis-full"
          >
            <%= for {crumb, i} <- Enum.with_index(@crumbs) do %>
              <.icon :if={i > 0} name="hero-chevron-right-micro" class="size-4 shrink-0" />
              <button
                type="button"
                phx-click="open"
                phx-value-path={crumb.path}
                phx-target={@myself}
                aria-current={i == length(@crumbs) - 1 && "location"}
                class="flex min-h-(--o-hit) min-w-8 shrink-0 items-center justify-center rounded-sm px-1.5 font-mono text-meta text-graphite hover:bg-hover hover:text-ink aria-[current=location]:font-semibold aria-[current=location]:text-ink desk:min-h-(--o-control-sm)"
              >
                {crumb.name}
              </button>
            <% end %>
          </nav>
          <.button
            id="folder-type"
            type="button"
            pressed={@typing == :path}
            phx-click="type"
            phx-value-what="path"
            phx-target={@myself}
            class="max-desk:flex-1"
          >
            <.icon name="hero-pencil-square-micro" class="size-4" /> Type path
          </.button>
          <.button
            id="folder-new"
            type="button"
            pressed={@typing == :folder}
            phx-click="type"
            phx-value-what="folder"
            phx-target={@myself}
            disabled={@list == nil or @list.folder.git?}
            class="max-desk:flex-1"
          >
            <.icon name="hero-folder-plus-micro" class="size-4" /> New folder
          </.button>
        </div>
        <div :if={@typing == :path && @typing_why} class="shrink-0 px-4 pb-2 desk:px-5">
          <.field_error>{@typing_why}</.field_error>
        </div>
        <div
          :if={match?([_one, _two | _], @places) and length(@crumbs) < 2}
          id="folder-places"
          class="flex shrink-0 flex-wrap gap-1.5 px-4 pb-2 desk:px-5"
        >
          <.button
            :for={place <- @places}
            type="button"
            size="sm"
            pressed={@list.folder.path == place.path}
            phx-click="open"
            phx-value-path={place.path}
            phx-target={@myself}
          >
            {place.name}
          </.button>
        </div>
        <form
          id="folder-sift"
          phx-change="filter"
          phx-submit="filter"
          phx-target={@myself}
          class="flex shrink-0 items-center gap-2.5 border-b border-line px-4 pb-2 desk:px-5"
        >
          <div class="relative min-w-0 flex-1">
            <.icon
              name="hero-magnifying-glass-mini"
              class="pointer-events-none absolute top-1/2 left-2.5 size-5 -translate-y-1/2 text-icon"
            />
            <.input
              bare
              id="folder-filter"
              name="q"
              value={@q}
              class="pl-9!"
              placeholder="Filter this folder"
              aria-label="Filter this folder"
              autocomplete="off"
              autocapitalize="off"
              spellcheck="false"
              phx-debounce="80"
            />
          </div>
          <span aria-hidden="true" class="text-meta text-ink-2">Show hidden</span>
          <.switch
            id="folder-hidden"
            on={@hidden?}
            label="Show hidden"
            phx-click="hidden"
            phx-target={@myself}
          />
        </form>
        <div class="min-h-0 flex-1 overflow-y-auto overscroll-contain bg-canvas px-2 py-1.5 desk:px-3">
          <form
            :if={@typing == :folder}
            id="folder-make"
            phx-submit="make"
            phx-target={@myself}
            class="mb-1 flex flex-wrap items-center gap-2 py-1 pl-3"
          >
            <.icon name="hero-folder-plus-mini" class="size-5 shrink-0 text-icon" />
            <.input
              bare
              id="folder-name"
              name="name"
              value=""
              errors={List.wrap(@typing_why)}
              class="w-auto min-w-0 flex-1"
              placeholder="Folder name"
              aria-label="Name of the new folder"
              autocomplete="off"
              autocapitalize="off"
              spellcheck="false"
              phx-mounted={JS.focus()}
            />
            <.button id="folder-make-button" type="submit" phx-disable-with="Creating">
              Create
            </.button>
            <.button
              id="folder-make-cancel"
              type="button"
              intent={:tertiary}
              phx-click="type"
              phx-value-what="folder"
              phx-target={@myself}
            >
              Cancel
            </.button>
            <div :if={@typing_why} class="basis-full">
              <.field_error>{@typing_why}</.field_error>
            </div>
          </form>
          <div
            id="folder-list"
            phx-hook=".FolderList"
            role="listbox"
            tabindex="0"
            aria-label={"Folders in " <> if(@list, do: @list.folder.name, else: @machine)}
            aria-busy={to_string(@reading != nil)}
            aria-activedescendant={
              i = Enum.find_index(@rows, &(&1.path == @picked))
              i && "folder-row-#{i}"
            }
            data-folder={@list && @list.folder.path}
            class="group/list rounded-md aria-busy:opacity-60"
          >
            <div
              :for={{row, i} <- Enum.with_index(@rows)}
              id={"folder-row-#{i}"}
              role="option"
              aria-selected={to_string(row.path == @picked)}
              data-path={row.path}
              phx-click="pick"
              phx-value-path={row.path}
              phx-target={@myself}
              class={[
                "flex min-h-(--o-hit) cursor-pointer items-center gap-2.5 rounded-md pr-1 pl-3 select-none hover:bg-hover max-desk:min-h-13 max-desk:gap-2 max-desk:pl-2.5",
                "group-focus-visible/list:current:inset-ring-2 group-focus-visible/list:current:inset-ring-focus",
                "current:bg-hover",
                current_bar(:nav)
              ]}
            >
              <.icon
                name={if(row.path == @picked, do: "hero-folder-open-mini", else: "hero-folder-mini")}
                class="size-5 shrink-0 text-icon"
              />
              <span
                title={row.name}
                class={[
                  "min-w-0 flex-1 truncate text-body-sm font-medium",
                  if(row.already_in_ontic?, do: "text-graphite", else: "text-ink")
                ]}
              >
                {row.name}
              </span>
              <span class="flex shrink-0 items-center gap-1">
                <.chip :if={row.already_in_ontic?}>In Ontic</.chip>
                <span :if={row.git?} class="contents max-desk:hidden">
                  <.chip>Git</.chip>
                </span>
                <span
                  :if={row.bw?}
                  class={["contents", row.already_in_ontic? && "max-desk:hidden"]}
                >
                  <.chip mono>bw</.chip>
                </span>
                <span
                  :if={row.spec?}
                  class={["contents", row.already_in_ontic? && "max-desk:hidden"]}
                >
                  <.chip mono>.spec</.chip>
                </span>
                <.domain_tag :if={row.domain} domain={row.domain} />
              </span>
              <.icon_button
                icon="hero-chevron-right-mini"
                label={"Open " <> row.name}
                tabindex="-1"
                phx-click="open"
                phx-value-path={row.path}
                phx-target={@myself}
              />
            </div>
          </div>
          <%= cond do %>
            <% @why -> %>
              <.refusal id="folder-why" class="m-2">{@why}</.refusal>
            <% @list == nil -> %>
              <p
                id="folder-reading"
                class="flex items-center justify-center gap-2 py-10 text-meta text-graphite"
              >
                <.spinner size="md" /> Reading folders on {@machine}
              </p>
            <% @rows == [] -> %>
              <.empty_state id="folder-empty" icon="hero-folder-open">
                {@list.note || empty(@q)}
              </.empty_state>
            <% @list.cut? -> %>
              <p id="folder-cut" class="px-3 py-2 text-meta text-graphite">
                Not all folders are here. Type the path of one that is missing.
              </p>
            <% true -> %>
          <% end %>
        </div>
        <footer class="flex shrink-0 flex-wrap items-center gap-2 border-t border-line px-4 pt-3 pb-safe-sheet desk:px-5 desk:pb-3">
          <div id="folder-target" aria-live="polite" class="grid min-w-0 flex-1 max-desk:basis-full">
            <%= if @target do %>
              <.path path={@target.display_path} class="text-meta text-ink" />
              <span class="flex items-center gap-1 text-caption text-graphite">
                <.icon
                  :if={@against}
                  name="hero-shield-exclamation-micro"
                  class="size-3.5 shrink-0 text-stuck-ink"
                />
                {@against || about(@target)}
              </span>
            <% end %>
          </div>
          <.button
            id="folder-cancel"
            type="button"
            intent={:tertiary}
            phx-click={JS.push("close", target: @myself)}
          >
            Cancel
          </.button>
          <.button
            id="folder-choose"
            type="button"
            intent={:primary}
            phx-click="choose"
            phx-target={@myself}
            disabled={@target == nil or @against != nil or @reading != nil}
            class="max-desk:min-h-12! max-desk:flex-1"
          >
            Choose folder
          </.button>
        </footer>
      </.sheet>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".FolderList">
        // The keys of a file browser on the list and in its filter: the arrows move, Enter and the
        // right arrow open, Backspace and the left arrow go up. A double click opens.
        export default {
          mounted() {
            this.sheet = this.el.closest("#folder-sheet")
            this.keys = e => {
              const filter = e.target.id === "folder-filter"
              if ((e.target !== this.el && !filter) || e.metaKey || e.ctrlKey || e.altKey || e.isComposing) return
              const rows = [...this.el.querySelectorAll("[role=option]")]
              const at = rows.findIndex(row => row.ariaSelected === "true")
              const to = n => rows[Math.max(0, Math.min(rows.length - 1, n))]?.click()
              const open = () => rows[at]?.querySelector("button").click()
              const up = () => document.getElementById("folder-up")?.click()
              const acts = {
                ArrowDown: () => to(at + 1),
                ArrowUp: () => to(at < 0 ? rows.length - 1 : at - 1),
                Enter: open,
                ...(!filter && {Home: () => to(0), End: () => to(rows.length - 1), ArrowRight: open, ArrowLeft: up}),
                ...((!filter || !e.target.value) && {Backspace: up}),
              }
              if (!acts[e.key]) return
              e.preventDefault()
              acts[e.key]()
            }
            this.opens = e => e.target.closest("[role=option]")?.querySelector("button").click()
            this.sheet.addEventListener("keydown", this.keys)
            this.el.addEventListener("dblclick", this.opens)
            this.folder = this.el.dataset.folder
            this.show()
          },
          updated() {
            // The row whose chevron was pressed is gone with its folder, and the keys stay here.
            if (this.folder !== this.el.dataset.folder && !this.sheet.contains(document.activeElement))
              this.el.focus({preventScroll: true})
            this.folder = this.el.dataset.folder
            this.show()
          },
          show() {
            this.el.querySelector("[aria-selected=true]")?.scrollIntoView({block: "nearest"})
            // A deep folder shows where it is, and the way up is to the left.
            const crumbs = document.getElementById("folder-crumbs")
            if (crumbs) crumbs.scrollLeft = crumbs.scrollWidth
          },
          destroyed() { this.sheet.removeEventListener("keydown", this.keys) },
        }
      </script>
    </div>
    """
  end

  defp empty(""), do: "No folders in here. You can still choose it."
  defp empty(q), do: "Nothing here matches “#{String.trim(q)}”."
end
