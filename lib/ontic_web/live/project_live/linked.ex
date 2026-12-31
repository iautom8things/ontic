defmodule OnticWeb.ProjectLive.Linked do
  @moduledoc """
  The page of a project on a linked machine, /instances/:instance/projects/:slug
  (ontic.web.project.req.linked_page), drawn by the parts a project here has.

  A project that this machine has too opens its own page, which shows the leads and threads of
  every machine, so no link needs to know which it is.

  Overview has its threads, the archived ones too, its autonomy settings and its facts, Decisions its decisions, Timeline what changed in them, Work what runs and waits for it, Board its tickets, Worktrees the
  checkouts of its repo and Handover the owner's steps of its handover. Its lead and threads come from what that
  machine last sent, so they stand there at once and while it is out of reach. Its workers come from the same and from one read of the project
  (`Ontic.Fleet.Remote.get_project/2`), which also has the ones that ended long ago. The read
  runs again when that machine sends something new, at most once every few seconds.

  Nothing stands here that cannot be done from here.
  """
  use OnticWeb, :html

  import OnticWeb.ProjectComponents,
    only: [domain_label: 1, project_threads: 1, thread_rows: 4, upload_list: 1]

  import OnticWeb.ShellComponents, only: [lamp: 1, page: 1, page_head: 1, peer_unreachable: 1]
  import OnticWeb.WorkerComponents, only: [remote_worker_object: 1]

  import Phoenix.LiveView,
    only: [
      connected?: 1,
      push_navigate: 2,
      push_patch: 2,
      put_flash: 3,
      send_update: 2,
      start_async: 3
    ]

  alias Ontic.Fleet.{Pins, Reach, Remote, Store}
  alias Ontic.Projects
  alias Ontic.Projects.Repository
  alias OnticWeb.Components.{LinkedProjectSheet, WorkerMenu}
  alias OnticWeb.LinkedProjectEdit

  alias OnticWeb.ProjectLive.{
    Facts,
    LinkedAccounts,
    LinkedAutonomy,
    LinkedBackfill,
    LinkedBoard,
    LinkedHandover,
    LinkedSources,
    LinkedTimeline,
    LinkedTruth,
    LinkedUploads,
    LinkedWork,
    LinkedWorktrees,
    Tabs,
    Truth
  }

  alias OnticWeb.ThreadLive.RemoteFact
  alias OnticWeb.{LinkedProjects, SetupPages, WorkerCards}

  @read_again_ms 3_000
  @backfill_events LinkedBackfill.events()
  @ended ~w(merged stopped ended)
  @ended_shown 5

  # The handover, the backfill and the decisions that wait belong to the project there, also when
  # this machine has the project too.
  def mount(%{"instance" => instance, "slug" => slug, "tab" => tab}, socket)
      when tab in ~w(handover backfill truth),
      do: open(instance, slug, socket)

  # The Board of that machine opens in a frame where the link allows it. `copy` says that it did
  # not, so nothing leads back and forth.
  def mount(%{"instance" => instance, "slug" => slug} = params, socket) do
    tab = params["tab"]
    board = if tab == "tickets" and params["copy"] != "true", do: board_path(instance, slug)

    case here([{instance, slug}]) do
      %{{^instance, ^slug} => own} ->
        query = if tab, do: %{tab: tab}, else: %{}
        {:ok, push_navigate(socket, to: ~p"/projects/#{own}?#{query}")}

      _none when board != nil ->
        {:ok, push_navigate(socket, to: board)}

      _none ->
        open(instance, slug, socket)
    end
  end

  @doc "The address here of the Board of a project of `instance` in a frame, or nil without one."
  @spec board_path(String.t(), String.t()) :: String.t() | nil
  def board_path(instance, slug),
    do: SetupPages.path(instance, "/projects/#{URI.encode(slug)}/board")

  @doc "The same for its Backfill, at the `step` that a link names."
  @spec backfill_path(String.t(), String.t(), String.t() | nil) :: String.t() | nil
  def backfill_path(instance, slug, step \\ nil) do
    query = if step, do: "?" <> URI.encode_query(step: step), else: ""
    SetupPages.path(instance, "/projects/#{URI.encode(slug)}/backfill" <> query)
  end

  defp open(instance, slug, socket) do
    {:ok,
     socket
     |> assign(
       instance: instance,
       slug: slug,
       read: :loading,
       project: nil,
       tab: "overview",
       copy?: false,
       board: LinkedBoard.new(),
       handover: LinkedHandover.new(),
       backfill: LinkedBackfill.new(),
       work: LinkedWork.new(),
       worktrees: LinkedWorktrees.new(),
       accounts: LinkedAccounts.new(),
       autonomy: LinkedAutonomy.new(),
       sources: LinkedSources.new(),
       timeline: LinkedTimeline.new(),
       truth: LinkedTruth.new(),
       archived: [],
       archived_read?: false,
       show_archived: false,
       facts_q: "",
       glyphs: %{},
       repo: "",
       read_soon?: false,
       starting?: false,
       edit?: false,
       archiving?: false,
       reloading?: false,
       sending: nil,
       unsent: [],
       show_all_threads: false,
       show_ended: false,
       fact: nil,
       review: nil,
       decide?: false,
       ctx: nil
     )
     |> put()
     |> LinkedUploads.allow()
     |> read()}
  end

  @doc """
  The projects of linked machines, as `{machine, slug}`, that this machine has too, each with
  its slug here, by the rule `Remote.of_project/2` finds the linked ones. The page of such a
  one leads to the page here, and the rail gives it no row of its own.
  """
  @spec here([{String.t(), String.t()}]) :: %{{String.t(), String.t()} => String.t()}
  def here(projects) do
    entries =
      for {machine, slug} = key <- projects, entry = machine |> Store.get() |> entry(slug) do
        {key, entry}
      end

    if entries == [] do
      %{}
    else
      open = Enum.filter(Projects.list(as: :owner), &is_nil(&1.archived_at))
      repositories = Repository.all(open)

      for {key, entry} <- entries,
          own = Enum.find(open, &same?(&1, repositories[&1.id], entry)),
          into: %{},
          do: {key, own.slug}
    end
  end

  @doc "The name of the project `slug` of `instance`, as that machine last sent it."
  @spec name(String.t(), String.t()) :: String.t()
  def name(instance, slug), do: (instance |> Store.get() |> entry(slug) || %{})["name"] || slug

  defp same?(_project, {:ok, key}, entry), do: entry["repo"] == key

  defp same?(project, :none, entry),
    do:
      entry["no_repo"] == true and entry["slug"] == project.slug and
        domain(entry) == project.domain

  defp same?(_project, :unknown, _entry), do: false

  def pick_tab(socket, params) do
    tab =
      if params["tab"] in ~w(work tickets truth timeline handover backfill worktrees accounts),
        do: params["tab"],
        else: "overview"

    handover = %{socket.assigns.handover | step: params["step"]}
    q = if tab == socket.assigns.tab, do: socket.assigns.facts_q, else: ""
    edit? = params["edit"] == "true"

    socket
    |> assign(tab: tab, handover: handover, facts_q: q, copy?: params["copy"] == "true")
    |> assign(archived_read?: false, edit?: edit?, decide?: false)
    |> LinkedSources.opened()
    |> assign(fact: with("" <- params["fact"], do: nil))
    |> assign(
      review: if(tab == "overview" and params["review"] in Facts.reviews(), do: params["review"])
    )
    |> update(:truth, &if(tab == "truth", do: LinkedTruth.pick(&1, params), else: &1))
    |> read_tab()
  end

  # A link to one of these two tabs can come from a page that does not know which of them the
  # project there has. The Backfill of that machine opens in a frame where the link allows it.
  defp read_tab(%{assigns: %{tab: tab, project: %{"handover" => handover?}}} = socket)
       when tab in ~w(handover backfill) and is_boolean(handover?) do
    %{instance: instance, slug: slug, copy?: copy?, handover: %{step: step}} = socket.assigns
    framed = if not handover? and not copy?, do: backfill_path(instance, slug, step)

    if framed do
      push_navigate(socket, to: framed, replace: true)
    else
      socket
      |> assign(tab: if(handover?, do: "handover", else: "backfill"))
      |> read_shown()
    end
  end

  defp read_tab(socket), do: read_shown(socket)

  defp read_shown(%{assigns: %{tab: "worktrees"}} = socket), do: LinkedWorktrees.news(socket)
  defp read_shown(%{assigns: %{tab: "accounts"}} = socket), do: LinkedAccounts.read(socket)
  defp read_shown(%{assigns: %{tab: "timeline"}} = socket), do: LinkedTimeline.read(socket)
  defp read_shown(%{assigns: %{tab: "backfill"}} = socket), do: LinkedBackfill.read(socket)

  defp read_shown(%{assigns: %{tab: "overview"}} = socket),
    do: socket |> glyphs() |> read_archived() |> LinkedAutonomy.read() |> LinkedSources.read()

  defp read_shown(%{assigns: %{tab: "truth"}} = socket),
    do: socket |> glyphs() |> LinkedTruth.read()

  defp read_shown(socket), do: socket |> read_work() |> read_board() |> read_handover()

  # What the kinds of facts look like, as this machine has them.
  defp glyphs(%{assigns: %{glyphs: none}} = socket) when none == %{},
    do: if(connected?(socket), do: assign(socket, glyphs: Facts.glyphs()), else: socket)

  defp glyphs(socket), do: socket

  # A busy project has hundreds of them, so they are read when the tab opens and not with every
  # change on that machine.
  defp read_archived(%{assigns: %{archived_read?: false, project: %{} = project}} = socket) do
    %{instance: instance, slug: slug} = socket.assigns

    if connected?(socket) and LinkedProjects.whole?(project) do
      socket
      |> assign(archived_read?: true)
      |> start_async(:linked_archived, fn -> LinkedProjects.archived(instance, slug) end)
    else
      socket
    end
  end

  defp read_archived(socket), do: socket

  defp read_work(%{assigns: %{tab: tab}} = socket) when tab in ~w(work tickets),
    do: LinkedWork.read(socket)

  defp read_work(socket), do: socket

  defp read_handover(%{assigns: %{tab: "handover", project: %{"handover" => true}}} = socket),
    do:
      if(socket.assigns.handover.found,
        do: LinkedHandover.watch(socket),
        else: LinkedHandover.read(socket)
      )
      |> LinkedBackfill.read()

  defp read_handover(socket), do: socket

  defp read_board(%{assigns: %{tab: "tickets"}} = socket), do: LinkedBoard.read(socket)
  defp read_board(socket), do: socket

  # One read at a time, off the page's process.
  defp read(%{assigns: %{instance: instance, slug: slug}} = socket) do
    if connected?(socket),
      do: start_async(socket, :linked_project, fn -> Remote.get_project(instance, slug) end),
      else: socket
  end

  defp put(%{assigns: %{instance: instance, slug: slug, project: project}} = socket) do
    peer = Store.get(instance)
    entry = entry(peer, slug)
    agents = Enum.filter(Remote.agents(), &(&1.instance == instance and &1.project_slug == slug))
    domain = domain(project || entry || List.first(agents) || %{})

    assign(socket,
      name: (project || entry || %{})["name"] || slug,
      domain: domain,
      lead: lead(agents, entry, instance),
      repo: (entry || %{})["repo"] || "",
      # Not `threads`, where the Shell hook puts this machine's rows when one changes.
      linked_threads: threads(agents),
      workers: workers(peer, slug, project),
      pinned?: Pins.pinned?({instance, slug}, (entry || %{})["rail_pinned"] != false),
      start?:
        if((entry || project || %{})["shared"] == true,
          do: Remote.starts_opened?(instance),
          else: domain != nil and instance in Remote.thread_machines(domain)
        )
    )
  end

  @doc "The projects of linked machines that have no page here, for the list on Projects."
  @spec only_there([map()]) :: [map()]
  def only_there(projects) do
    here = projects |> Enum.map(&{&1.instance, &1.slug}) |> here()
    Enum.reject(projects, &is_map_key(here, {&1.instance, &1.slug}))
  end

  # The project as the machine's list of leads has it. An older Ontic sends no such list.
  defp entry(%{enabled: true, snapshot: %{"leads" => [_ | _] = projects}}, slug),
    do: Enum.find(projects, &(is_map(&1) and &1["slug"] == slug))

  defp entry(_peer, _slug), do: nil

  # The list also names a lead whose thread is settled, which has no row.
  defp lead(agents, entry, instance) do
    case {Enum.find(agents, & &1.lead?), entry} do
      {%{name: name, path: path} = row, _entry} ->
        %{name: name, path: path, mark: row[:mark]}

      {nil, %{"lead" => %{"slug" => slug, "name" => name}}} when is_binary(slug) ->
        %{name: name, path: Remote.thread_path(instance, slug)}

      _none ->
        nil
    end
  end

  defp threads(agents) do
    agents
    |> Enum.filter(&(&1.open and !&1.lead? and match?("thread:" <> _, &1.peer_key)))
    |> OnticWeb.RailPeers.peer_rows([], :all)
  end

  # What the machine last sent wins over the read, which is older.
  defp workers(%{enabled: true} = peer, slug, project) do
    snapshot = peer.snapshot || %{}
    read = %{peer | snapshot: Map.put(snapshot, "workers", (project || %{})["workers"])}

    [peer, read]
    |> Remote.workers()
    |> Enum.filter(&(&1.project == slug))
    |> Enum.uniq_by(& &1.ref)
    |> Enum.sort_by(&(&1.at || ~U[1970-01-01 00:00:00Z]), {:desc, DateTime})
    |> Enum.split_with(&(&1.state not in @ended))
  end

  defp workers(_none, _slug, _project), do: {[], []}

  defp domain(%{domain: domain}), do: domain
  defp domain(%{"domain" => "work"}), do: :work
  defp domain(%{"domain" => "personal"}), do: :personal
  defp domain(_unknown), do: nil

  ## What the owner does

  def handle_event("remote-retry", _params, socket),
    do: {:noreply, socket |> assign(read: :loading) |> read()}

  def handle_event("remote-edit", _params, socket),
    do: {:noreply, push_patch(socket, to: page_path(socket, %{edit: "true"}))}

  def handle_event("remote-reload", _params, socket),
    do: {:noreply, socket |> assign(reloading?: true) |> read()}

  def handle_event("validate-upload", _params, socket), do: {:noreply, socket}

  def handle_event("cancel-upload", %{"ref" => ref}, socket),
    do: {:noreply, LinkedUploads.cancel(socket, ref)}

  # The pin is this machine's own, so it takes no answer from there.
  def handle_event("remote-pin", %{"pin" => pin}, socket) when pin in ~w(true false) do
    %{instance: instance, slug: slug, name: name} = socket.assigns
    pin? = pin == "true"
    :ok = Pins.pin({instance, slug}, pin?)

    text =
      if pin?, do: "Pinned #{name} to the sidebar.", else: "Unpinned #{name} from the sidebar."

    undo = %{text: text, undo: "remote-pin", undo_value: %{pin: to_string(not pin?)}}
    {:noreply, socket |> assign(pinned?: pin?) |> put_flash(:info, undo)}
  end

  def handle_event("remote-archive", _params, socket), do: {:noreply, archive(socket, true)}
  def handle_event("remote-restore", _params, socket), do: {:noreply, archive(socket, false)}

  # One thread for one click. A click while it starts does nothing.
  def handle_event(
        "remote-new-thread",
        _params,
        %{assigns: %{start?: true, starting?: false} = assigns} = socket
      ) do
    %{instance: instance, slug: slug, domain: domain} = assigns

    {:noreply,
     socket
     |> assign(starting?: true)
     |> start_async(:linked_thread, fn ->
       Remote.create_thread(instance, :all, %{project: slug, domain: domain})
     end)}
  end

  def handle_event(event, params, socket) when event in @backfill_events,
    do: {:noreply, LinkedBackfill.handle_event(event, params, socket)}

  def handle_event(event, params, socket)
      when event in ~w(questions-change save-questions pick-downloads refresh-downloads import hs-approve
                  acc-run acc-mark acc-toggle),
      do: {:noreply, LinkedHandover.handle_event(event, params, socket)}

  # /prs has the buttons for one that a linked machine watches.
  def handle_event("open_pr_details", %{"id" => id}, socket),
    do: {:noreply, push_navigate(socket, to: ~p"/prs?#{[item: id]}")}

  def handle_event(event, params, socket)
      when event in ~w(watch-linked-pr linked-board pm-undo retry_commitment resolve_commitment),
      do: {:noreply, LinkedWork.handle_event(event, params, socket)}

  def handle_event("wt-" <> _ = event, params, socket),
    do: {:noreply, LinkedWorktrees.handle_event(event, params, socket)}

  def handle_event("ppl-" <> _ = event, params, socket),
    do: {:noreply, LinkedAccounts.handle_event(event, params, socket)}

  def handle_event(event, params, socket)
      when event in ~w(toggle-project-autonomy save-project-autonomy-allowlists),
      do: {:noreply, LinkedAutonomy.handle_event(event, params, socket)}

  def handle_event("linked-sources-more", _params, socket),
    do: {:noreply, LinkedSources.more(socket)}

  def handle_event("timeline-earlier", _params, socket),
    do: {:noreply, LinkedTimeline.more(socket)}

  def handle_event("open-decide", _params, socket), do: {:noreply, assign(socket, decide?: true)}

  def handle_event("close-decide", _params, socket),
    do: {:noreply, assign(socket, decide?: false)}

  def handle_event("scan-impact", %{"ref" => ref}, socket),
    do: {:noreply, LinkedTruth.scan(socket, ref)}

  def handle_event("decision-filter", %{"filter" => view}, socket) do
    truth = LinkedTruth.pick(socket.assigns.truth, %{"view" => view})
    {:noreply, push_patch(socket, to: page_path(socket.assigns, "truth", truth))}
  end

  def handle_event("truth-date", %{"truth" => %{"date" => date}} = params, socket) do
    truth =
      LinkedTruth.pick(socket.assigns.truth, Map.put(params, "date", date))

    {:noreply, push_patch(socket, to: page_path(socket.assigns, "truth", truth))}
  end

  def handle_event("more_linked_tickets", _params, socket),
    do: {:noreply, LinkedBoard.more(socket)}

  def handle_event("show_archived_threads", _params, socket),
    do: {:noreply, update(socket, :show_archived, &(!&1))}

  def handle_event("linked-facts-search", %{"q" => q}, socket),
    do: {:noreply, assign(socket, facts_q: q)}

  def handle_event("show_all_threads", _params, socket),
    do: {:noreply, update(socket, :show_all_threads, &(!&1))}

  def handle_event("show_ended_workers", _params, socket),
    do: {:noreply, update(socket, :show_ended, &(!&1))}

  # The machine is the page's own, never the one a click names.
  def handle_event("remote_" <> action, %{"ticket" => ref}, socket)
      when action in ~w(stop retry start_now dismiss),
      do: {:noreply, WorkerCards.operate(socket, socket.assigns.instance, action, ref)}

  def handle_event("ctx_open", %{"row" => "worker-" <> _ = dom} = params, socket) do
    {active, ended} = socket.assigns.workers
    ctx = (active ++ ended) |> WorkerMenu.linked(dom) |> WorkerMenu.at(dom, params)
    {:noreply, assign(socket, ctx: ctx)}
  end

  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, ctx: nil)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  def handle_async(:linked_project, {:ok, {:ok, %{} = project}}, socket) do
    socket = if socket.assigns.reloading?, do: put_flash(socket, :info, "Reloaded."), else: socket

    {:noreply,
     socket
     |> assign(read: :ok, project: project, reloading?: false)
     |> put()
     |> read_tab()}
  end

  def handle_async(:linked_upload, answer, socket),
    do: {:noreply, socket |> LinkedUploads.answered(answer) |> read()}

  def handle_async(:linked_archive, answer, socket) do
    name = socket.assigns.name

    socket =
      case answer do
        {:ok, {true, {:ok, _found}}} ->
          put_flash(socket, :info, %{text: "Archived #{name}.", undo: "remote-restore"})

        {:ok, {false, {:ok, _found}}} ->
          put_flash(socket, :info, "Restored #{name}.")

        {:ok, {_archive?, {:error, why}}} ->
          put_flash(socket, :error, why)

        {:exit, _reason} ->
          put_flash(socket, :error, "That did not work. Try again.")
      end

    {:noreply, socket |> assign(archiving?: false) |> read()}
  end

  def handle_async(:linked_work, answer, socket),
    do: {:noreply, LinkedWork.answered(socket, answer)}

  # The project names its boards, so it is read again too.
  def handle_async(:linked_act, answer, socket),
    do: {:noreply, socket |> LinkedWork.done(answer) |> read()}

  # One that does not answer, or an older Ontic, is named by the facts below the threads.
  def handle_async(:linked_archived, answer, socket) do
    case answer do
      {:ok, {:ok, threads}} -> {:noreply, assign(socket, archived: threads)}
      {:ok, {:gone, _why}} -> {:noreply, assign(socket, archived: [])}
      _late -> {:noreply, assign(socket, archived_read?: false)}
    end
  end

  def handle_async(:linked_sources, answer, socket),
    do: {:noreply, LinkedSources.answered(socket, answer)}

  def handle_async(:linked_accounts, answer, socket),
    do: {:noreply, LinkedAccounts.answered(socket, answer)}

  def handle_async(:linked_account, answer, socket),
    do: {:noreply, LinkedAccounts.done(socket, answer)}

  def handle_async(:linked_autonomy, answer, socket),
    do: {:noreply, LinkedAutonomy.answered(socket, answer)}

  def handle_async(:linked_autonomy_saved, answer, socket),
    do: {:noreply, LinkedAutonomy.saved(socket, answer)}

  def handle_async(:linked_timeline, answer, socket),
    do: {:noreply, LinkedTimeline.answered(socket, answer)}

  def handle_async({:linked_impact, ref}, answer, socket),
    do: {:noreply, LinkedTruth.scanned(socket, ref, answer)}

  def handle_async(:linked_truth, answer, socket),
    do: {:noreply, LinkedTruth.answered(socket, answer)}

  def handle_async(:linked_worktrees, answer, socket),
    do: {:noreply, LinkedWorktrees.answered(socket, answer)}

  def handle_async(:linked_worktree_act, answer, socket),
    do: {:noreply, LinkedWorktrees.done(socket, answer)}

  def handle_async(:linked_handover, answer, socket),
    do: {:noreply, LinkedHandover.answered(socket, answer)}

  def handle_async(:linked_backfill, answer, socket),
    do: {:noreply, LinkedBackfill.answered(socket, answer)}

  def handle_async(:linked_backfill_estimate, answer, socket),
    do: {:noreply, LinkedBackfill.estimated(socket, answer)}

  def handle_async(:linked_backfill_scan, answer, socket),
    do: {:noreply, LinkedBackfill.scanned(socket, answer)}

  def handle_async(:linked_backfill_thread, answer, socket),
    do: {:noreply, LinkedBackfill.opened(socket, answer)}

  def handle_async(:linked_board, answer, socket),
    do: {:noreply, LinkedBoard.answered(socket, answer)}

  # The machine has it no more, or this one may not see it any more. Nothing read before stays.
  def handle_async(:linked_project, {:ok, {:error, :not_found}}, socket) do
    {:noreply,
     socket
     |> assign(
       read: {:error, :not_found},
       reloading?: false,
       project: nil,
       board: LinkedBoard.new(),
       handover: LinkedHandover.new(),
       backfill: LinkedBackfill.new(),
       work: LinkedWork.new(),
       worktrees: LinkedWorktrees.new(),
       accounts: LinkedAccounts.new(),
       autonomy: LinkedAutonomy.new(),
       sources: LinkedSources.new(),
       timeline: LinkedTimeline.new(),
       truth: LinkedTruth.new(),
       archived: [],
       archived_read?: false
     )
     |> put()}
  end

  def handle_async(:linked_project, result, socket) do
    reason = with {:ok, {:error, reason}} <- result, do: reason
    {:noreply, socket |> assign(read: {:error, reason}, reloading?: false) |> put()}
  end

  def handle_async(:linked_thread, {:ok, {:ok, path}}, socket),
    do: {:noreply, push_navigate(socket, to: path)}

  def handle_async(:linked_thread, result, socket) do
    reason = with {:ok, {:error, reason}} <- result, do: reason

    {:noreply,
     socket
     |> assign(starting?: false)
     |> put_flash(:error, not_started(reason, socket.assigns.instance))}
  end

  def handle_async({:remote, _action, _instance, _ref} = asked, answer, socket),
    do: WorkerCards.result(asked, answer, socket)

  # The rows follow at once, the read a little later and only once for many changes.
  def handle_info(:fleet_refreshed, socket) do
    unless socket.assigns.read_soon?,
      do: Process.send_after(self(), :read_linked_project, @read_again_ms)

    {:noreply, socket |> assign(read_soon?: true) |> put()}
  end

  # A project that is not there any more takes its open form with it (the read after a refusal).
  def handle_info({:linked_project_edit, :refused}, socket), do: {:noreply, read(socket)}

  def handle_info({:linked_project_edit, :closed}, socket),
    do: {:noreply, push_patch(socket, to: page_path(socket, %{}))}

  def handle_info({:linked_project_edit, {:saved, slug}}, socket) do
    socket = put_flash(socket, :info, "Saved.")

    if slug == socket.assigns.slug,
      do: {:noreply, socket |> push_patch(to: page_path(socket, %{})) |> read()},
      else:
        {:noreply, push_navigate(socket, to: Remote.project_path(socket.assigns.instance, slug))}
  end

  def handle_info(:watch_pr_closed, socket), do: {:noreply, LinkedWork.not_watching(socket)}

  def handle_info({:watch_pr_started, watch, _renewed?}, socket),
    do: {:noreply, LinkedWork.watched(socket, watch)}

  def handle_info(:read_linked_handover, socket),
    do: {:noreply, LinkedHandover.read_again(socket)}

  def handle_info(:read_linked_backfill, socket),
    do: {:noreply, LinkedBackfill.read_again(socket)}

  def handle_info({:linked_backfill_toast, id}, socket),
    do: {:noreply, LinkedBackfill.toast_expired(socket, id)}

  def handle_info({:read_linked_worktrees, _name, kind}, socket),
    do: {:noreply, LinkedWorktrees.read_again(socket, kind)}

  def handle_info({:linked_decision, said}, socket) do
    send_update(OnticWeb.MemoryLive.Linked, id: "linked-memory", said: said)
    {:noreply, socket |> assign(decide?: false) |> read_tab()}
  end

  def handle_info(:linked_fact_changed, socket) do
    send_update(OnticWeb.MemoryLive.Linked, id: "linked-memory", said: nil)
    {:noreply, read_tab(socket)}
  end

  def handle_info(:read_linked_project, socket),
    do: {:noreply, socket |> assign(read_soon?: false) |> read()}

  def handle_info(_message, socket), do: {:noreply, socket}

  # One at a time. A second tap does nothing.
  defp archive(%{assigns: %{archiving?: false} = assigns} = socket, archive?) do
    %{instance: instance, slug: slug} = assigns

    socket
    |> assign(archiving?: true)
    |> start_async(:linked_archive, fn ->
      {archive?, LinkedProjectEdit.archive(instance, slug, archive?)}
    end)
  end

  defp archive(socket, _archive?), do: socket

  # This page on the tab that is open.
  defp page_path(%{assigns: %{instance: instance, slug: slug, tab: tab}}, query) do
    query = if tab == "overview", do: query, else: Map.put(query, :tab, tab)
    base = Remote.project_path(instance, slug)
    if query == %{}, do: base, else: base <> "?" <> URI.encode_query(query)
  end

  @doc "Why no thread started on `instance`, in one sentence."
  def not_started({:refused, text}, _instance), do: text

  def not_started(:updating, instance),
    do: "Update Ontic on #{instance} to start threads there."

  def not_started(:timeout, instance), do: "#{instance} did not answer in time."

  def not_started(_reason, instance),
    do: Reach.why(instance, "#{instance} is offline. Check its connection.")

  ## The page

  def page_body(assigns) do
    {active, ended} = assigns.workers
    project = assigns.project || %{}
    own? = assigns.project != nil and project["shared"] != true
    # One that its machine shares as a whole has its facts here, and no setting of it.
    whole? = assigns.project != nil and LinkedProjects.whole?(project)
    tabs = tabs(assigns.instance, assigns.slug, assigns.project)

    assigns =
      assign(assigns,
        tab: if(List.keymember?(tabs, assigns.tab, 0), do: assigns.tab, else: "overview"),
        active: active,
        ended: if(assigns.show_ended, do: ended, else: Enum.take(ended, @ended_shown)),
        more: length(ended) - @ended_shown,
        tabs: tabs,
        own?: own?,
        whole?: whole?,
        archived?: project["archived"] == true,
        nothing?:
          assigns.project == nil and assigns.linked_threads == [] and assigns.workers == {[], []}
      )

    ~H"""
    <.page width={:work}>
      <.page_head crumbs={@crumbs} title={@name}>
        <:description>
          <span
            :if={is_binary(@project["description"])}
            id="remote-project-description"
            class="mb-1.5 block text-pretty wrap-anywhere text-ink-2"
          >
            {@project["description"]}
          </span>
          <span id="remote-project" class="flex flex-wrap items-center gap-2">
            <.instance_tag id="remote-project-instance" name={@instance} />
            <span :if={about = about(@project, @domain, @lead)}>{about}</span>
            <.lamp :if={@archived?} id="remote-project-archived" kind="quiet" variant={:text}>
              Archived
            </.lamp>
          </span>
        </:description>
        <:actions>
          <.button
            :if={@start?}
            id="remote-new-thread"
            phx-click="remote-new-thread"
            disabled={@starting?}
          >
            <.icon name="hero-plus-mini" class="size-4" /> New thread
          </.button>
          <.button
            :if={@lead}
            intent={:primary}
            id="remote-open-lead"
            navigate={@lead.path}
            class="max-w-full whitespace-normal! wrap-anywhere max-desk:min-w-0 max-desk:flex-1"
          >
            <.icon name="hero-chat-bubble-left-right-mini" class="size-4 shrink-0" />
            Chat with {@lead.name}
          </.button>
          <.button
            :if={@archived? and @own?}
            id="remote-head-restore"
            type="button"
            intent={:recovery}
            phx-click="remote-restore"
            disabled={@archiving?}
          >
            Restore
          </.button>
          <div :if={@project} class="flex items-center gap-0.5 max-desk:ml-auto">
            <.icon_button
              :if={!@archived?}
              id="remote-head-pin"
              icon={Ontic.Icons.of(if(@pinned?, do: :unpin, else: :pin), :mini)}
              label={if @pinned?, do: "Unpin from sidebar", else: "Pin to sidebar"}
              title={if @pinned?, do: "Unpin from sidebar", else: "Pin to sidebar"}
              phx-click="remote-pin"
              phx-value-pin={to_string(!@pinned?)}
            />
            <.menu id="remote-project-more" label="Project actions">
              <:trigger icon="hero-ellipsis-horizontal" label="More actions" />
              <:item
                :if={@own?}
                id="remote-edit-project"
                icon="hero-pencil-mini"
                on_pick="remote-edit"
              >
                Edit project
              </:item>
              <:item
                :if={@own?}
                id="remote-menu-upload"
                icon="hero-arrow-up-tray-mini"
                for={@uploads.transcript.ref}
              >
                Upload files
              </:item>
              <:item id="remote-menu-reload" icon="hero-arrow-path-mini" on_pick="remote-reload">
                Reload project
              </:item>
              <:item
                :if={@own? and !@archived?}
                id="remote-menu-archive"
                icon="hero-archive-box-mini"
                on_pick="remote-archive"
              >
                Archive project
              </:item>
              <:item
                :if={@own? and @archived?}
                id="remote-menu-restore"
                icon="hero-arrow-uturn-left-mini"
                on_pick="remote-restore"
              >
                Restore project
              </:item>
            </.menu>
          </div>
        </:actions>
      </.page_head>
      <form
        :if={@own?}
        id="upload-form"
        phx-change="validate-upload"
        phx-submit="validate-upload"
        class="sr-only"
      >
        <.live_file_input upload={@uploads.transcript} />
      </form>
      <.upload_list upload={@uploads.transcript} to={@instance} />
      <.live_component
        :if={@edit? and @own?}
        module={LinkedProjectSheet}
        id="linked-project-edit"
        instance={@instance}
        slug={@slug}
        name={@name}
      />
      <p
        :if={@read == :loading and @nothing?}
        id="remote-project-loading"
        class="text-body-sm text-graphite"
      >
        <.spinner size="sm" /> Asking {@instance} for this project.
      </p>
      <p :if={@read == {:error, :not_found}} id="remote-project-missing" class="text-body-sm text-ink">
        {@instance} has no project {@slug} that this machine may see.
      </p>
      <.peer_unreachable
        :if={match?({:error, reason} when reason != :not_found, @read)}
        id="remote-project-offline"
        instance={@instance}
        what={@name}
        retry="remote-retry"
      />
      <Tabs.strip :if={!@nothing?} tabs={@tabs} tab={@tab} />
      <.project_threads
        :if={@tab == "overview" and @review == nil}
        rows={thread_rows([], %{}, @linked_threads, nil)}
        archived={@archived}
        show_archived={@show_archived}
        show_all={@show_all_threads}
        lead={@lead}
        instance={@instance}
      />
      <.empty_state
        :if={@tab == "overview" and @review == nil and @linked_threads == [] and !@nothing?}
        id="remote-project-no-threads"
        icon="hero-chat-bubble-left-right"
      >
        No open threads in this project on {@instance}{if @lead, do: " beside its PM's"}.
      </.empty_state>
      <LinkedAutonomy.card
        :if={@own? and @tab == "overview" and @review == nil}
        autonomy={@autonomy}
        domain={@domain}
        instance={@instance}
      />
      <LinkedTruth.tab
        :if={@tab == "truth"}
        truth={@truth}
        instance={@instance}
        slug={@slug}
        name={@name}
        glyphs={@glyphs}
        open={@fact}
      />
      <.facts
        :if={@whole? and (@tab == "overview" or (@tab == "truth" and @truth.date == nil))}
        kind={if @tab == "truth", do: "decisions", else: "facts"}
        list={if @tab == "truth", do: @truth.list, else: @review}
        clear={page_path(%{assigns | review: nil}, "overview", @truth)}
        decides?={LinkedTruth.decides?(@truth)}
        q={@facts_q}
        instance={@instance}
        slug={@slug}
        glyphs={@glyphs}
      />
      <Truth.impact
        :if={@tab == "truth" and @truth.date == nil and LinkedTruth.decides?(@truth)}
        revisions={LinkedTruth.revisions(@truth)}
        impact={@truth.impact}
      />
      <.live_component
        :if={@decide? and @whole?}
        module={OnticWeb.ProjectLive.LinkedDecision}
        id="linked-decide"
        instance={@instance}
        slug={@slug}
        name={@name}
      />
      <LinkedSources.list
        :if={@whole? and @tab == "overview" and @review == nil}
        sources={@sources}
      />
      <LinkedAccounts.tab
        :if={@tab == "accounts"}
        accounts={@accounts}
        instance={@instance}
        slug={@slug}
      />
      <LinkedHandover.tab
        :if={@tab == "handover"}
        handover={@handover}
        backfill={@backfill}
        instance={@instance}
        name={@name}
        slug={@slug}
        lead={@lead}
      />
      <LinkedBackfill.tab
        :if={@tab == "backfill"}
        backfill={@backfill}
        target={@handover.step}
        instance={@instance}
        name={@name}
        slug={@slug}
        lead={@lead}
      />
      <LinkedTimeline.tab
        :if={@tab == "timeline"}
        timeline={@timeline}
        instance={@instance}
        there={&page_path(assigns, "timeline", @truth, &1)}
      />
      <LinkedWorktrees.tab
        :if={@tab == "worktrees"}
        worktrees={@worktrees}
        instance={@instance}
        slug={@slug}
        lead={@lead}
      />
      <LinkedBoard.tab :if={@tab == "tickets"} board={@board} instance={@instance} work={@work} />
      <section
        :if={@tab == "work" and !@nothing?}
        id="remote-project-workers"
        aria-labelledby="remote-project-workers-h"
        class="grid min-w-0 grid-cols-1 gap-2"
      >
        <h2 id="remote-project-workers-h" class="px-1 text-meta font-semibold text-graphite">
          Workers
        </h2>
        <.empty_state :if={@workers == {[], []}} id="remote-project-no-workers" icon="hero-cpu-chip">
          No workers in this project on {@instance} yet.
        </.empty_state>
        <.row_menus id="remote-project-worker-menus" rows="[id^=worker-][data-instance]">
          <.remote_worker_object :for={worker <- @active ++ @ended} worker={worker} menu />
        </.row_menus>
        <WorkerMenu.worker_menu :if={@ctx} ctx={@ctx} />
        <.button
          :if={@more > 0}
          id="remote-project-workers-more"
          type="button"
          intent={:tertiary}
          size="sm"
          phx-click="show_ended_workers"
          aria-expanded={to_string(@show_ended)}
          aria-controls="remote-project-workers"
          class="justify-self-start"
        >
          {if @show_ended, do: "Show fewer", else: "Show #{@more} more"}
        </.button>
      </section>
      <LinkedWork.tab
        :if={@tab == "work" and @whole?}
        work={@work}
        instance={@instance}
        slug={@slug}
        name={@name}
        repo={@repo}
        lead={@lead}
      />
      <.live_component
        :if={@fact && @whole?}
        module={RemoteFact}
        id="linked-fact"
        ref={@fact}
        instance={@instance}
        project={@slug}
        close={page_path(assigns, @tab, @truth)}
      />
    </.page>
    """
  end

  attr :kind, :string, required: true
  attr :list, :string, required: true, doc: "which of them, or nil for all"
  attr :clear, :string, required: true, doc: "the page with all of them"
  attr :decides?, :boolean, required: true, doc: "whether that machine takes a decision from here"
  attr :q, :string, required: true
  attr :instance, :string, required: true
  attr :slug, :string, required: true
  attr :glyphs, :map, required: true

  defp facts(assigns) do
    ~H"""
    <section id="linked-facts" aria-labelledby="linked-facts-h" class="my-4 grid min-w-0 gap-3">
      <div class="flex flex-wrap items-center gap-3">
        <h2 id="linked-facts-h" class="mr-auto px-2 text-meta font-semibold text-graphite">
          {title(@kind, @list)}
        </h2>
        <Truth.filter :if={@kind == "decisions"} value={@list} />
        <.button
          :if={@kind == "decisions" and @decides?}
          id="linked-add-decision"
          intent={:secondary}
          size="sm"
          phx-click="open-decide"
        >
          <.icon name="hero-plus-mini" class="size-4" /> Add decision
        </.button>
        <.button
          :if={@kind == "facts" && @list}
          id="linked-facts-all"
          patch={@clear}
          intent={:tertiary}
          size="sm"
        >
          Back to Overview
        </.button>
        <form
          id="linked-facts-search"
          phx-change="linked-facts-search"
          phx-submit="linked-facts-search"
        >
          <.input
            type="search"
            name="q"
            id="linked-facts-q"
            value={@q}
            aria-label={"Search " <> @kind}
            placeholder={"Search " <> @kind}
            phx-debounce="300"
            autocomplete="off"
          />
        </form>
      </div>
      <.live_component
        module={OnticWeb.MemoryLive.Linked}
        id="linked-memory"
        machine={@instance}
        project={@slug}
        tab={@kind}
        q={@q}
        glyphs={@glyphs}
        list={if @list != "current", do: @list}
      />
      <p
        :if={@kind == "decisions" and !@decides?}
        id="linked-decisions-there"
        class="px-2 text-meta text-graphite"
      >
        New decisions and the check of what a change affects are on {@instance}.
      </p>
    </section>
    """
  end

  defp title("decisions", "attention"), do: "Needs attention"
  defp title("decisions", "history"), do: "Decision history"
  defp title("decisions", _current), do: "Current decisions"
  defp title(_facts, "unreviewed"), do: "Unreviewed facts"
  defp title(_facts, "conflict"), do: "Facts in conflict"
  defp title(_facts, "changed"), do: "Facts an agent changed"
  defp title(_facts, "gone"), do: "Facts with a missing source"
  defp title(_facts, nil), do: "Facts"

  defp page_path(%{instance: instance, slug: slug, review: review}, tab, truth, ref \\ nil) do
    review = if tab == "overview", do: review
    LinkedTruth.path(instance, slug, tab, truth, fact: ref, review: review)
  end

  @doc "The tabs of a project of `instance`, which its `project` as last read says, or nil before that."
  @spec tabs(String.t(), String.t(), map() | nil) :: [tuple()]
  def tabs(instance, slug, read) do
    base = Remote.project_path(instance, slug)
    project = read || %{}
    own? = read != nil and project["shared"] != true
    whole? = read != nil and LinkedProjects.whole?(project)
    # A project without a handover has no Handover tab anywhere.
    handover? = project["handover"] == true

    shown? = %{
      # An older Ontic does not say which boards the project has, so it gets no Board tab.
      # A project that is only shared with this machine shows none here, unless it is as a whole.
      "tickets" => is_list(project["boards"]) and LinkedProjects.whole?(project),
      "truth" => whole?,
      "timeline" => whole?,
      "handover" => handover?,
      # An older Ontic sends no backfill, and one with a handover has it on that tab.
      "backfill" => own? and not handover? and OnticWeb.LinkedBackfill.sends?(instance),
      "worktrees" => own?,
      "accounts" => own?
    }

    board = if framed = board_path(instance, slug), do: {:page, framed}
    backfill = if framed = backfill_path(instance, slug), do: {:page, framed}

    [
      {"overview", "Overview", "hero-squares-2x2-mini", base},
      {"work", "Work", "hero-cpu-chip-mini", base <> "?tab=work"},
      {"tickets", "Board", "hero-rectangle-stack-mini", board || base <> "?tab=tickets"},
      {"truth", "Decisions", "hero-map-mini", base <> "?tab=truth"},
      {"timeline", "Timeline", Ontic.Icons.of(:time, :mini), base <> "?tab=timeline"},
      {"worktrees", "Worktrees", "hero-share-mini", base <> "?tab=worktrees"},
      {"accounts", "Accounts", "hero-user-group-mini", base <> "?tab=accounts"},
      {"backfill", "Backfill", "hero-arrow-down-tray-mini", backfill || base <> "?tab=backfill"},
      {"handover", "Handover", "hero-arrows-right-left-mini", base <> "?tab=handover"}
    ]
    |> Enum.filter(fn {tab, _label, _icon, _path} -> Map.get(shown?, tab, true) end)
  end

  # As a project here reads: "Work unit. PM: Harbour PM."
  defp about(%{"kind" => kind}, domain, lead)
       when kind in ~w(unit initiative program) and domain != nil,
       do: "#{domain_label(domain)} #{kind}#{if lead, do: ". PM: #{lead.name}"}."

  defp about(_unknown, _domain, _lead), do: nil
end
