defmodule OnticWeb.PlaceMenu do
  @moduledoc """
  Where a started thread runs, as a button beside its model and effort
  (ontic.web.threads.req.place_button), and the menu it opens to move the thread
  to another project or folder on this machine with its conversation
  (`Ontic.Threads.Place`).

  The menu says before the move what of the conversation comes along, that a
  running turn ends first, how many files stay behind, and at most one line
  of caution. The page renders it while its composer picker is `:place`. It
  tells the page `:place_done` when the thread moved.
  """
  use OnticWeb, :live_component

  import OnticWeb.ThreadComponents, only: [switch_trigger: 0]

  alias Ontic.{Domains, Projects, Threads}
  alias Ontic.Threads.Place
  alias OnticWeb.Glyphs
  alias OnticWeb.Live.Shell

  @button "composer-place-button"

  @doc "The button: the project and the machine the thread runs on."
  attr :project, :string, default: nil, doc: "the project's name, nil for none"
  attr :machine, :string, required: true
  attr :open, :boolean, default: false

  def place_button(assigns) do
    assigns = assign(assigns, id: @button, project: assigns.project || "No project")

    ~H"""
    <%!-- On the phone it takes the room the other switches leave, and at least its icon. --%>
    <div id="composer-place" class="max-desk:min-w-8 max-desk:flex-1 desk:min-w-0">
      <button
        id={@id}
        type="button"
        phx-click={JS.push("open_composer_picker", value: %{picker: "place"})}
        aria-haspopup="dialog"
        aria-expanded={to_string(@open)}
        aria-label={"Runs in #{@project} on #{@machine}. Move this thread"}
        class={[switch_trigger(), "cursor-pointer"]}
      >
        <.icon name="hero-folder-micro" class="size-3.5 shrink-0 text-icon" />
        <span class="min-w-0 truncate whitespace-nowrap">{@project} on {@machine}</span>
        <.icon name="hero-chevron-down-micro" class="size-4 shrink-0 text-icon" />
      </button>
    </div>
    """
  end

  @doc """
  The line over the message field while a move waits for the turn or for its worktree,
  or when that worktree could not be made.
  """
  attr :record, :map, required: true
  attr :session, :map, default: nil
  attr :project, :string, default: nil
  attr :running, :boolean, required: true, doc: "whether a turn runs now, as the page knows it"

  def status(assigns) do
    assigns = assign(assigns, :line, line(assigns.record, assigns.session, assigns))

    ~H"""
    <p
      :if={@line}
      id="composer-place-line"
      role="status"
      class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 px-1 text-meta text-ink-2"
    >
      <span class="min-w-0 wrap-anywhere">{elem(@line, 1)}</span>
      <.button
        :if={elem(@line, 0) == :after_turn}
        id="place-stop-now"
        type="button"
        size="sm"
        phx-click="stop"
      >
        Stop now
      </.button>
    </p>
    """
  end

  defp line(%{worktree_state: :pending, carry_from_id: id}, _session, page) when is_binary(id),
    do:
      {:making, "Making a worktree in #{page.project}. The thread moves there when it is ready."}

  defp line(%{worktree_error: "" <> error, carry_from_id: id}, _session, _page)
       when is_binary(id),
       do: {:failed, "The worktree could not be made, so the thread did not move. #{error}"}

  defp line(%{} = record, %{} = session, page) do
    if page.running and Place.moved?(record, session),
      do: {:after_turn, "Moves to #{where(page.project, Place.path(record))} after this turn."}
  end

  defp line(_record, _session, _page), do: nil

  @doc "The line in the thread where its next message goes on after a move."
  def pending_line(record, project, id) do
    where = where(project && project.name, Place.path(record))

    %{
      id: id,
      type: :system,
      text: "Moved to #{where}. #{comes_words(record)}",
      icon: "hero-folder-micro",
      at: DateTime.utc_now()
    }
  end

  defp where(project, path), do: "#{project || "no project"}, #{Place.words(path)}"

  defp comes_words(record) do
    case Place.comes(record) do
      :all -> "The whole conversation comes along."
      :summary -> "#{harness_text(record.harness)} takes a summary of the conversation along."
      :none -> "No conversation comes along."
    end
  end

  ## The menu

  @impl Phoenix.LiveComponent
  def update(%{record: record} = assigns, socket) do
    socket = assign(socket, assigns)

    if socket.assigns[:page] do
      {:ok, socket}
    else
      projects = Projects.list(as: :owner)
      project = Enum.find(projects, &(&1.id == record.project_id))

      {:ok,
       assign(socket,
         page: :main,
         projects: projects,
         project: project,
         target: project,
         path: Place.path(record),
         comes: comes_words(record),
         folders: [],
         pick: nil,
         notes: [],
         error: nil,
         typed: "",
         busy: false
       )}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_event("project", %{"id" => id}, socket) do
    target = Enum.find(socket.assigns.projects, &(&1.id == id))
    socket = assign(socket, target: target, error: nil)

    case Place.folders(target) do
      [] ->
        if same_project?(socket),
          do: {:noreply, folders(socket, [])},
          else: {:noreply, pick(socket, :keep)}

      folders ->
        {:noreply, folders(socket, folders)}
    end
  end

  def handle_event("folders", _params, socket) do
    project = socket.assigns.project
    {:noreply, socket |> assign(target: project) |> folders(Place.folders(project))}
  end

  def handle_event("folder", %{"pick" => pick}, socket),
    do: {:noreply, pick(socket, folder(pick))}

  def handle_event("typed", %{"path" => path}, socket) do
    case String.trim(path) do
      "" -> {:noreply, assign(socket, error: "Write the folder's path.", typed: path)}
      path -> {:noreply, socket |> assign(typed: path) |> pick({:path, path})}
    end
  end

  def handle_event("back", _params, socket),
    do: {:noreply, assign(socket, page: :main, error: nil, busy: false)}

  def handle_event("move", _params, %{assigns: %{pick: pick}} = socket) when pick != nil,
    do: {:noreply, move(socket)}

  def handle_event("move", _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveComponent
  # What stays behind is counted before the move, so git never holds the page.
  def handle_async(:left, result, %{assigns: %{busy: true}} = socket) do
    left =
      case result do
        {:ok, left} -> left
        _ -> :unknown
      end

    case List.wrap(left_words(left, socket.assigns.path)) ++ List.wrap(caution(socket.assigns)) do
      [] -> {:noreply, move(socket)}
      notes -> {:noreply, assign(socket, page: :confirm, notes: notes, busy: false)}
    end
  end

  def handle_async(:left, _result, socket), do: {:noreply, socket}

  defp folder("new"), do: :new
  defp folder("own"), do: :own
  defp folder(path), do: {:path, path}

  defp same_project?(%{assigns: %{target: target, project: project}}),
    do: (target && target.id) == (project && project.id)

  defp folders(socket, folders), do: assign(socket, page: :folders, folders: folders, error: nil)

  defp pick(%{assigns: %{path: path}} = socket, pick) do
    socket = assign(socket, pick: pick, busy: true, error: nil)

    cond do
      pick in [:keep, {:path, path}] -> start_async(socket, :left, fn -> 0 end)
      true -> start_async(socket, :left, fn -> Place.left_behind(path) end)
    end
  end

  defp move(%{assigns: assigns} = socket) do
    # The thread can have moved in another tab since the menu opened.
    case Place.go(Threads.get(assigns.record.id), assigns.target, assigns.pick) do
      {:ok, record} ->
        Shell.moved(record)
        send(self(), :place_done)
        assign(socket, busy: false)

      {:error, text} ->
        page = if assigns.page == :confirm, do: :folders, else: assigns.page
        assign(socket, page: page, busy: false, error: text)
    end
  end

  defp left_words(0, _path), do: nil

  defp left_words(:unknown, path),
    do: "Ontic could not count the uncommitted files in #{Place.words(path)}. They stay there."

  defp left_words(n, path) do
    {files, stay} = if n == 1, do: {"1 file", "stays"}, else: {"#{n} files", "stay"}

    if Place.own?(path),
      do: "#{files} #{stay} behind in the thread's own folder.",
      else: "#{files} with uncommitted changes #{stay} behind in #{Path.basename(path)}."
  end

  # At most one line. A lead's says more than a mark.
  defp caution(%{record: record, target: target, project: project}) do
    case Place.lead_there(record, target) do
      :leads ->
        "This thread leads #{project.name}. After the move it leads #{target.name}."

      :has_lead ->
        "#{target.name} has its own lead, so this thread stops leading #{project.name}."

      nil ->
        login = {record.harness, record.profile}

        if target && target.id != record.project_id && not Domains.fits?(target, login),
          do:
            "#{target.name} is #{domain_word(target.domain)}, but this login is #{domain_word(Domains.domain_of(login))}."
    end
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, :button, @button)

    ~H"""
    <div id={@id} class="contents">
      <.sheet
        id="place-sheet"
        width={:panel}
        trigger={"#" <> @button}
        anchor={"#" <> @button}
        follow
        align={:start}
        pad={false}
        header_clear
        role="dialog"
        aria-labelledby="place-title"
        close={JS.push("close_composer_picker")}
        class="gap-2 px-3 pb-safe-sheet desk:p-2"
      >
        <h2 id="place-title" class="sr-only">Where this thread runs</h2>
        <div class="grid min-h-0 grid-cols-1 gap-1 overflow-y-auto overscroll-contain">
          <.main
            :if={@page == :main}
            projects={@projects}
            project={@project}
            path={@path}
            machine={@machine}
            busy={@busy}
            target={@myself}
          />
          <.folder_page
            :if={@page == :folders}
            repo={@target != nil and Place.repo(@target) != nil}
            folders={@folders}
            project={@target}
            path={@path}
            typed={@typed}
            busy={@busy}
            target={@myself}
          />
          <div :if={@page == :confirm} id="place-confirm" class="grid gap-3 px-2.5 py-2">
            <p :for={note <- @notes} class="text-body text-pretty text-ink">{note}</p>
            <div class="flex flex-wrap gap-2">
              <.button id="place-move" type="button" phx-click="move" phx-target={@myself}>
                Move thread
              </.button>
              <.button
                id="place-cancel"
                type="button"
                intent={:tertiary}
                phx-click="back"
                phx-target={@myself}
              >
                Stay here
              </.button>
            </div>
          </div>
        </div>
        <.refusal :if={@error} id="place-refused">{@error}</.refusal>
        <p
          id="place-note"
          class="border-t border-line px-2.5 pt-2 text-meta text-pretty text-graphite"
        >
          {if @running, do: "Moves after this turn. "}{@comes}
        </p>
      </.sheet>
    </div>
    """
  end

  attr :projects, :list, required: true
  attr :project, :map, required: true
  attr :path, :string, required: true
  attr :machine, :string, required: true
  attr :busy, :boolean, required: true
  attr :target, :any, required: true

  defp main(assigns) do
    ~H"""
    <.heading>Project</.heading>
    <.choice
      id="place-project-none"
      checked={@project == nil}
      busy={@busy}
      phx-click="project"
      phx-value-id=""
      phx-target={@target}
    >
      No project
    </.choice>
    <.choice
      :for={project <- @projects}
      id={"place-project-" <> project.id}
      checked={@project != nil and project.id == @project.id}
      busy={@busy}
      phx-click="project"
      phx-value-id={project.id}
      phx-target={@target}
    >
      <Glyphs.kind_glyph kind={:project} class="size-4 shrink-0" />
      <span class="min-w-0 truncate">{project.name}</span>
      <.domain_tag :if={project.domain} domain={project.domain} class="shrink-0" />
    </.choice>
    <.heading>Folder</.heading>
    <.choice
      id="place-folders"
      checked={false}
      busy={@busy || @path == nil}
      phx-click="folders"
      phx-target={@target}
    >
      <.icon name="hero-folder-mini" class="size-4 shrink-0 text-icon" />
      <span class="min-w-0 truncate">{Place.name(@path)}</span>
      <.icon name="hero-chevron-right-micro" class="ml-auto size-4 shrink-0 text-icon" />
    </.choice>
    """
  end

  attr :repo, :boolean, required: true
  attr :folders, :list, required: true
  attr :project, :map, required: true
  attr :path, :string, required: true
  attr :typed, :string, required: true
  attr :busy, :boolean, required: true
  attr :target, :any, required: true

  defp folder_page(assigns) do
    ~H"""
    <div class="flex">
      <.button
        id="place-back"
        type="button"
        intent={:tertiary}
        size="xs"
        phx-click="back"
        phx-target={@target}
      >
        <.icon name="hero-chevron-left-mini" class="size-4" />
        {if @project, do: @project.name, else: "No project"}
      </.button>
    </div>
    <.choice
      :if={@repo}
      id="place-folder-new"
      checked={false}
      busy={@busy}
      phx-click="folder"
      phx-value-pick="new"
      phx-target={@target}
    >
      <.icon name="hero-plus-mini" class="size-4 shrink-0 text-icon" /> New worktree
    </.choice>
    <.choice
      :for={{folder, i} <- Enum.with_index(@folders)}
      id={"place-folder-#{i}"}
      checked={folder.path == @path}
      busy={@busy}
      phx-click="folder"
      phx-value-pick={folder.path}
      phx-target={@target}
    >
      <.icon name="hero-folder-mini" class="size-4 shrink-0 text-icon" />
      <span class="min-w-0 truncate">{folder.name}</span>
      <span :if={folder.branch} class="min-w-0 truncate font-normal text-graphite">
        {folder.branch}
      </span>
    </.choice>
    <.choice
      id="place-folder-own"
      checked={@path != nil and Place.own?(@path)}
      busy={@busy}
      phx-click="folder"
      phx-value-pick="own"
      phx-target={@target}
    >
      <.icon name="hero-folder-mini" class="size-4 shrink-0 text-icon" /> Its own folder
    </.choice>
    <form
      id="place-typed"
      phx-submit="typed"
      phx-target={@target}
      class="flex items-end gap-2 px-2.5 pt-1 pb-2"
    >
      <div class="min-w-0 flex-1">
        <.input
          id="place-path"
          name="path"
          type="text"
          label="Another folder"
          placeholder="/src/my-project"
          value={@typed}
          autocomplete="off"
        />
      </div>
      <.button id="place-typed-go" type="submit" size="sm" class="mb-2" disabled={@busy}>
        Move
      </.button>
    </form>
    """
  end

  slot :inner_block, required: true

  defp heading(assigns) do
    ~H"""
    <h3 class="px-2.5 pt-1 text-caption font-semibold text-ink-2">{render_slot(@inner_block)}</h3>
    """
  end

  attr :id, :string, required: true
  attr :checked, :boolean, required: true
  attr :busy, :boolean, default: false
  attr :rest, :global
  slot :inner_block, required: true

  defp choice(assigns) do
    ~H"""
    <.button
      id={@id}
      type="button"
      intent={:tertiary}
      size="xs"
      disabled={@busy}
      aria-current={@checked && "true"}
      class={[
        current_bar(:row),
        "w-full justify-start gap-2 text-left"
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
      <.icon :if={@checked} name="hero-check-mini" class="ml-auto size-4 shrink-0 text-icon" />
    </.button>
    """
  end
end
