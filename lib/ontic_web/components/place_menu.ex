defmodule OnticWeb.PlaceMenu do
  @moduledoc """
  Where a started thread runs, as a button beside its model and effort
  (ontic.web.threads.req.place_button), and the menu it opens to move the thread
  to another project or folder on its machine with its conversation
  (`Ontic.Threads.Place`). The thread runs here or on the linked machine `instance`,
  where `OnticWeb.ThreadLive.PlaceAct` answers what the menu shows and moves it.

  The menu says before the move what of the conversation comes along, that a
  running turn ends first, how many files stay behind, and at most one line
  of caution. The page renders it while its composer picker is `:place`. It
  tells the page `:place_done` when the thread moved.
  """
  use OnticWeb, :live_component

  import OnticWeb.ThreadComponents, only: [switch_trigger: 0]

  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Fleet.Store
  alias Ontic.Jobs.ThreadAway
  alias Ontic.Projects.{AddThere, Clones}
  alias Ontic.Threads.{Away, Place}
  alias OnticWeb.Glyphs
  alias OnticWeb.ThreadLive.{Act, Entries, PlaceAct, Thread}

  @button "composer-place-button"
  @left_behind "Work that is not committed or not pushed stays behind."
  @uncounted "Ontic could not count the uncommitted files. They stay where they are."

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
        <span data-switch-word class="min-w-0 truncate whitespace-nowrap">
          {@project} on {@machine}
        </span>
        <.icon name="hero-chevron-down-micro" class="size-4 shrink-0 text-icon" />
      </button>
    </div>
    """
  end

  @doc """
  The line over the message field while a move waits for the turn or for its worktree,
  or when that worktree could not be made.
  """
  attr :line, :any, required: true, doc: "`{kind, words}` from `line/4`, or nil"
  attr :running, :boolean, default: false
  attr :link, :string, default: nil, doc: "the thread it went on as, on another machine"

  def status(assigns) do
    ~H"""
    <p
      :if={@line}
      id="composer-place-line"
      role="status"
      class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 px-1 text-meta text-ink-2"
    >
      <span class="min-w-0 wrap-anywhere">{elem(@line, 1)}</span>
      <.link
        :if={@link}
        id="place-gone"
        navigate={@link}
        class="font-semibold text-ink underline-offset-4 hover:underline max-desk:min-h-(--o-hit)"
      >
        Open thread
      </.link>
      <span :if={elem(@line, 0) in [:after_turn, :leaves, :stuck, :failed_away]} class="flex gap-2">
        <.button
          :if={elem(@line, 0) in [:leaves, :stuck, :failed_away]}
          id="place-stay"
          type="button"
          size="sm"
          intent={:tertiary}
          phx-click="place_stay"
        >
          {if elem(@line, 0) == :failed_away, do: "Dismiss", else: "Stay here"}
        </.button>
        <.button
          :if={elem(@line, 0) == :after_turn or (elem(@line, 0) == :leaves and @running)}
          id="place-stop-now"
          type="button"
          size="sm"
          phx-click="stop"
        >
          Stop now
        </.button>
      </span>
    </p>
    """
  end

  @doc """
  What `status/1` says of `record`, whose newest session is `session`: a new worktree is
  being made, it could not be made, or the move waits for the turn that runs.
  """
  @spec line(map(), map() | nil, String.t() | nil, boolean()) :: {atom(), String.t()} | nil
  def line(%{away: %{"state" => "waiting", "adds" => adds} = away}, _session, _project, _running)
      when adds in ~w(repo project) do
    %{"project" => project, "instance" => there} = away

    step =
      if adds == "repo",
        do: "Copies the repo to #{there}, then adds #{project} and moves there.",
        else: "Adds #{project} on #{there}, then moves there."

    {:leaves, step}
  end

  def line(%{away: %{"state" => "waiting"} = away}, _session, _project, running),
    do: {:leaves, "Moves to #{there(away)}#{if running, do: " after this turn"}."}

  def line(%{away: %{"state" => "moving"} = away}, _session, _project, _running) do
    if Away.stuck?(away),
      do: {:stuck, "The move to #{there(away)} stopped. The thread is still here."},
      else: {:leaving, "Moving to #{there(away)}."}
  end

  def line(%{away: %{"state" => "failed"} = away}, _session, _project, _running),
    do:
      {:failed_away,
       "The thread stays here, it did not move to #{away["instance"]}. #{away["words"]}"}

  def line(%{worktree_state: :pending, carry_from_id: id}, _session, project, _running)
      when is_binary(id),
      do: {:making, "Making a worktree in #{project}. The thread moves there when it is ready."}

  def line(%{worktree_error: "" <> error, carry_from_id: id}, _session, _project, _running)
      when is_binary(id),
      do: {:failed, "The worktree could not be made, so the thread did not move. #{error}"}

  def line(%{} = record, %{} = session, project, true) do
    if Place.moved?(record, session),
      do: {:after_turn, "Moves to #{where(project, Place.path(record))} after this turn."}
  end

  def line(%{away: %{"state" => "gone"} = away}, _session, _project, _running),
    do: {:gone, "This thread went on as a thread in #{there(away)}."}

  def line(_record, _session, _project, _running), do: nil

  defp there(%{"project" => project, "instance" => instance}),
    do: "#{project || "no project"} on #{instance}"

  @doc "The page of the thread that `record`, as this machine or the link has it, went on as, or nil."
  @spec gone_path(map() | nil) :: String.t() | nil
  def gone_path(%{away: %{"state" => "gone", "instance" => instance, "slug" => slug}}) do
    if instance == Ontic.Instances.name(),
      do: "/chat/" <> slug,
      else: Fleet.thread_path(instance, slug)
  end

  def gone_path(_record), do: nil

  @doc """
  `line/4` for the page of a linked machine, as JSON. That page draws `after_turn` only
  while a turn runs, and `moved` until the next session starts in the new place. A link that serves
  `only` one domain reads a folder by its name.
  """
  @spec line_json(map() | nil, map() | nil, map() | nil, atom()) :: map() | nil
  def line_json(record, session, project, only \\ nil)
  def line_json(nil, _session, _project, _only), do: nil

  def line_json(record, session, project, only) do
    line =
      if match?(%{status: :ended}, session) and Place.moved?(record, session),
        do: {:moved, pending_line(record, project, nil).text},
        else: line(record, session, project && project.name, true)

    with {kind, words} <- line do
      words = if only, do: Ontic.Paths.names_only(words), else: words
      %{"kind" => to_string(kind), "words" => words}
    end
  end

  @doc "The line in the thread where its next message goes on after a move."
  def pending_line(record, project, id) do
    where = where(project && project.name, Place.path(record))

    %{
      id: id,
      type: :system,
      text: "#{Entries.moved(Away.carried_from(record))} #{where}. #{PlaceAct.comes(record)}",
      icon: "hero-folder-micro",
      at: DateTime.utc_now()
    }
  end

  defp where(project, path), do: "#{project || "no project"}, #{Place.words(path)}"

  ## The menu

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    # What a move that has gone on since refused is no longer true.
    stale? = socket.assigns[:page] != nil and socket.assigns[:away] != assigns[:away]
    socket = assign(socket, assigns)
    socket = if stale?, do: assign(socket, error: nil), else: socket

    if socket.assigns[:page] do
      {:ok, socket}
    else
      {:ok,
       socket
       |> assign(
         page: :main,
         place: nil,
         target: nil,
         repo: false,
         folders: [],
         machines: [],
         pick: nil,
         notes: [],
         error: nil,
         typed: "",
         busy: true
       )
       |> ask("place", %{})}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_event("project", %{"id" => id}, socket),
    do:
      {:noreply,
       open_folders(socket, Enum.find(socket.assigns.place["projects"], &(&1["id"] == id)))}

  def handle_event("folders", _params, socket),
    do: {:noreply, open_folders(socket, project(socket.assigns.place))}

  # One pick: the thread goes on in the same project there, or in none.
  def handle_event("machine", %{"name" => name}, socket) do
    case Enum.find(socket.assigns.machines, &(&1.name == name and &1.takes?)) do
      nil ->
        {:noreply, socket}

      %{project: there, add: add, notes: notes} ->
        # One that is added there takes its name along.
        project = there || (add && Map.put(socket.assigns.project, :slug, nil))

        pick = %{
          "machine" => name,
          "project" => project && project.slug,
          "name" => project && project.name,
          "domain" => socket.assigns.place["domain"],
          "adds" => add && if(notes == [], do: "project", else: "repo")
        }

        socket = assign(socket, pick: pick, busy: true, error: nil)

        # What stays behind stands at a row that clones, so the tap on it is the only one.
        {:noreply, if(notes == [], do: ask(socket, "place_left", pick), else: go(socket))}
    end
  end

  def handle_event("folder", %{"pick" => pick}, socket) when pick in ~w(new own),
    do: {:noreply, pick(socket, %{"folder" => pick})}

  def handle_event("folder", %{"pick" => path}, socket),
    do: {:noreply, pick(socket, %{"path" => path})}

  def handle_event("typed", %{"path" => path}, socket) do
    case String.trim(path) do
      "" -> {:noreply, assign(socket, error: "Write the folder's path.", typed: path)}
      path -> {:noreply, socket |> assign(typed: path) |> pick(%{"path" => path})}
    end
  end

  def handle_event("back", _params, socket),
    do: {:noreply, assign(socket, page: :main, pick: nil, error: nil, busy: false)}

  def handle_event("move", _params, %{assigns: %{pick: %{}}} = socket),
    do: {:noreply, socket |> assign(busy: true) |> go()}

  def handle_event("move", _params, socket), do: {:noreply, socket}

  defp go(%{assigns: %{pick: %{"machine" => _} = pick}} = socket),
    do: ask(socket, "place_leave", Map.put(pick, "move", ThreadAway.id()))

  defp go(%{assigns: %{pick: pick}} = socket), do: ask(socket, "place_go", pick)

  # Every linked machine, the thread's own first, each with the project the thread would go on
  # in there, or why it cannot go. One that only connects to this machine cannot take it either:
  # a move goes over a link that this machine opens.
  defp machines(%{machine: own, project: project}, domain) do
    projects = if project, do: Fleet.same_project(own, project.slug), else: %{}

    peers =
      for peer <- Store.list(),
          connects? <- [Ontic.Instances.connects?(peer)],
          connects? or Store.opens?(peer),
          do: {peer.name, connects?, if(not connects?, do: closed(peer, domain))}

    shut = for {name, connects?, why} <- peers, connects? or why != nil, do: name

    for {name, connects?, why} <- [{Ontic.Instances.name(), false, nil} | peers] do
      there = if project, do: Map.get(projects, name, :older), else: {:ok, nil}
      why = if name != own and not connects?, do: why || refused(there, project)

      %{
        name: name,
        connects?: connects?,
        why: why,
        add: nil,
        notes: [],
        asks?: why != nil and there == :none and name not in shut,
        takes?: name != own and not connects? and why == nil,
        project: with({:ok, project} <- there, do: project, else: (_none -> nil))
      }
    end
    |> Enum.sort_by(&(&1.name != own))
  end

  defp closed(peer, domain) do
    cond do
      Fleet.down?(peer) -> "Cannot be reached now"
      domain in ["" | Enum.map(peer.allowed_domains, &to_string/1)] -> nil
      true -> "Takes no #{domain} threads"
    end
  end

  defp refused({:ok, _project}, _own), do: nil
  defp refused(:none, own), do: "Does not have #{own.name}"
  defp refused(:older, _own), do: "Needs a newer Ontic to say which projects it has"
  defp refused(:unknown, own), do: "Ontic could not read which repo #{own.name} is of"

  defp open_folders(socket, target),
    do:
      socket
      |> assign(target: target, error: nil, busy: true)
      |> ask("place_folders", %{"project" => id(target)})

  defp pick(socket, folder) do
    pick = Map.put(folder, "project", id(socket.assigns.target))
    socket |> assign(pick: pick, busy: true, error: nil) |> ask("place_left", pick)
  end

  defp id(project), do: project && project["id"]

  defp domain("work"), do: :work
  defp domain("personal"), do: :personal
  defp domain(_none), do: nil

  defp project(place), do: Enum.find(place["projects"], &(&1["id"] == place["project"]))

  # Git counts beside the page, and so does all a linked machine answers.
  defp ask(%{assigns: %{instance: nil, slug: slug}} = socket, name, params)
       when name != "place_left",
       do: answered(name, Act.run(Thread.load(slug), name, params), socket)

  defp ask(%{assigns: %{instance: nil, slug: slug}} = socket, name, params),
    do: start_async(socket, name, fn -> Act.run(Thread.load(slug), name, params) end)

  defp ask(%{assigns: %{instance: instance, slug: slug}} = socket, name, params),
    do: start_async(socket, name, fn -> act(instance, slug, name, params) end)

  defp act(nil, slug, name, params), do: Act.run(Thread.load(slug), name, params)

  defp act(instance, slug, name, params) do
    with {:error, reason} <- Fleet.thread_act(instance, slug, name, params),
         do: {:error, OnticWeb.ThreadLive.Remote.act_words(reason, instance)}
  end

  # Beside the page: whether `to` can get the project, and with a clone also how big it is and
  # what of the thread's work stays behind.
  defp add(%{machine: from, instance: instance, slug: slug, project: project}, to, domain) do
    source =
      case act(instance, slug, "place_repo", %{}) do
        {:ok, %{"url" => _url} = source} -> source
        _none_or_older -> nil
      end

    with {:clone, how} <- AddThere.offer(from, project.slug, to, source) do
      pick = %{"machine" => to, "project" => nil, "name" => project.name, "domain" => domain}

      notes =
        case act(instance, slug, "place_left", pick) do
          {:ok, %{"notes" => notes}} -> notes
          _no_answer -> [@uncounted]
        end

      {:clone, how, Clones.size(source["bytes"]), notes}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(name, {:ok, answer}, socket), do: {:noreply, answered(name, answer, socket)}

  def handle_async("place_left", _exit, socket),
    do: {:noreply, answered("place_left", {:ok, %{"notes" => [@uncounted]}}, socket)}

  def handle_async(name, _exit, socket),
    do: {:noreply, answered(name, {:error, "That took too long. Try again."}, socket)}

  defp answered("place", {:ok, place}, socket) do
    # An older Ontic does not say the domain, and refuses what the link is not for.
    machines = machines(socket.assigns, place["domain"] || "")
    asked = Map.take(socket.assigns, [:machine, :instance, :slug, :project])

    for %{asks?: true, name: to} <- machines, reduce: socket do
      socket -> start_async(socket, {:add, to}, fn -> add(asked, to, place["domain"]) end)
    end
    |> assign(place: place, machines: machines, busy: false)
  end

  defp answered({:add, name}, offer, socket) do
    own = socket.assigns.project.name

    fields =
      case offer do
        {:can, how} ->
          why = "One tap adds #{own} there and moves the thread"
          %{add: how, takes?: true, why: why}

        {:clone, how, size, notes} ->
          why = "One tap clones the repo there (#{size}), adds #{own} and moves the thread."
          %{add: how, takes?: true, why: why, notes: [@left_behind | notes]}

        {:cannot, why} ->
          %{why: "Does not have #{own}. #{why}"}

        {:error, _too_long} ->
          %{}
      end

    machines =
      for machine <- socket.assigns.machines,
          do: if(machine.name == name, do: Map.merge(machine, fields), else: machine)

    assign(socket, machines: machines)
  end

  defp answered("place_folders", {:ok, %{"repo" => repo?, "folders" => folders}}, socket) do
    %{target: target, place: place} = socket.assigns

    if folders == [] and id(target) != place["project"],
      do: pick(socket, %{"folder" => "keep"}),
      else: assign(socket, page: :folders, repo: repo?, folders: folders, busy: false)
  end

  # The move goes on from this machine, which reaches both.
  defp answered("place_leave", {:ok, moved}, socket) do
    %{pick: pick, instance: instance, slug: slug} = socket.assigns
    here = Ontic.Instances.name()

    {:ok, _job} =
      ThreadAway.start(%{
        move: moving(moved),
        slug: slug,
        from: instance,
        to: if(pick["machine"] != here, do: pick["machine"]),
        project: pick["project"],
        add: Enum.find(socket.assigns.machines, &(&1.name == pick["machine"])).add
      })

    send(self(), :place_done)
    assign(socket, busy: false)
  end

  # They went back while the files were counted.
  defp answered("place_left", _answer, %{assigns: %{busy: false}} = socket), do: socket

  defp answered("place_left", {:ok, %{"notes" => []}}, socket), do: go(socket)

  defp answered("place_left", {:ok, %{"notes" => notes}}, socket),
    do: assign(socket, page: :confirm, notes: notes, busy: false)

  defp answered("place_go", {:ok, _moved}, socket) do
    send(self(), :place_done)
    assign(socket, busy: false)
  end

  defp answered(_name, {:error, words}, socket) do
    page =
      case socket.assigns do
        %{page: :confirm, pick: %{"machine" => _}} -> :main
        %{page: :confirm} -> :folders
        %{page: page} -> page
      end

    assign(socket, page: page, busy: false, error: words)
  end

  defp moving(%{"record" => %{"away" => %{"move" => move}}}), do: move
  defp moving(%{away: %{"move" => move}}), do: move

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
          <p
            :if={@place == nil and @error == nil}
            id="place-loading"
            role="status"
            class="flex items-center gap-2 px-2.5 py-2 text-meta text-graphite"
          >
            <.spinner size="sm" /> Asking {@machine}
          </p>
          <.main
            :if={@page == :main and @place != nil}
            place={@place}
            machine={@machine}
            machines={@machines}
            busy={@busy}
            target={@myself}
          />
          <.folder_page
            :if={@page == :folders}
            repo={@repo}
            folders={@folders}
            project={@target}
            place={@place}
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
          :if={@place}
          id="place-note"
          class="border-t border-line px-2.5 pt-2 text-meta text-pretty text-graphite"
        >
          {if @running, do: "Moves after this turn. "}{@place[
            if(@pick["machine"], do: "away", else: "comes")
          ]}
        </p>
      </.sheet>
    </div>
    """
  end

  attr :place, :map, required: true
  attr :machine, :string, required: true
  attr :machines, :list, required: true
  attr :busy, :boolean, required: true
  attr :target, :any, required: true

  defp main(assigns) do
    ~H"""
    <.heading>Project</.heading>
    <.choice
      id="place-project-none"
      checked={@place["project"] == nil}
      busy={@busy}
      phx-click="project"
      phx-value-id=""
      phx-target={@target}
    >
      No project
    </.choice>
    <.choice
      :for={project <- @place["projects"]}
      id={"place-project-" <> project["id"]}
      checked={project["id"] == @place["project"]}
      busy={@busy}
      phx-click="project"
      phx-value-id={project["id"]}
      phx-target={@target}
    >
      <Glyphs.kind_glyph kind={:project} class="size-4 shrink-0" />
      <span class="min-w-0 truncate">{project["name"]}</span>
      <.domain_tag
        :if={domain = domain(project["domain"])}
        domain={domain}
        class="shrink-0"
      />
    </.choice>
    <.heading>Folder</.heading>
    <.choice
      id="place-folders"
      checked={false}
      busy={@busy || @place["path"] == nil}
      phx-click="folders"
      phx-target={@target}
    >
      <.icon name="hero-folder-mini" class="size-4 shrink-0 text-icon" />
      <span class="min-w-0 truncate">{@place["name"]}</span>
      <.icon name="hero-chevron-right-micro" class="ml-auto size-4 shrink-0 text-icon" />
    </.choice>
    <.heading :if={match?([_, _ | _], @machines)}>Machine</.heading>
    <div :for={machine <- if(match?([_, _ | _], @machines), do: @machines, else: [])}>
      <.choice
        id={"place-machine-" <> machine.name}
        checked={machine.name == @machine}
        busy={@busy or (machine.name != @machine and not machine.takes?)}
        aria-describedby={machine.why && "place-why-" <> machine.name}
        phx-click="machine"
        phx-value-name={machine.name}
        phx-target={@target}
      >
        <.icon name="hero-server-stack-mini" class="size-4 shrink-0 text-icon" />
        <span class="min-w-0 truncate">{machine.name}</span>
      </.choice>
      <p
        :if={machine.why}
        id={"place-why-" <> machine.name}
        class="pr-2.5 pb-1 pl-8.5 text-meta text-pretty text-graphite max-desk:-mt-2"
      >
        {machine.why}<span :for={note <- machine.notes} class="block">{note}</span>
      </p>
    </div>
    <%!-- What comes along can be less than on this machine. --%>
    <p
      :if={match?([_, _ | _], @machines) and @place["away"] != @place["comes"]}
      id="place-away-note"
      class="px-2.5 pb-1 text-meta text-pretty text-graphite"
    >
      On another machine: {@place["away"]}
    </p>
    <p
      :for={machine <- @machines}
      :if={machine.connects?}
      id={"place-connects-" <> machine.name}
      class="px-2.5 pb-1 text-meta text-pretty text-graphite"
    >
      {machine.name} connects to this machine, not the other way round. To move a thread to or from it, open the thread in the Ontic of {machine.name}.
    </p>
    """
  end

  attr :repo, :boolean, required: true
  attr :folders, :list, required: true
  attr :project, :map, required: true
  attr :place, :map, required: true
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
        {if @project, do: @project["name"], else: "No project"}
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
      checked={folder["path"] == @place["path"]}
      busy={@busy}
      phx-click="folder"
      phx-value-pick={folder["path"]}
      phx-target={@target}
    >
      <.icon name="hero-folder-mini" class="size-4 shrink-0 text-icon" />
      <span class="min-w-0 truncate">{folder["name"]}</span>
      <span :if={folder["branch"]} class="min-w-0 truncate font-normal text-graphite">
        {folder["branch"]}
      </span>
    </.choice>
    <.choice
      id="place-folder-own"
      checked={@place["own"]}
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
