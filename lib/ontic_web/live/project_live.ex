defmodule OnticWeb.ProjectLive do
  @moduledoc """
  The project pages (ontic.web.project): the list at /projects, the form at
  /projects/new and /projects/:slug/edit, and the project at /projects/:slug.

  A project on another of the owner's machines stands at
  /instances/:instance/projects/:slug (`OnticWeb.ProjectLive.Linked`). The list at /projects names
  the projects other machines' workers run in, under On other machines.

  A project page has Overview, Board, Truth, Timeline, Worktrees, Accounts
  (`OnticWeb.ProjectLive.People`) and, for projects with handover,
  Handover, chosen by ?tab=.
  Overview shows the stats row, whose counts open ?review= filters, then
  the sections of the project's facts and its sources; ?review= and
  ?source= list a filter instead, and the unreviewed filter offers Confirm
  these N. ?fact= opens the fact panel, inline on the desktop and as a sheet
  on the phone, with Confirm, Correct and Override, each with an Undo toast.
  Upload takes any file. The page subscribes to its project's topic, so
  a fact change committed anywhere re-renders it (ontic.web.project.req.live_updates).

  Every write goes through Ontic.Projects, Ontic.Ontology, Ontic.Handover,
  Ontic.Archive and Ontic.Uploads as the owner.

  The list's Domain filter starts at the domain focus
  (`OnticWeb.DomainFocus`) and moves with it, so under Work it reads Work
  with Clear filters beside it; a pick on the page still shows the other
  domain. A project page opens from its link under any focus.
  """
  use OnticWeb, :live_view
  require Logger
  import Ecto.Query, only: [from: 2]

  import OnticWeb.ProjectComponents
  import OnticWeb.FactComponents

  import OnticWeb.ShellComponents,
    only: [badge: 1, lamp: 1, not_listed: 1, page: 1, page_head: 1]

  alias Ontic.{
    Agents,
    Archive,
    Attention,
    Autonomy,
    Context,
    Files,
    Handover,
    Holds,
    Ledger,
    Ontology,
    Bw,
    Projects,
    Repos,
    Stamp,
    Threads,
    Uploads
  }

  alias Ontic.Bw.{Boards, Workbench}
  alias Ontic.Fleet.{FactSync, Remote}
  alias Ontic.Projects.{Lead, LeadPin, Project}
  alias Ontic.Ontology.Resolver
  alias Ontic.Repos.Domain

  alias Ontic.Workers.{Commitment, Tickets}
  alias OnticWeb.{FactComponents, Glyphs}
  alias OnticWeb.Components.FactAuthorSheet

  alias OnticWeb.ProjectLive.{
    AskThere,
    Facts,
    FactsLine,
    Form,
    Leading,
    Linked,
    Machines,
    SetUp,
    Tabs,
    Truth
  }

  alias OnticWeb.ProjectLive.Backfill, as: BackfillTab
  alias OnticWeb.ProjectLive.Handover, as: HandoverTab
  alias OnticWeb.ThreadLive.Thread, as: ThreadView

  @toast_ms 30_000
  @refresh_ms 150
  @repo_cap 15
  @timeline_page_size 40
  @work_pr_limit 25
  @fact_tables ~w(facts fact_derivations fact_sources sources conflicts nodes projects pending_items project_boards)
  @handover_tables ~w(backfill_runs backfill_chunks fact_candidates source_lists archives archive_files eval_questions eval_runs eval_answers eval_rehearsal_questions eval_slides)

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    socket =
      assign(socket,
        starter: nil,
        fact_toast: nil,
        panel: nil,
        correcting: nil,
        combining: nil,
        error: nil,
        ctx: nil,
        author_sheet: nil,
        autonomy_error: nil,
        archive_toast: nil,
        peer_leads: [],
        peer_threads: [],
        linked_work: %{workers: [], pr_groups: [], machines: []},
        boards_there: [],
        set_up_places: %{},
        set_up_online: [],
        set_up_key: nil,
        set_up_draft: nil,
        set_up_ticked: [],
        set_up_waits: [],
        starting: MapSet.new(),
        lead_pins: [],
        lead_away: %{},
        lead_gone: %{},
        lead_shut: [],
        lead_busy: false,
        pm_machines: [],
        pm_on: nil,
        pm_today: nil,
        lead_chat: nil,
        led_there: nil,
        fact_standing: [],
        facts_kept: [],
        fact_awaited: FactsLine.awaited(socket)
      )

    mount_action(socket.assigns.live_action, params, socket)
  end

  defp mount_action(:index, _params, socket) do
    socket =
      assign(socket,
        q: "",
        domain: focus_domain(socket.assigns[:domain_focus]),
        all_repos?: false,
        show_archived?: false,
        repo_picker: if(Ontic.Instances.starter?(), do: to_form(%{"folder" => ""}, as: :repo)),
        folder_error: false,
        repo_sheet: nil
      )

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, "repos:catalog")
      Repos.ensure_fresh(30_000)
      {:ok, load_index(socket)}
    else
      {:ok,
       assign(socket,
         peer_projects: [],
         projects: [],
         archived_projects: [],
         shown_archived: [],
         leads: %{},
         pms: %{},
         led: %{},
         catalog: [],
         catalog_status: nil,
         shown_projects: [],
         shown_peers: [],
         repos: [],
         repo_total: 0,
         filtered?: false,
         hidden: 0,
         empty?: false
       )}
    end
  end

  defp mount_action(:new, _params, socket), do: {:ok, form(socket, nil)}

  defp mount_action(:remote, params, socket), do: Linked.mount(params, socket)

  defp mount_action(action, %{"slug" => slug}, socket) do
    case Projects.get_by_slug(slug, as: :owner) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, "No project has the short name #{slug}.")
         |> push_navigate(to: ~p"/projects")}

      project when action == :edit ->
        socket = Leading.put(socket, project)
        today = Leading.picked(project)

        {:ok,
         socket
         |> assign(
           pm_machines: Leading.machines(project, socket.assigns),
           pm_today: today,
           pm_on: today
         )
         |> form(project)}

      project ->
        socket = put_peers(socket, project)

        if connected?(socket) do
          FactsLine.subscribe()
          Phoenix.PubSub.subscribe(Ontic.PubSub, "project:#{project.id}")
          Phoenix.PubSub.subscribe(Ontic.PubSub, "bw:tickets")
          Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.PrWatcher.topic())

          {leads, logins, glyphs, labels} =
            Ontic.Repo.read_many([
              fn -> leads(project) end,
              fn -> ThreadView.picker(%ThreadView{kind: :chat, project: project}) end,
              &Facts.glyphs/0,
              &Facts.labels/0
            ])

          {:ok,
           socket
           |> assign(leads)
           |> assign(
             project: project,
             loading?: true,
             stats: %{},
             board: nil,
             board_summary: nil,
             misaligned?: false,
             pin_toast: nil,
             logins: logins,
             show_archived: false,
             show_all_threads: false,
             open_threads: [],
             archived_threads: [],
             glyphs: glyphs,
             labels: labels,
             pr_detail_id: nil,
             pr_detail_group: nil,
             project_work: nil,
             truth: nil,
             truth_links: [],
             timeline_empty?: false,
             timeline_more?: false,
             tab_error: nil
           )
           |> init_handover()
           |> stream_configure(:timeline, dom_id: & &1.id)
           |> put_private(:project_view, %{
             tab_key: nil,
             tab_token: nil,
             panel_key: nil,
             dirty?: false,
             last_own_change_id: nil
           })
           |> put_private(:project_pin_refs, nil)
           |> detach_hook(:shell, :handle_params)
           |> assign(current_path: ~p"/projects/#{project.slug}")
           |> allow_upload(
             :transcript,
             [accept: :any, max_entries: 1_000, auto_upload: true, progress: &handle_progress/3] ++
               OnticWeb.UploadWriter.opts()
           )}
        else
          {:ok,
           socket
           |> assign(
             project: project,
             loading?: true,
             stats: %{}
           )
           |> assign(leads(project))
           |> assign(board: nil, board_summary: nil, misaligned?: false, pin_toast: nil)
           |> assign(
             logins: {[], %{}},
             show_archived: false,
             show_all_threads: false,
             open_threads: [],
             archived_threads: [],
             pr_detail_id: nil,
             pr_detail_group: nil,
             project_work: nil,
             truth: nil,
             truth_links: [],
             timeline_empty?: false,
             timeline_more?: false,
             tab_error: nil
           )
           |> init_handover()
           |> stream_configure(:timeline, dom_id: & &1.id)
           |> put_private(:project_view, %{
             tab_key: nil,
             tab_token: nil,
             panel_key: nil,
             dirty?: false,
             last_own_change_id: nil
           })
           |> put_private(:project_pin_refs, nil)
           |> detach_hook(:shell, :handle_params)
           |> assign(current_path: ~p"/projects/#{project.slug}")
           |> allow_upload(
             :transcript,
             [accept: :any, max_entries: 1_000, auto_upload: true, progress: &handle_progress/3] ++
               OnticWeb.UploadWriter.opts()
           )}
        end
    end
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, %{assigns: %{live_action: :show}} = socket) do
    handover? = Handover.handover?(socket.assigns.project)
    item = params["item"]

    tab =
      case params["tab"] do
        "work" -> "work"
        "truth" -> "truth"
        "timeline" -> "timeline"
        "tickets" -> "tickets"
        "worktrees" -> "worktrees"
        "accounts" -> "accounts"
        "handover" when handover? -> "handover"
        # A project with no handover backfills on its Backfill tab, where
        # a followed sources or digest item (?tab=handover&item=) lands too.
        "backfill" when not handover? -> "backfill"
        "handover" when not handover? and is_binary(item) -> "backfill"
        _ -> "overview"
      end

    review = if params["review"] in Facts.reviews(), do: params["review"]

    source = params["source"]

    tab_key =
      case tab do
        "work" -> {"work", nil, nil, nil}
        "truth" -> {"truth", nil, nil, {params["date"], params["view"], params["q"]}}
        "timeline" -> {"timeline", nil, nil, nil}
        "tickets" -> {"tickets", nil, nil, nil}
        "worktrees" -> {"worktrees", nil, nil, nil}
        "accounts" -> {"accounts", nil, nil, nil}
        "handover" -> {"handover", nil, nil, params["item"]}
        "backfill" -> {"backfill", nil, nil, params["item"]}
        "overview" -> {"overview", review, source, false}
      end

    panel_key = {params["fact"], params["node"]}
    state = socket.private.project_view

    socket =
      assign(socket,
        tab: tab,
        review: review,
        source: source,
        fact_ref: params["fact"],
        item: params["item"],
        map_item_id: params["node"],
        handover?: handover?
      )

    socket =
      if tab == "truth",
        do:
          assign(socket,
            truth_date: params["date"],
            truth_view: params["view"],
            truth_search: if(is_binary(params["q"]), do: params["q"], else: "")
          ),
        else: socket

    socket =
      if {tab_key, panel_key} != {state.tab_key, state.panel_key},
        do: assign(socket, correcting: nil, combining: nil, ctx: nil),
        else: socket

    socket =
      cond do
        not connected?(socket) ->
          socket

        tab_key != state.tab_key ->
          socket
          |> clear_tab(tab_key)
          |> put_private(:project_view, %{
            state
            | tab_key: tab_key,
              panel_key: panel_key,
              dirty?: false
          })
          |> assign(loading?: true)
          |> load_panel()
          |> start_tab_async(tab_key)

        state.dirty? ->
          socket
          |> put_private(:project_view, %{state | panel_key: panel_key, dirty?: false})
          |> load_show(state.dirty?)

        panel_key != state.panel_key ->
          socket
          |> put_private(:project_view, %{state | panel_key: panel_key})
          |> select_rows(elem(state.panel_key, 0))
          |> load_panel()

        true ->
          socket
      end

    {:noreply, socket}
  end

  def handle_params(params, _uri, %{assigns: %{live_action: :index}} = socket) do
    key = params["repo"]

    case is_binary(key) && Enum.find(socket.assigns.projects, &(&1.repo_key == key)) do
      %Project{slug: slug} -> {:noreply, push_navigate(socket, to: ~p"/projects/#{slug}")}
      _untracked -> {:noreply, assign(socket, repo_sheet: open_repo(key), starter: nil)}
    end
  end

  def handle_params(params, _uri, %{assigns: %{live_action: :remote}} = socket),
    do: {:noreply, Linked.pick_tab(socket, params)}

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  ## Loading

  # One thread in the project `slug` of that machine. A click while it starts does nothing.
  defp start_there(socket, instance, slug, domain) do
    if instance in socket.assigns.starting do
      socket
    else
      choice = %{project: slug, domain: domain}

      socket
      |> update(:starting, &MapSet.put(&1, instance))
      |> start_async({:new_thread_there, instance}, fn ->
        Remote.create_thread(instance, :all, choice)
      end)
    end
  end

  defp load_index(socket) do
    socket = assign(socket, peer_projects: Linked.only_there(Remote.projects()))

    case list_projects() do
      {:ok, all_projects} ->
        {archived, active} = Enum.split_with(all_projects, & &1.archived_at)
        leads = all_projects |> Enum.map(& &1.lead_agent_id) |> Agents.by_ids()

        socket
        |> assign(projects: active, archived_projects: archived, leads: leads, error: nil)
        |> assign(pms: Lead.names(all_projects, leads))
        |> put_led()
        |> load_catalog()

      :error ->
        socket
        |> assign(
          projects: [],
          archived_projects: [],
          leads: %{},
          pms: %{},
          led: %{},
          error: "Could not read the projects."
        )
        |> assign(catalog: [], catalog_status: nil)
        |> assign_index_view()
    end
  end

  # The catalog is an in-memory snapshot, so reading it runs no query.
  defp load_catalog(socket) do
    socket
    |> assign(catalog: Repos.list(), catalog_status: Repos.status())
    |> assign_index_view()
  end

  # Projects holds pinned projects and every project that tracks no repo;
  # Repos holds the unpinned repo projects, then the local repos no project
  # tracks, most recently active first. Both follow the filters.
  defp assign_index_view(socket) do
    %{
      projects: projects,
      archived_projects: archived_projects,
      catalog: catalog,
      q: q,
      domain: domain
    } = socket.assigns

    needle = q |> String.trim() |> String.downcase()

    keep? = fn row_domain, texts ->
      (domain == nil or row_domain == domain) and
        (needle == "" or
           Enum.any?(texts, &(is_binary(&1) and String.contains?(String.downcase(&1), needle))))
    end

    {repo_projects, tracked} = Enum.split_with(projects, &(&1.repo_key && not &1.rail_pinned))
    keys = MapSet.new(projects ++ archived_projects, & &1.repo_key)

    untracked =
      catalog
      |> Enum.reject(&MapSet.member?(keys, &1.repo_key))
      |> Enum.sort_by(& &1.last_activity_at, {:desc, DateTime})

    repos =
      for(
        p <- repo_projects,
        keep?.(p.domain, [p.name, p.slug, p.repo_key, p.workdir]),
        do: {:project, p}
      ) ++
        for e <- untracked, keep?.(e.domain, [e.display_name, e.repo_key, e.path]), do: {:repo, e}

    focus = socket.assigns[:domain_focus] || :all
    peers = Enum.filter(socket.assigns.peer_projects, &Remote.in_focus?(&1.domain, focus))

    assign(socket,
      shown_peers: for(p <- peers, keep?.(p.domain, [p.name, p.slug, p.instance]), do: p),
      shown_projects:
        for(p <- tracked, keep?.(p.domain, [p.name, p.slug, p.repo_key, p.workdir]), do: p),
      shown_archived:
        for(
          p <- archived_projects,
          keep?.(p.domain, [p.name, p.slug, p.repo_key, p.workdir]),
          do: p
        ),
      repos: if(socket.assigns.all_repos?, do: repos, else: Enum.take(repos, @repo_cap)),
      repo_total: length(repos),
      filtered?: needle != "" or domain != nil,
      hidden: length(tracked) + length(repo_projects) + length(untracked) + length(peers),
      empty?: projects == [] and archived_projects == [] and catalog == []
    )
  end

  # The list's Domain filter under a focus: Work or Personal, else none.
  # A space focus filters by its domain, the one /projects knows.
  defp focus_domain({:space, _slug} = focus), do: focus_domain(OnticWeb.DomainFocus.wall(focus))
  defp focus_domain(focus) when focus in [:work, :personal], do: focus
  defp focus_domain(_all), do: nil

  defp open_repo(key) when is_binary(key) do
    case Repos.by_key(key) do
      nil -> nil
      entry -> Map.put(repo_facts(key), :entry, entry)
    end
  end

  defp open_repo(_key), do: nil

  @repo_facts 8

  # What the ontology already holds about the repo, read only.
  defp repo_facts(key) do
    facts =
      case Projects.repo_node(key) do
        nil ->
          []

        node ->
          for f <- Ontology.facts_for(node.id, as: :owner),
              is_nil(f.retired_at) and f.status != :replaced,
              do: f
      end

    labels = if facts == [], do: %{}, else: Facts.labels()

    %{
      facts:
        for f <- Enum.take(facts, @repo_facts) do
          %{
            ref: f.ref,
            statement:
              Facts.row_statement(
                %{
                  predicate: f.predicate,
                  subject_name: f.subject.name,
                  object_name: f.object_node && f.object_node.name,
                  value_text: f.value_text,
                  value: f.value
                },
                labels
              )
          }
        end,
      more: max(length(facts) - @repo_facts, 0)
    }
  end

  # A savepoint inside an enclosing transaction; outside one, a bare read
  # avoids two extra BEGIN/COMMIT round trips.
  defp list_projects do
    result =
      if Ontic.Repo.parallel_reads?() do
        {:ok, Projects.list(as: :owner, include_archived: true)}
      else
        Ontic.Repo.transaction(fn -> Projects.list(as: :owner, include_archived: true) end)
      end

    case result do
      {:ok, projects} -> {:ok, projects}
      {:error, _reason} -> :error
    end
  rescue
    _error -> :error
  end

  # What the linked machines have of this project, read from their last snapshots.
  defp put_peers(socket, project) do
    peers = Remote.of_project(project)

    assign(socket,
      peer_leads: peers.leads,
      peer_threads: OnticWeb.RailPeers.peer_rows(peers.threads, [], :all),
      linked_work: linked_work(project)
    )
    |> Leading.put(project)
    |> SetUp.ask(project)
    |> FactsLine.put(project)
  end

  # What runs for this project on linked machines, for the Work tab.
  defp linked_work(project) do
    places = Remote.places(project)

    %{
      machines: for({machine, _slug} <- places, uniq: true, do: machine),
      workers:
        for(
          worker <- Remote.workers(),
          {worker.instance, worker.project} in places,
          worker.state in ~w(queued starting running waiting),
          do: worker
        ),
      pr_groups: OnticWeb.PrWatchView.linked_project(places, project.repo_key)
    }
  end

  # The project page says which thread to pick when none leads yet.
  defp chat_path(project, lead) do
    case Lead.chat(project, lead) do
      nil -> ~p"/projects/#{project.slug}"
      chat -> ~p"/chat/#{chat.slug}"
    end
  end

  # Where Chat with the lead goes, which the list of threads leaves out.
  defp lead_path(chat), do: chat && "/chat/" <> chat.slug

  # The project's lead agent, the conversation that leads here, and the machine that leads it
  # instead. While there is one, nothing on the page opens the lead here as the lead.
  defp leads(project) do
    agent = project.lead_agent_id && Agents.get(project.lead_agent_id)
    there = Leading.elsewhere(project, agent)
    [lead: agent, lead_chat: if(!there, do: Lead.chat(project, agent)), led_there: there]
  end

  defp login_picked(%{"pair" => pair}) when is_binary(pair) do
    case String.split(pair, ":", parts: 2) do
      [harness, profile] -> %{harness: harness, profile: profile}
      _no_pair -> %{}
    end
  end

  defp login_picked(_params), do: %{}

  # Opens the chat of the project's lead: on the machine that leads it, else here, where a
  # project without a lead gets one.
  defp open_lead(socket, project) do
    agent = project.lead_agent_id && Agents.get(project.lead_agent_id)

    with nil <- Leading.elsewhere(project, agent),
         {:ok, lead} <- Lead.ensure(:owner, project) do
      push_navigate(socket, to: chat_path(project, lead))
    else
      %{machine: _machine} = there -> open_there(socket, project, there)
      error -> put_flash(socket, :error, repo_message(error))
    end
  end

  defp open_there(socket, project, %{machine: machine} = there) do
    %{assigns: %{lead_gone: gone}} = socket = Leading.put(socket, project)

    case Leading.there(there, Remote.of_project(project).leads) do
      %{path: path} when is_binary(path) ->
        push_navigate(socket, to: path)

      _out_of_reach when is_map_key(gone, machine) ->
        put_flash(
          socket,
          :error,
          "The PM of this project runs on #{machine}, which is offline. Nothing was made here. " <>
            "Try again once it is back, or pick Run the PM here on the project page."
        )

      _out_of_reach ->
        put_flash(socket, :error, repo_message({:error, {:led_elsewhere, machine}}))
    end
  end

  # Which rows of /projects another machine leads, with the chat there while it is in reach.
  defp put_led(%{assigns: %{projects: projects, leads: leads}} = socket) do
    led =
      for project <- projects,
          project.lead_pin || is_nil(project.lead_agent_id),
          there = Leading.elsewhere(project, leads[project.lead_agent_id]),
          into: %{},
          do: {project.id, Leading.there(there, Remote.of_project(project).leads)}

    assign(socket, led: led)
  end

  defp load_labels(socket) do
    if connected?(socket),
      do: assign(socket, glyphs: Facts.glyphs(), labels: Facts.labels()),
      else: socket
  end

  defp init_handover(socket) do
    socket
    |> assign(questions: %{}, drafts: %{}, typed: 0, downloads: [], picked: [], archive: nil)
    |> assign(
      downloads_error: nil,
      downloads_checked: false,
      downloads_pending: false,
      archive_error: nil,
      importing: false
    )
    |> HandoverTab.mount()
    |> BackfillTab.mount()
  end

  defp clear_tab(socket, {tab, review, source, _item}) do
    socket =
      case socket.private.project_view.tab_key do
        {"truth", _, _, _} ->
          socket
          |> put_private(:truth_index, %{})
          |> stream(:truth_rows, [], reset: true)
          |> assign(truth: nil, truth_links: [])

        {"timeline", _, _, _} ->
          socket
          |> stream(:timeline, [], reset: true)
          |> put_private(:timeline_entries, [])
          |> put_private(:timeline_ref_index, %{})
          |> assign(timeline_shown: 0)

        {"handover", _, _, _} when tab != "handover" ->
          socket
          |> cancel_async(:downloads)
          |> cancel_async(:bw_check)
          |> init_handover()

        {"tickets", _, _, _} when tab != "tickets" ->
          socket |> cancel_async(:bwt_sync) |> assign(starter: nil)

        {"worktrees", _, _, _} when tab != "worktrees" ->
          socket |> cancel_async(:wt_inventory) |> cancel_async(:wt_status)

        {"work", _, _, _} when tab != "work" ->
          assign(socket, pr_detail_id: nil, pr_detail_group: nil)

        {"backfill", _, _, _} when tab != "backfill" ->
          socket
          |> cancel_async(:bw_check)
          |> BackfillTab.leave()
          |> init_handover()

        {"accounts", _, _, _} when tab != "accounts" ->
          OnticWeb.ProjectLive.People.leave(socket)

        _ ->
          socket
      end

    socket
    |> put_private(:project_pin_refs, nil)
    |> assign(
      sections: [],
      section_limits: %{},
      sources: [],
      sources_total: 0,
      sources_limit: Facts.sources_limit(),
      review_rows: [],
      review_shown_ids: [],
      review_batch: nil,
      review_cursor: nil,
      review_limit: Facts.review_limit(),
      source_label: nil,
      truth: nil,
      truth_links: [],
      timeline_empty?: false,
      timeline_more?: false,
      tab_error: nil,
      reviewing?: tab == "overview" and (review != nil or source != nil)
    )
  end

  defp start_tab_async(socket, tab_key) do
    ctx = tab_load_ctx(socket)
    token = make_ref()

    socket
    |> put_private(:project_view, %{socket.private.project_view | tab_token: token})
    |> assign(tab_error: nil)
    |> start_async({:load_tab, token}, fn -> {tab_key, fetch_tab_payload(ctx)} end)
  end

  defp tab_load_ctx(socket) do
    a = socket.assigns

    %{
      project: a.project,
      lead: a.lead,
      tab: a.tab,
      reviewing?: a.reviewing?,
      review: a.review,
      source: a.source,
      fact_ref: a.fact_ref,
      glyphs: a.glyphs,
      labels: a.labels,
      truth_date: a[:truth_date],
      truth_view: a[:truth_view],
      truth_search: a[:truth_search] || "",
      section_limits: a.section_limits,
      sources_limit: a.sources_limit,
      review_limit: a.review_limit,
      timeline_shown: a[:timeline_shown] || 0
    }
  end

  defp fetch_tab_payload(
         %{tab: "overview", reviewing?: false, project: project, lead: lead} = ctx
       ) do
    {stats, projection, sources, ticket_boards, {archived_threads, open_threads}} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(project) end,
        fn -> Resolver.agreements(project) end,
        fn -> Facts.sources_page(project, nil, ctx.sources_limit) end,
        fn -> Tickets.project_boards(project) end,
        fn -> load_project_threads(project, lead) end
      ])

    attention_ids = Enum.map(projection.attention, & &1.id)

    {counts, sections} =
      Ontic.Repo.read_many([
        fn -> Facts.section_counts(project, attention_ids) end,
        fn -> Facts.overview_rows(project, ctx.section_limits, attention_ids) end
      ])

    sections = Facts.resolve_sections(sections, projection)
    facts = Enum.flat_map(sections, & &1.facts)
    by_id = Map.new(build_rows(ctx, facts), &{&1.fact.id, &1})

    board = board_state(project, ticket_boards)
    board_domain = match?(%{state: :listed}, board) && board.board.domain

    {:overview,
     %{
       stats: stats,
       ticket_boards: ticket_boards,
       board_summary: board_summary(ticket_boards),
       board: board,
       misaligned?: Projects.misaligned?(project, lead, board_domain),
       open_threads: open_threads,
       archived_threads: archived_threads,
       sections:
         for(
           section <- sections,
           do:
             Map.merge(section, %{
               facts: Enum.map(section.facts, &Map.fetch!(by_id, &1.id)),
               total:
                 if(section.id in ["decisions", "attention"],
                   do: length(section.facts),
                   else: max(length(section.facts), Map.get(counts, section.id, 0))
                 )
             })
         ),
       sources: source_rows(sources),
       sources_total: source_total(sources)
     }}
  end

  defp fetch_tab_payload(%{tab: "overview", reviewing?: true, project: project, lead: lead} = ctx) do
    %{review: review, source: source} = ctx

    {stats, source_total, src_label, {archived_threads, open_threads}} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(project) end,
        fn -> if source, do: Facts.review_total(project, review, source), else: nil end,
        fn -> source_label(source, project) end,
        fn -> load_project_threads(project, lead) end
      ])

    total = if source, do: source_total, else: Map.fetch!(stats, review)
    facts = Facts.review_page(project, review, source, nil, ctx.review_limit)
    cursor = fact_cursor(List.last(facts))

    {:review,
     %{
       stats: stats,
       source_label: src_label,
       open_threads: open_threads,
       archived_threads: archived_threads,
       fact_ids: Enum.map(facts, & &1.id),
       review_rows: build_rows(ctx, facts),
       review_total: max(total, length(facts)),
       review_cursor: cursor,
       review_more?: total > length(facts)
     }}
  end

  defp fetch_tab_payload(%{tab: "work", project: project, lead: lead}) do
    {stats, work} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(project) end,
        fn ->
          OnticWeb.ThreadGuard.project_work(project, lead,
            limit: @work_pr_limit,
            include_details: false
          )
        end
      ])

    {:work, %{stats: stats, project_work: work}}
  end

  defp fetch_tab_payload(%{tab: "truth"} = ctx) do
    as_of =
      case Date.from_iso8601((is_binary(ctx.truth_date) && ctx.truth_date) || "") do
        {:ok, day} -> DateTime.new!(day, ~T[23:59:59.999999], "Etc/UTC")
        _ -> nil
      end

    {stats, truth, decisions, neighbors} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(ctx.project) end,
        fn ->
          Truth.load(ctx.project, ctx.truth_date, ctx.truth_view == "changes", ctx.labels)
        end,
        fn -> Truth.decisions(ctx.project, ctx.truth_view, ctx.truth_search, ctx.labels) end,
        fn ->
          Ontology.neighbors(ctx.project.node_id, as: {:agent, ctx.project.domain}, as_of: as_of)
        end
      ])

    truth =
      Map.merge(truth, if(truth.at, do: Map.drop(decisions, [:rows, :empty?]), else: decisions))

    links = Enum.map(neighbors, &map_link(&1, ctx))

    rows =
      for {fact, change} <- truth.rows do
        %{
          fact:
            Map.take(
              fact,
              ~w(ref review status agent_changed source_gone retired_at needs_review)a
            ),
          statement: Facts.decision_statement(fact, ctx.labels),
          glyph: Map.get(ctx.glyphs, Facts.item(fact, ctx.project).kind_key, :note),
          sub: change || Stamp.stamp(fact.inserted_at),
          href: href(ctx, %{"fact" => fact.ref})
        }
      end

    {:truth, %{stats: stats, truth: Map.delete(truth, :rows), truth_links: links, rows: rows}}
  end

  defp fetch_tab_payload(%{tab: "handover", project: project}) do
    {stats, questions, archive} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(project) end,
        fn -> Handover.questions(project) end,
        fn -> Archive.for_project(project) end
      ])

    {:handover, %{stats: stats, questions: questions, archive: archive}}
  end

  defp fetch_tab_payload(%{tab: "timeline", project: project, labels: labels} = ctx) do
    count = max(ctx.timeline_shown, @timeline_page_size)
    limit = 2 * max(count, @timeline_page_size)

    {stats, first_page} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(project) end,
        fn -> Ontology.Timeline.page(project, limit: limit) end
      ])

    rows = Enum.map(first_page.entries, &timeline_row(&1, labels))

    marks =
      for %{kind: kind, id: id} <- rows, kind in [:month, :visit], into: MapSet.new(), do: id

    {:timeline,
     %{
       stats: stats,
       count: count,
       rows: rows,
       read: %{
         before: first_page.before,
         visit: first_page.visit,
         held: first_page.held,
         marks: marks
       }
     }}
  end

  defp fetch_tab_payload(%{tab: tab, project: project}) do
    {:delegate, tab, %{stats: Facts.stats(project)}}
  end

  defp load_project_threads(%Project{} = project, %{} = _lead) do
    project
    |> Threads.list_for_project(archived: :all)
    |> Enum.split_with(& &1.archived_at)
  end

  defp load_project_threads(_project, _lead), do: {[], []}

  defp apply_tab_payload(socket, {:overview, data}) do
    assign(socket,
      loading?: false,
      stats: data.stats,
      ticket_boards: data.ticket_boards,
      board_summary: data.board_summary,
      board: data.board,
      misaligned?: data.misaligned?,
      open_threads: data.open_threads,
      archived_threads: data.archived_threads,
      sections: data.sections,
      sources: data.sources,
      sources_total: data.sources_total
    )
  end

  defp apply_tab_payload(socket, {:review, data}) do
    socket
    |> assign(
      loading?: false,
      stats: data.stats,
      source_label: data.source_label,
      open_threads: data.open_threads,
      archived_threads: data.archived_threads
    )
    |> assign_review_batch(data.fact_ids)
    |> assign(
      review_rows: data.review_rows,
      review_total: data.review_total,
      review_cursor: data.review_cursor,
      review_more?: data.review_more?
    )
  end

  defp apply_tab_payload(socket, {:work, data}) do
    assign(socket, loading?: false, stats: data.stats, project_work: data.project_work)
  end

  defp apply_tab_payload(socket, {:truth, data}) do
    socket
    |> put_private(:truth_index, Map.new(data.rows, &{&1.fact.ref, &1}))
    |> assign(
      loading?: false,
      stats: data.stats,
      truth: data.truth,
      truth_links: data.truth_links
    )
    |> stream(:truth_rows, data.rows, reset: true, dom_id: &"fact-row-#{&1.fact.ref}")
  end

  defp apply_tab_payload(socket, {:handover, data}) do
    socket
    |> assign(
      loading?: false,
      stats: data.stats,
      questions: data.questions,
      archive: data.archive
    )
    |> assign(typed: typed(data.questions, socket.assigns.drafts))
    |> check_downloads()
    |> HandoverTab.load(socket.assigns.item)
  end

  defp apply_tab_payload(socket, {:timeline, data}) do
    socket
    |> assign(loading?: false, stats: data.stats)
    |> put_private(:timeline_ref_index, %{})
    |> put_private(:timeline_entries, data.rows)
    |> put_private(:timeline_read, data.read)
    |> flush_timeline_page(data.count, true)
  end

  defp apply_tab_payload(socket, {:delegate, _tab, data}) do
    socket
    |> assign(loading?: false, stats: data.stats)
    |> load_tab(:reload)
  end

  defp load_show(socket, mode \\ :reload) do
    socket
    |> put_private(:project_pin_refs, nil)
    |> assign(loading?: false)
    |> load_tab_with_stats(mode)
    |> load_panel()
  end

  defp load_tab_with_stats(
         %{assigns: %{tab: "overview", reviewing?: false, project: project, lead: lead}} = socket,
         _mode
       ) do
    {stats, projection, sources, ticket_boards, {archived_threads, open_threads}} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(project) end,
        fn -> Resolver.agreements(project) end,
        fn -> Facts.sources_page(project, nil, socket.assigns.sources_limit) end,
        fn -> Tickets.project_boards(project) end,
        fn -> load_project_threads(project, lead) end
      ])

    attention_ids = Enum.map(projection.attention, & &1.id)

    {counts, sections} =
      Ontic.Repo.read_many([
        fn -> Facts.section_counts(project, attention_ids) end,
        fn -> Facts.overview_rows(project, socket.assigns.section_limits, attention_ids) end
      ])

    sections = Facts.resolve_sections(sections, projection)
    facts = Enum.flat_map(sections, & &1.facts)
    by_id = Map.new(rows(socket, facts), &{&1.fact.id, &1})

    board = board_state(project, ticket_boards)
    board_domain = match?(%{state: :listed}, board) && board.board.domain

    assign(socket,
      stats: stats,
      ticket_boards: ticket_boards,
      board_summary: board_summary(ticket_boards),
      board: board,
      misaligned?: Projects.misaligned?(project, lead, board_domain),
      open_threads: open_threads,
      archived_threads: archived_threads,
      sections:
        for(
          section <- sections,
          do:
            Map.merge(section, %{
              facts: Enum.map(section.facts, &Map.fetch!(by_id, &1.id)),
              total:
                if(section.id in ["decisions", "attention"],
                  do: length(section.facts),
                  else: max(length(section.facts), Map.get(counts, section.id, 0))
                )
            })
        ),
      sources: source_rows(sources),
      sources_total: source_total(sources)
    )
  end

  defp load_tab_with_stats(
         %{assigns: %{tab: "work", project: project, lead: lead}} = socket,
         _mode
       ) do
    {stats, work} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(project) end,
        fn ->
          OnticWeb.ThreadGuard.project_work(project, lead,
            limit: @work_pr_limit,
            include_details: false
          )
        end
      ])

    pr_detail_group =
      if id = socket.assigns[:pr_detail_id] do
        OnticWeb.PrWatchView.load_detail(id) || find_project_pr_group(work, id)
      end

    assign(socket, stats: stats, project_work: work, pr_detail_group: pr_detail_group)
  end

  defp load_tab_with_stats(%{assigns: %{tab: "truth"} = a} = socket, _mode) do
    as_of =
      case Date.from_iso8601((is_binary(a.truth_date) && a.truth_date) || "") do
        {:ok, day} -> DateTime.new!(day, ~T[23:59:59.999999], "Etc/UTC")
        _ -> nil
      end

    {stats, truth, decisions, neighbors} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(a.project) end,
        fn -> Truth.load(a.project, a.truth_date, a.truth_view == "changes", a.labels) end,
        fn -> Truth.decisions(a.project, a.truth_view, a.truth_search, a.labels) end,
        fn ->
          Ontology.neighbors(a.project.node_id, as: {:agent, a.project.domain}, as_of: as_of)
        end
      ])

    truth =
      Map.merge(truth, if(truth.at, do: Map.drop(decisions, [:rows, :empty?]), else: decisions))

    links = Enum.map(neighbors, &map_link(&1, a))

    rows =
      for {fact, change} <- truth.rows do
        %{
          fact:
            Map.take(
              fact,
              ~w(ref review status agent_changed source_gone retired_at needs_review)a
            ),
          statement: Facts.decision_statement(fact, a.labels),
          glyph: Map.get(a.glyphs, Facts.item(fact, a.project).kind_key, :note),
          sub: change || Stamp.stamp(fact.inserted_at),
          href: href(a, %{"fact" => fact.ref})
        }
      end

    socket
    |> put_private(:truth_index, Map.new(rows, &{&1.fact.ref, &1}))
    |> assign(stats: stats, truth: Map.delete(truth, :rows), truth_links: links)
    |> stream(:truth_rows, rows, reset: true, dom_id: &"fact-row-#{&1.fact.ref}")
  end

  # Keep drafts intact when a committed change refreshes the Handover tab.
  defp load_tab_with_stats(%{assigns: %{tab: "handover", project: project}} = socket, _mode) do
    {stats, questions, archive} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(project) end,
        fn -> Handover.questions(project) end,
        fn -> Archive.for_project(project) end
      ])

    socket
    |> assign(stats: stats, questions: questions, archive: archive)
    |> assign(typed: typed(questions, socket.assigns.drafts))
    |> check_downloads()
    |> HandoverTab.load(socket.assigns.item)
  end

  defp load_tab_with_stats(%{assigns: %{tab: "overview", reviewing?: true} = a} = socket, mode) do
    %{project: project, review: review, source: source} = a

    {stats, source_total, src_label} =
      Ontic.Repo.read_many([
        fn -> Facts.stats(project) end,
        fn -> if source, do: Facts.review_total(project, review, source), else: nil end,
        fn ->
          if is_nil(a.source_label) and not is_nil(source),
            do: source_label(source, project),
            else: a.source_label
        end
      ])

    total = if source, do: source_total, else: Map.fetch!(stats, review)

    {facts, cursor} =
      cond do
        mode == :keep_review and review == "unreviewed" ->
          %{review_shown_ids: ids, review_cursor: cursor} = socket.assigns
          facts = if ids == [], do: [], else: Facts.review_shown(project, review, source, ids)
          {facts, cursor}

        mode == :after_bulk_confirm and total == 0 ->
          {[], nil}

        true ->
          facts = Facts.review_page(project, review, source, nil, socket.assigns.review_limit)
          {facts, fact_cursor(List.last(facts))}
      end

    socket
    |> assign(stats: stats, source_label: src_label)
    |> assign_review_batch(Enum.map(facts, & &1.id))
    |> assign(
      review_rows: rows(socket, facts),
      review_total: max(total, length(facts)),
      review_cursor: cursor,
      review_more?: total > length(facts)
    )
  end

  defp load_tab_with_stats(socket, mode) do
    socket
    |> assign(stats: Facts.stats(socket.assigns.project))
    |> load_tab(mode)
  end

  defp load_tab(%{assigns: %{tab: "backfill"}} = socket, _mode),
    do: BackfillTab.load(socket, socket.assigns.item)

  defp load_tab(%{assigns: %{tab: "worktrees"}} = socket, _mode),
    do: OnticWeb.ProjectLive.Worktrees.load(socket)

  defp load_tab(%{assigns: %{tab: "tickets"}} = socket, _mode),
    do: socket |> OnticWeb.ProjectLive.Tickets.load() |> OnticWeb.ProjectLive.BoardsThere.load()

  defp load_tab(%{assigns: %{tab: "accounts"}} = socket, _mode),
    do: OnticWeb.ProjectLive.People.load(socket)

  # A reload reads again as many changes as were shown, from the newest.
  defp load_tab(%{assigns: %{tab: "timeline"}} = socket, _mode) do
    socket
    |> put_private(:timeline_ref_index, %{})
    |> append_timeline(max(socket.assigns[:timeline_shown] || 0, @timeline_page_size), true)
  end

  # The bw board in the project's working folder: on the list, or one the
  # repo catalog found there that Add board can add.
  defp board_state(%Project{workdir: "/" <> _ = workdir}, ticket_boards) do
    path = Path.expand(workdir)

    case Enum.find(ticket_boards, &(&1.path == path)) do
      %{} = board ->
        %{state: :listed, board: board}

      nil ->
        case Repos.by_path(path) do
          %{has_bw_board?: true, path: ^path} -> %{state: :unlisted}
          _none -> nil
        end
    end
  end

  defp board_state(_project, _ticket_boards), do: nil

  defp board_summary([]), do: nil
  defp board_summary(boards), do: Workbench.summary(Workbench.snapshot(boards))

  defp assign_review_batch(%{assigns: %{review_shown_ids: ids}} = socket, ids), do: socket

  defp assign_review_batch(socket, ids) do
    assign(socket,
      review_shown_ids: ids,
      review_batch: Integer.to_string(System.unique_integer([:positive, :monotonic]))
    )
  end

  defp timeline_row(%{fact: fact} = entry, labels) do
    statement =
      fact
      |> Map.merge(%{
        subject_name: fact.subject.name,
        object_name: fact.object_node && fact.object_node.name
      })
      |> Facts.row_statement(labels)

    entry
    |> Map.take([:kind, :at, :action, :actor, :actor_name])
    |> Map.merge(%{
      id: timeline_id(entry),
      ref: fact.ref,
      statement: statement,
      marks: FactComponents.marks(fact)
    })
  end

  defp timeline_row(entry, _labels), do: Map.put(entry, :id, timeline_id(entry))

  defp timeline_id(%{kind: :month, at: date}), do: "tl-m-#{date.year}-#{date.month}"
  defp timeline_id(%{kind: :visit}), do: "tl-visit"

  defp timeline_id(%{kind: kind, change_id: change_id, fact: fact}) do
    prefix = if kind == :decision, do: "tl-d", else: "tl-c"
    "#{prefix}-#{change_id}-#{fact.ref}"
  end

  # Shows the next `count` entries from memory (ontic.web.project.req.timeline),
  # reading older ledger changes only when fewer are left, two pages at a
  # time (ontic.ontology.req.timeline_pages), so most clicks read nothing.
  defp append_timeline(socket, count, reset?) do
    socket =
      if reset?,
        do:
          socket
          |> put_private(:timeline_entries, [])
          |> put_private(:timeline_read, %{
            before: :newest,
            visit: nil,
            held: [],
            marks: MapSet.new()
          }),
        else: socket

    socket
    |> read_timeline(count)
    |> flush_timeline_page(count, reset?)
  end

  defp flush_timeline_page(socket, count, reset?) do
    {page, remaining} = Enum.split(socket.private.timeline_entries, count)
    shown = if reset?, do: 0, else: socket.assigns.timeline_shown

    index =
      Enum.reduce(page, socket.private.timeline_ref_index, fn
        %{ref: ref} = entry, index -> Map.update(index, ref, [entry], &[entry | &1])
        _entry, index -> index
      end)

    socket
    |> put_private(:timeline_entries, remaining)
    |> put_private(:timeline_ref_index, index)
    |> assign(
      timeline_more?: remaining != [] or socket.private.timeline_read.before != nil,
      timeline_shown: shown + length(page)
    )
    |> then(&if(reset?, do: assign(&1, timeline_empty?: page == []), else: &1))
    |> stream(:timeline, Enum.map(page, &timeline_selection(&1, socket.assigns.fact_ref)),
      reset: reset?
    )
  end

  defp read_timeline(
         %{private: %{timeline_entries: entries, timeline_read: read}} = socket,
         count
       )
       when length(entries) >= count or is_nil(read.before),
       do: socket

  defp read_timeline(%{assigns: %{project: project, labels: labels}} = socket, count) do
    %{timeline_entries: entries, timeline_read: read} = socket.private
    limit = 2 * max(count, @timeline_page_size)

    # Later pages carry the first page's visit instead of reading it again.
    opts =
      if read.before == :newest,
        do: [limit: limit],
        else: [limit: limit, before: read.before, last_visit_at: read.visit, held: read.held]

    %{entries: page, before: next, visit: visit, held: held} =
      Ontology.Timeline.page(project, opts)

    # Each page opens with its month heading and may carry the visit line,
    # so a month or visit already read is not shown twice.
    rows =
      page
      |> Enum.map(&timeline_row(&1, labels))
      |> Enum.reject(&(&1.kind in [:month, :visit] and MapSet.member?(read.marks, &1.id)))

    marks = for %{kind: kind, id: id} <- rows, kind in [:month, :visit], into: read.marks, do: id

    socket
    |> put_private(:timeline_entries, entries ++ rows)
    |> put_private(:timeline_read, %{before: next, visit: visit, held: held, marks: marks})
    |> read_timeline(count)
  end

  defp timeline_selection(%{ref: own_ref} = entry, ref),
    do: Map.put(entry, :open, own_ref == ref)

  defp timeline_selection(entry, _ref), do: entry

  defp select_rows(%{assigns: %{tab: "truth", fact_ref: ref}} = socket, previous) do
    socket.private.truth_index
    |> Map.take([previous, ref])
    |> Enum.reduce(socket, fn {_, row}, acc -> stream_insert(acc, :truth_rows, row) end)
  end

  defp select_rows(%{assigns: %{tab: "timeline", fact_ref: ref}} = socket, previous) do
    index = socket.private.timeline_ref_index

    [previous, ref]
    |> Enum.uniq()
    |> Enum.flat_map(&Map.get(index, &1, []))
    |> Enum.reduce(socket, &stream_insert(&2, :timeline, timeline_selection(&1, ref)))
  end

  defp select_rows(socket, _previous) do
    case socket.assigns do
      %{reviewing?: true, fact_ref: ref} ->
        update(socket, :review_rows, &select_fact(&1, ref))

      %{sections: sections, fact_ref: ref} ->
        assign(socket, sections: Enum.map(sections, &%{&1 | facts: select_fact(&1.facts, ref)}))
    end
  end

  defp select_fact(rows, ref), do: Enum.map(rows, &%{&1 | open: &1.fact.ref == ref})

  defp source_total([%{total: total} | _]), do: total
  defp source_total([]), do: 0

  defp source_rows(sources) do
    for %{source: source, count: count} <- sources do
      %{
        source: Map.take(source, [:kind, :id, :gone_at]),
        cursor: {source.inserted_at, source.kind, source.locator_key},
        label: Facts.dated_label(source),
        count: count
      }
    end
  end

  defp fact_cursor(nil), do: nil
  defp fact_cursor(fact), do: {fact.inserted_at, fact.ref}

  defp typed(questions, drafts) do
    saved = Map.new(questions, fn {n, q} -> {n, q.text} end)
    saved |> Map.merge(drafts) |> Enum.count(fn {_n, text} -> String.trim(text) != "" end)
  end

  # A Downloads read macOS holds or refuses shows as the list's error.
  defp check_downloads(%{assigns: %{downloads_checked: true}} = socket), do: socket
  defp check_downloads(socket), do: start_downloads(socket)

  defp start_downloads(socket) do
    fun = Ontic.Env.get(__MODULE__, [])[:downloads_fn] || (&Archive.downloads/0)

    socket
    |> assign(downloads_checked: true, downloads_pending: true, downloads_error: nil)
    |> start_async(:downloads, fun)
  end

  defp put_downloads(socket, {:error, message}),
    do: assign(socket, downloads: [], downloads_error: message, picked: [])

  defp put_downloads(socket, {:ok, downloads}) do
    names = MapSet.new(downloads, & &1.name)

    assign(socket,
      downloads: downloads,
      downloads_error: nil,
      picked: Enum.filter(socket.assigns.picked, &MapSet.member?(names, &1))
    )
  end

  defp source_label(nil, _project), do: nil

  defp source_label(id, project) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Ontic.Ontology.Source{} = source <- Ontic.Repo.get(Facts.visible_sources(project), id) do
      Facts.sentence_label(source)
    else
      _ -> "from an unknown source"
    end
  end

  defp rows(socket, facts), do: build_rows(socket.assigns, facts)

  defp build_rows(assigns, facts) do
    %{glyphs: glyphs, labels: labels, project: project, fact_ref: fact_ref} = assigns
    cited = Facts.cited_by(Enum.map(facts, & &1.id), project)
    changers = Facts.changers(facts)

    for fact <- Facts.name_conversations(facts) do
      %{
        fact:
          Map.take(fact, [
            :id,
            :ref,
            :status,
            :review,
            :agent_changed,
            :source_gone,
            :retired_at,
            :needs_review
          ]),
        cursor: fact_cursor(fact),
        open: fact_ref == fact.ref,
        changed_by: changers[fact.id],
        statement:
          if(Map.get(fact, :compact),
            do: fact.subject_name,
            else: Facts.row_statement(fact, labels)
          ),
        glyph: Map.get(glyphs, fact.kind_key, :note),
        sub: Map.get(fact, :reason) || cited_line(Map.get(cited, fact.id, []), fact),
        href: href(assigns, %{"fact" => fact.ref})
      }
    end
  end

  # A row names its sources as the panel and Sources do, with their own days:
  # "#support-triage, Oct 19 and 1 more". A fact citing none shows its own day.
  defp cited_line([], fact), do: day(fact.valid_from)
  defp cited_line([label], _fact), do: label
  defp cited_line([label | more], _fact), do: "#{label} and #{length(more)} more"

  defp load_panel(socket) do
    socket
    |> assign(panel: nil)
    |> fetch_panel()
  end

  defp fetch_panel(%{assigns: %{fact_ref: nil}} = socket), do: socket
  defp fetch_panel(%{assigns: %{tab: "handover"}} = socket), do: socket

  defp fetch_panel(%{assigns: %{fact_ref: ref, glyphs: glyphs, labels: labels}} = socket) do
    domain = socket.assigns.project.domain

    case Facts.panel(ref, domain) do
      {:ok, p} ->
        item = map_item(p.fact, socket.assigns)

        map_neighbors =
          if item.id == p.fact.subject_id,
            do: p.neighbors,
            else: Ontology.neighbors(item.id, as: {:agent, domain})

        # Correct edits the stored name, so `fact` keeps its own nodes.
        [told] = Facts.name_conversations([p.fact])
        {in_context?, socket} = socket_fact_in_session_context?(socket, p.fact)

        panel = %{
          fact: p.fact,
          in_session_context: in_context?,
          decision:
            if(p.fact.subject.kind_key == "decision" or p.fact.needs_review,
              do: %{
                record: Facts.record_links(p.record, ref, &href(socket.assigns, %{"fact" => &1})),
                applies: socket.assigns.project.name,
                reason: Resolver.reason(p.fact),
                dependents:
                  for(
                    {ref, name} <- Resolver.dependents(socket.assigns.project, p.fact.id),
                    do: {name, href(socket.assigns, %{"fact" => ref})}
                  )
              }
            ),
          conflict: p.conflict,
          conflict_card:
            Attention.conflict(p.conflict, {p.fact, p.conflict_peer, labels}, domain),
          changed_by: p.changed_by,
          statement:
            if(socket.assigns.tab == "truth",
              do: Facts.decision_statement(told, labels),
              else: Facts.statement(told, labels)
            ),
          glyph: Map.get(glyphs, Facts.item(p.fact, socket.assigns.project).kind_key, :note),
          now: p.now && Facts.value(p.now),
          now_ref: p.now && p.now.ref,
          premises: Enum.map(p.changed_premises, &premise_entry(&1, socket.assigns)),
          sources:
            for %{source: s, excerpt: excerpt, gone: gone} <- p.sources do
              %{
                id: s.id,
                label: Facts.source_label(s),
                at: day(Facts.source_at(s)),
                excerpt: excerpt,
                gone: gone,
                href:
                  Files.href(s) || OnticWeb.SessionComponents.turn_href(s) ||
                    OnticWeb.ArchiveLive.source_href(socket.assigns.project, s) || s.url
              }
            end,
          history: nil,
          links:
            p.neighbors
            |> Facts.name_conversations()
            |> Facts.other_links(ref)
            |> Enum.map(&link_entry(&1, socket.assigns)),
          map_center: %{label: item.name, glyph: Map.get(glyphs, item.kind_key, :note)},
          map_nodes:
            map_neighbors |> Facts.name_conversations() |> Enum.map(&map_link(&1, socket.assigns))
        }

        socket
        |> assign(panel: panel)
        |> load_history()

      :error ->
        socket
        |> assign(panel: nil)
        |> put_flash(:error, "Ontic has no fact #{ref}. The link may be out of date.")
    end
  end

  defp premise_entry(premise, %{glyphs: glyphs, labels: labels} = assigns) do
    %{
      ref: premise.ref,
      label: Facts.statement(premise, labels),
      glyph: Map.get(glyphs, Facts.item(premise, assigns.project).kind_key, :note),
      change: FactComponents.premise_change(premise),
      href: href(assigns, %{"fact" => premise.ref})
    }
  end

  defp load_history(%{assigns: %{panel: %{fact: fact}}} = socket) do
    domain = socket.assigns.project.domain

    start_async(socket, {:fact_history, fact.ref, make_ref()}, fn ->
      {fact.ref, Enum.map(Facts.history(fact, domain), &%{&1 | at: Stamp.stamp(&1.at)})}
    end)
  end

  defp socket_fact_in_session_context?(socket, fact) do
    case socket.private[:project_pin_refs] do
      %MapSet{} = refs ->
        {MapSet.member?(refs, fact.ref), socket}

      nil ->
        project = socket.assigns.project
        snapshot_facts = Context.Snapshot.build_facts(project, project.domain, DateTime.utc_now())
        refs = MapSet.new(snapshot_facts.pins, & &1.ref)
        {MapSet.member?(refs, fact.ref), put_private(socket, :project_pin_refs, refs)}
    end
  end

  defp map_item(fact, assigns) do
    Enum.find([fact.subject, fact.object_node], fn
      nil -> false
      node -> node.id == assigns.map_item_id
    end) || Facts.item(fact, assigns.project)
  end

  defp map_link(%{node: node, ref: ref} = link, assigns) do
    %{link_entry(link, assigns) | href: href(assigns, %{"fact" => ref, "node" => node.id})}
  end

  defp map_link(link, assigns), do: link_entry(link, assigns)

  defp link_entry(%{fold: kind, count: n}, %{glyphs: glyphs}),
    do: %{
      label: "#{n} #{kind_words(kind, n)}, not listed",
      glyph: Map.get(glyphs, to_string(kind), :note),
      predicate: nil,
      fold: kind_words(kind, 2),
      count: n
    }

  defp link_entry(%{node: node, predicate: predicate, ref: ref}, assigns) do
    %{
      label: node.name,
      glyph: Map.get(assigns.glyphs, node.kind_key, :note),
      predicate: Map.get(assigns.labels, predicate, predicate),
      href: href(assigns, %{"fact" => ref})
    }
  end

  # The page's path with its query, changed by `changes` (nil drops a key).
  defp href(assigns, changes) do
    query =
      %{
        "tab" => if(assigns.tab != "overview", do: assigns.tab),
        "q" =>
          if(assigns.tab == "truth" and assigns.truth_search != "", do: assigns.truth_search),
        "date" => if(assigns.tab == "truth", do: assigns.truth_date),
        "view" => if(assigns.tab == "truth", do: assigns.truth_view),
        "review" => assigns.review,
        "source" => assigns.source,
        "fact" => assigns.fact_ref
      }
      |> Map.merge(changes)
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Enum.sort()

    base = "/projects/" <> assigns.project.slug
    if query == [], do: base, else: base <> "?" <> URI.encode_query(query)
  end

  ## Form

  defp form(socket, project) do
    agents = for a <- Agents.list(), a.kind == :chat, do: lead_named(a, project)

    others =
      for p <- Projects.list(as: :owner),
          is_nil(project) or p.id != project.id,
          do: {p.name, p.id}

    socket
    |> assign(project: project, agents: agents, parents: others, slug_touched: false)
    |> assign(form_error: nil)
    |> put_form(Form.changeset(project, %{}, follow: is_nil(project)))
  end

  # The one that leads the project goes by its leading thread, as on the project's page.
  defp lead_named(%{id: id} = agent, %{lead_agent_id: id} = project),
    do: %{agent | name: Lead.names([project], %{id => agent})[project.id]}

  defp lead_named(agent, _project), do: agent

  # Create starts on a new PM, ahead of the chat agents. A project without one gets it from
  # Chat with its PM on its page.
  defp lead_options(nil, agents), do: [Form.new_pm_option() | lead_options(:edit, agents)]
  defp lead_options(_project, agents), do: for(a <- agents, do: {a.name, a.id})

  # The name Ontic.Projects.Lead gives the manager it makes.
  defp new_pm_name(name) do
    case String.trim(name || "") do
      "" -> "a PM"
      name -> String.slice(name, 0, 57) <> " PM"
    end
  end

  defp put_form(socket, changeset) do
    workdir_refusal = Form.workdir_refusal(changeset)

    socket
    |> new_pm_machines(changeset)
    |> assign(
      form: to_form(changeset, as: :project),
      workdir_refusal: workdir_refusal,
      new_pm: Form.create_pm?(changeset),
      ready:
        Form.ready?(socket.assigns.project, changeset, workdir_refusal) or
          (changeset.valid? and is_nil(workdir_refusal) and moves_pm?(socket.assigns))
    )
    |> then(&if(is_nil(&1.assigns.project), do: SetUp.draft(&1, changeset), else: &1))
  end

  # New project asks where its new PM runs, among the machines in reach for the picked domain.
  defp new_pm_machines(%{assigns: %{project: nil, pm_on: on}} = socket, changeset) do
    here = Ontic.Instances.name()

    machines =
      with true <- Form.create_pm?(changeset),
           %{domain: domain} when domain in [:work, :personal] <- Form.create_attrs(changeset),
           [_ | _] = linked <- Remote.thread_machines(domain),
           do: [here | linked],
           else: (_one_machine -> [])

    assign(socket,
      pm_machines: machines,
      pm_today: here,
      pm_on: if(on in machines, do: on, else: here)
    )
  end

  defp new_pm_machines(socket, _changeset), do: socket

  # The linked machine picked for a new project's PM. One that has a PM for it already keeps it.
  defp new_pm_there(%{project: nil, pm_machines: [here | _], pm_on: machine} = assigns)
       when machine != here,
       do: if(SetUp.leads(assigns) == [], do: machine)

  defp new_pm_there(_assigns), do: nil

  # Whether Edit project has a machine picked for the PM that does not run it by a pick yet.
  defp moves_pm?(%{project: nil}), do: false

  defp moves_pm?(%{pm_on: machine, pm_today: today, pm_machines: machines}),
    do: machine in machines and machine != today

  defp pick_machine(%{assigns: %{pm_machines: machines, pm_today: today}} = socket, event) do
    case event["pm_machine"] do
      "" when today == nil -> assign(socket, pm_on: nil)
      machine -> if machine in machines, do: assign(socket, pm_on: machine), else: socket
    end
  end

  # A folded kind as words after its count: "14 people", "3 pull requests",
  # "2 other links".
  defp kind_words(:other, 1), do: "other link"
  defp kind_words(:other, _n), do: "other links"

  defp kind_words(kind, n) do
    words = kind |> to_string() |> String.replace("_", " ")

    cond do
      n == 1 -> words
      words == "person" -> "people"
      true -> words <> "s"
    end
  end

  ## Events

  @impl Phoenix.LiveView
  def handle_event(event, params, %{assigns: %{live_action: :remote}} = socket),
    do: Linked.handle_event(event, params, socket)

  def handle_event("retry", _params, socket), do: {:noreply, load_index(socket)}

  def handle_event(
        "set-up-project",
        %{"instance" => instance},
        %{assigns: %{live_action: :show}} = socket
      ),
      do: {:noreply, SetUp.run(socket, instance)}

  def handle_event("take-lead", _params, %{assigns: %{live_action: :show}} = socket),
    do: {:noreply, socket |> Leading.take() |> assign_leads()}

  def handle_event(
        "make-lead",
        %{"instance" => instance},
        %{assigns: %{live_action: :show}} = socket
      ),
      do: {:noreply, Leading.give(socket, instance, SetUp.leads(socket.assigns))}

  # The machine and the project's name there come from the page's own rows.
  def handle_event(
        "new-thread-there",
        %{"instance" => instance},
        %{assigns: %{live_action: :show}} = socket
      ) do
    case Enum.find(SetUp.leads(socket.assigns), &(&1.instance == instance and !&1.down)) do
      %{project_slug: slug} when is_binary(slug) ->
        {:noreply, start_there(socket, instance, slug, socket.assigns.project.domain)}

      _no_lead_or_older ->
        {:noreply, socket}
    end
  end

  ## The list's filters and repos

  def handle_event("filter", %{"q" => q}, socket),
    do: {:noreply, socket |> assign(q: q) |> assign_index_view()}

  def handle_event("filter-domain", %{"domain" => value}, socket) do
    domain =
      case value do
        "work" -> :work
        "personal" -> :personal
        _all -> nil
      end

    {:noreply, socket |> assign(domain: domain) |> assign_index_view()}
  end

  def handle_event("clear-filters", _params, socket),
    do: {:noreply, socket |> assign(q: "", domain: nil) |> assign_index_view()}

  def handle_event("show-all-repos", _params, socket),
    do: {:noreply, socket |> assign(all_repos?: true) |> assign_index_view()}

  def handle_event("refresh-repos", _params, socket) do
    Repos.refresh()
    {:noreply, load_index(socket)}
  end

  def handle_event(
        "choose-folder",
        %{"repo" => %{"folder" => folder}},
        %{assigns: %{live_action: :index}} = socket
      )
      when is_binary(folder) do
    case Repos.Catalog.selected(String.trim(folder)) do
      nil ->
        {:noreply, assign(socket, folder_error: true)}

      entry ->
        case Enum.find(socket.assigns.projects, &(&1.repo_key == entry.repo_key)) do
          %Project{slug: slug} ->
            {:noreply, push_navigate(socket, to: ~p"/projects/#{slug}?tab=tickets")}

          nil ->
            sheet = Map.put(repo_facts(entry.repo_key), :entry, entry)
            {:noreply, assign(socket, repo_sheet: sheet, starter: nil, folder_error: false)}
        end
    end
  end

  def handle_event("add-local-board", _, socket) do
    entry =
      case socket.assigns do
        %{repo_sheet: %{entry: entry}} ->
          entry

        %{project: %{repo_key: key, workdir: path}, tab: "tickets"}
        when is_binary(key) and is_binary(path) ->
          case Repos.by_key(key) do
            %{path: ^path} = entry ->
              entry

            _ ->
              case Repos.Catalog.selected(path) do
                %{repo_key: ^key} = entry -> entry
                _ -> nil
              end
          end

        _ ->
          nil
      end

    cond do
      not is_nil(socket.assigns.starter) and not match?({:failed, _}, socket.assigns.starter) ->
        {:noreply, socket}

      is_nil(entry) ->
        {:noreply, assign(socket, starter: {:failed, :stale_repo})}

      true ->
        request = {:starter, entry.path, make_ref()}

        {:noreply,
         socket
         |> assign(starter: request)
         |> start_async(request, fn -> Repos.Starter.add(entry) end)}
    end
  end

  def handle_event(
        "cancel-decision-edit",
        %{"suggestion" => token},
        %{assigns: %{starter: %{token: token, form: _} = state}} = socket
      ) do
    {:noreply,
     assign(socket, starter: %{state | token: Ecto.UUID.generate(), form: nil, failed: false})}
  end

  def handle_event(
        "edit-decision",
        %{"suggestion" => token},
        %{assigns: %{starter: %{token: token, items: [item | _]} = state}} = socket
      ) do
    {:noreply,
     assign(socket,
       starter: %{
         state
         | token: Ecto.UUID.generate(),
           form: to_form(%{"text" => item.text}, as: :decision)
       }
     )}
  end

  def handle_event(
        "skip-decision",
        %{"suggestion" => token},
        %{assigns: %{starter: %{token: token, items: [_ | rest], project: project}}} = socket
      ),
      do: next_decision(socket, project, rest)

  def handle_event(
        "keep-decision",
        %{"suggestion" => token} = params,
        %{assigns: %{starter: %{token: token, items: [item | rest], project: project} = state}} =
          socket
      ) do
    text = get_in(params, ["decision", "text"]) || item.text

    case Repos.Starter.keep(project, item, text) do
      {:ok, _} ->
        next_decision(socket, project, rest)

      _ ->
        form = if state.form, do: to_form(%{"text" => text}, as: :decision)

        {:noreply,
         assign(socket, starter: %{state | token: Ecto.UUID.generate(), form: form, failed: true})}
    end
  end

  def handle_event(event, _, socket)
      when event in ~w(keep-decision edit-decision skip-decision cancel-decision-edit),
      do: {:noreply, socket}

  def handle_event("track-repo", %{"key" => key}, socket) do
    case Repos.ensure_project(:owner, key) do
      {:ok, project} ->
        {:noreply,
         socket
         |> new_pm_flash(project, new_pm(project, true))
         |> push_navigate(to: ~p"/projects/#{project.slug}")}

      error ->
        {:noreply, put_flash(socket, :error, repo_message(error))}
    end
  end

  def handle_event("chat-repo", %{"key" => key}, socket) do
    case Repos.ensure_project(:owner, key) do
      {:ok, project} -> {:noreply, open_lead(socket, project)}
      error -> {:noreply, put_flash(socket, :error, repo_message(error))}
    end
  end

  ## The project's lead, pin and board

  def handle_event("start-pm", _params, socket),
    do: {:noreply, open_lead(socket, socket.assigns.project)}

  def handle_event("pin-toggle", _params, socket),
    do: {:noreply, pin(socket, not socket.assigns.project.rail_pinned, :toast)}

  def handle_event("pin-undo", %{"pinned" => pinned}, socket),
    do: {:noreply, pin(socket, pinned == "true", :undo)}

  def handle_event("dismiss-pin-toast", _params, socket),
    do: {:noreply, assign(socket, pin_toast: nil)}

  def handle_event("toggle-archived", _params, %{assigns: %{live_action: :index}} = socket),
    do: {:noreply, update(socket, :show_archived?, &(!&1))}

  def handle_event(
        "archive-project",
        _params,
        %{assigns: %{project: %Project{} = project}} = socket
      ) do
    case Projects.archive(:owner, project) do
      {:ok, archived} ->
        id = System.unique_integer([:positive])
        Process.send_after(self(), {:archive_toast_expired, id}, @toast_ms)

        {:noreply,
         assign(socket,
           project: archived,
           archive_toast: %{id: id, project_id: archived.id, name: archived.name}
         )}

      error ->
        {:noreply, refused(socket, error)}
    end
  end

  def handle_event(
        "unarchive-project",
        _params,
        %{assigns: %{project: %Project{} = project}} = socket
      ) do
    case Projects.unarchive(:owner, project) do
      {:ok, restored} ->
        {:noreply,
         socket
         |> assign(project: restored, archive_toast: nil)
         |> put_flash(:info, "Restored #{restored.name}.")}

      error ->
        {:noreply, refused(socket, error)}
    end
  end

  def handle_event("restore-project", %{"id" => id}, %{assigns: %{live_action: :index}} = socket) do
    case Projects.unarchive(:owner, id) do
      {:ok, restored} ->
        {:noreply,
         socket
         |> assign(archive_toast: nil)
         |> load_index()
         |> put_flash(:info, "Restored #{restored.name}.")}

      error ->
        {:noreply, refused(socket, error)}
    end
  end

  def handle_event("undo-archive-project", %{"id" => id}, socket) do
    case Projects.unarchive(:owner, id) do
      {:ok, restored} ->
        socket =
          case socket.assigns.live_action do
            :index -> load_index(socket)
            _show_or_edit -> assign(socket, project: restored)
          end

        {:noreply,
         socket
         |> assign(archive_toast: nil)
         |> put_flash(:info, "Undone.")}

      error ->
        {:noreply, refused(socket, error)}
    end
  end

  def handle_event("dismiss-archive-toast", _params, socket),
    do: {:noreply, assign(socket, archive_toast: nil)}

  # The board and its domain come from the catalog's own read of the
  # working folder, never from the click.
  def handle_event("add-board", _params, socket) do
    with "/" <> _ = workdir <- socket.assigns.project.workdir || :no_folder,
         path = Path.expand(workdir),
         %{has_bw_board?: true, path: ^path} = entry <- Repos.by_path(path) || :no_board,
         {domain, _source} = Domain.classify(path, entry[:remote_owner], Boards.entries()),
         {:ok, _board} <- Bw.add_board_path(:owner, path, domain, watch_on_home: false) do
      {:noreply,
       socket
       |> put_flash(:info, "Added the board. Its tickets stay off Home until you watch it.")
       |> load_show()}
    else
      _refused ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "No bw board is in this project's folder now, so nothing was added."
         )
         |> load_show()}
    end
  end

  def handle_event("watch-on-home", _params, %{assigns: %{board: %{state: :listed}}} = socket) do
    %{path: path, watch_on_home: watching?} = socket.assigns.board.board

    case Bw.set_watch_on_home(:owner, path, not watching?) do
      {:ok, _board} -> {:noreply, load_show(socket)}
      _error -> {:noreply, socket |> put_flash(:error, message(:failed)) |> load_show()}
    end
  end

  def handle_event("watch-on-home", _params, socket), do: {:noreply, socket}

  def handle_event("align-personal", _params, socket) do
    project = socket.assigns.project

    case Projects.align_personal(:owner, project) do
      {:ok, _project} ->
        {:noreply,
         socket
         |> reload_project()
         |> load_show()
         |> put_flash(:info, "Moved #{project.name} and its PM to personal.")}

      error ->
        {:noreply, put_flash(socket, :error, repo_message(error))}
    end
  end

  # The Handover tab's own events: sources, backfill, digest and missed question.
  def handle_event("hs-" <> _rest = event, params, socket),
    do: HandoverTab.handle_event(event, params, socket)

  # The Backfill tab's own events: sessions, sources and Start backfill.
  def handle_event("bf-" <> _rest = event, params, socket),
    do: BackfillTab.handle_event(event, params, socket)

  # The project is made and a ticked machine still answers.
  def handle_event(event, _params, %{assigns: %{set_up_waits: [_ | _]}} = socket)
      when event in ["validate", "save"],
      do: {:noreply, socket}

  def handle_event("validate", %{"project" => params} = event, socket) do
    touched =
      socket.assigns.slug_touched or
        (event["_target"] == ["project", "slug"] and params["slug"] not in [nil, ""])

    changeset =
      socket.assigns.project
      |> Form.changeset(params, follow: not touched)
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(slug_touched: touched, set_up_ticked: SetUp.ticked(event))
     |> pick_machine(event)
     |> put_form(changeset)}
  end

  def handle_event("save", %{"project" => params} = event, socket) do
    project = socket.assigns.project
    socket = socket |> assign(set_up_ticked: SetUp.ticked(event)) |> pick_machine(event)
    # A submitted short name stands as typed; a blank one follows the name.
    changeset = Form.changeset(project, params, follow: params["slug"] in [nil, ""])

    if Form.ready?(project, changeset) or
         (moves_pm?(socket.assigns) and changeset.valid? and
            is_nil(Form.workdir_refusal(changeset))),
       do: save(socket, project, changeset),
       else: {:noreply, put_form(socket, Map.put(changeset, :action, :validate))}
  end

  def handle_event("section-more", %{"section" => id}, socket) do
    %{project: project, sections: sections, section_limits: limits} = socket.assigns

    with true <- id in Facts.section_ids(),
         %{facts: facts} <- Enum.find(sections, &(&1.id == id)),
         %{cursor: cursor} <- List.last(facts) do
      attention_ids =
        for %{id: "attention", facts: rows} <- sections, row <- rows, do: row.fact.id

      more = rows(socket, Facts.section_more(project, id, cursor, attention_ids))

      sections =
        Enum.map(sections, fn section ->
          if section.id == id, do: %{section | facts: facts ++ more}, else: section
        end)

      {:noreply,
       assign(socket,
         sections: sections,
         section_limits: Map.put(limits, id, length(facts) + length(more))
       )}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("ctx_open", %{"row" => "fact-row-" <> ref} = params, socket) do
    sections = Enum.flat_map(socket.assigns[:sections] || [], & &1.facts)

    rows =
      if socket.assigns.tab == "truth" and Ontic.Ontology.Ref.valid?(ref) do
        [%{fact: %{ref: ref}, href: href(socket.assigns, %{"fact" => ref})}]
      else
        sections ++ (socket.assigns[:review_rows] || [])
      end

    ctx =
      with %{fact: fact, href: path} <- Enum.find(rows, &(&1.fact.ref == ref)) do
        row_context(params, "Fact actions", [
          %{label: "Open fact", icon: "hero-arrow-right-mini", patch: path},
          %{label: "Copy fact reference", icon: "hero-document-duplicate-mini", copy: fact.ref}
        ])
      end

    {:noreply, assign(socket, :ctx, ctx)}
  end

  def handle_event("ctx_open", %{"row" => "source-row-" <> id} = params, socket) do
    ctx =
      with %{label: label} <- Enum.find(socket.assigns[:sources] || [], &(&1.source.id == id)) do
        path = "/projects/" <> socket.assigns.project.slug <> "?source=" <> id

        row_context(params, label, [
          %{label: "Show facts from this source", icon: "hero-arrow-right-mini", patch: path},
          %{
            label: "Copy source link",
            icon: "hero-link-mini",
            copy: path,
            copy_here: true
          }
        ])
      end

    {:noreply, assign(socket, :ctx, ctx)}
  end

  def handle_event("ctx_open", _params, socket), do: {:noreply, socket}
  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, :ctx, nil)}

  def handle_event("sources-more", _params, socket) do
    %{project: project, sources: sources, sources_limit: limit, sources_total: total} =
      socket.assigns

    case List.last(sources) do
      nil ->
        {:noreply, socket}

      last ->
        more = Facts.sources_page(project, last.cursor)

        {:noreply,
         assign(socket,
           sources: sources ++ source_rows(more),
           sources_limit: limit + Facts.sources_limit(),
           sources_total:
             if(more == [], do: min(total, length(sources)), else: source_total(more))
         )}
    end
  end

  def handle_event("review-more", _params, %{assigns: %{reviewing?: true}} = socket) do
    %{
      project: project,
      review: review,
      source: source,
      review_cursor: cursor,
      review_rows: shown,
      review_limit: limit,
      review_shown_ids: ids
    } = socket.assigns

    page = Facts.review_page(project, review, source, cursor, Facts.review_limit())
    more = rows(socket, page)
    total = Facts.review_total(project, review, source)

    # Include a newly arrived row before the cursor only after the owner asks
    # to see more, or uses Refresh. Never count a row before drawing it.
    {more, next} =
      if more == [] and total > length(shown) do
        facts = Facts.review_unshown(project, review, source, ids, Facts.review_limit())
        {rows(socket, facts), cursor}
      else
        {more, fact_cursor(List.last(page)) || cursor}
      end

    {:noreply,
     socket
     |> assign_review_batch(ids ++ Enum.map(more, & &1.fact.id))
     |> assign(
       review_rows: shown ++ more,
       review_limit: limit + Facts.review_limit(),
       review_total: total,
       review_cursor: next,
       review_more?: total > length(shown) + length(more)
     )}
  end

  # A new thread starts no session: its first message starts one. With no pair named it takes the
  # PM's login, as a linked machine does. A second click while the page leaves does nothing.
  def handle_event("new_thread", params, socket) do
    here = Ontic.Instances.name()

    with false <- here in socket.assigns.starting,
         {:ok, thread} <-
           Threads.create(socket.assigns.project, login_picked(params), by: :owner) do
      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Ontic.Agents.Presence.topic(),
        {:thread_changed, {:thread, thread.id}}
      )

      {:noreply,
       socket
       |> update(:starting, &MapSet.put(&1, here))
       |> push_navigate(to: "/chat/" <> thread.id)}
    else
      true ->
        {:noreply, socket}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, OnticWeb.Live.Shell.thread_error(reason))}
    end
  end

  def handle_event("show_archived_threads", _params, socket),
    do: {:noreply, update(socket, :show_archived, &(!&1))}

  def handle_event("show_all_threads", _params, socket),
    do: {:noreply, update(socket, :show_all_threads, &(!&1))}

  def handle_event("refresh", _params, socket) do
    {:noreply,
     socket |> reload_project() |> load_labels() |> load_show() |> put_flash(:info, "Reloaded.")}
  end

  def handle_event("confirm", %{"ref" => ref}, socket) do
    with {:ok, fact} <- fact(ref),
         {:ok, fact} <- Ontology.confirm(:owner, fact.id) do
      value = Facts.value(Ontic.Repo.preload(fact, :object_node))
      text = "Confirmed " <> if(String.ends_with?(value, "."), do: value, else: value <> ".")
      {:noreply, socket |> toast(text, Facts.last_change(fact.id)) |> load_show(:keep_review)}
    else
      error -> {:noreply, refused(socket, error)}
    end
  end

  def handle_event("correct", _params, %{assigns: %{panel: %{fact: fact}}} = socket) do
    form = to_form(%{"value" => Facts.value(fact)}, as: :correction)
    {:noreply, assign(socket, correcting: form)}
  end

  def handle_event("cancel-correct", _params, socket),
    do: {:noreply, assign(socket, correcting: nil)}

  def handle_event("save-correction", %{"correction" => %{"value" => value}}, socket) do
    %{panel: %{fact: fact}} = socket.assigns
    value = String.trim(value)

    if value == "" or value == Facts.value(fact) do
      {:noreply, assign(socket, correcting: nil)}
    else
      with :ok <- check_project(fact, socket.assigns.project),
           {:ok, new} <- corrected(fact, value),
           {:ok, %{fact: new_fact, corrected: old}} <- change_value(fact, new) do
        socket =
          socket
          |> assign(correcting: nil)
          |> toast("Corrected to #{value}.", Facts.last_change(old.id), {new_fact.ref, fact.ref})

        {:noreply, patch_after_write(socket, new_fact.ref)}
      else
        error -> {:noreply, refused(socket, error)}
      end
    end
  end

  def handle_event("override", %{"ref" => ref}, socket) do
    with {:ok, fact} <- fact(ref),
         {:ok, kept} <- Ontology.override(:owner, fact.id) do
      kept = Ontic.Repo.preload(kept, :object_node)

      socket =
        toast(
          socket,
          "Overridden. #{Facts.value(kept)} is current again.",
          Facts.last_change(fact.id),
          {kept.ref, fact.ref}
        )

      {:noreply, patch_after_write(socket, kept.ref)}
    else
      error -> {:noreply, refused(socket, error)}
    end
  end

  # Retract (ontic.web.project.req.fact_retract): the value was never true.
  # The panel stays on the retracted fact, which History keeps; Undo puts
  # it back.
  def handle_event("retract", %{"ref" => ref}, socket) do
    project = socket.assigns.project

    with %{fact: %{ref: ^ref} = fact} <- socket.assigns.panel,
         :ok <- check_project(fact, project),
         {{:ok, %{fact: retracted}}, [change | _]} <-
           Ledger.collect(fn -> retire_value(fact) end) do
      value = Facts.value(Ontic.Repo.preload(retracted, :object_node))

      {:noreply,
       socket
       |> toast("Retracted #{value}. Agents no longer read it.", change.id)
       |> load_show(:keep_review)}
    else
      {:error, _} = error -> {:noreply, refused(socket, error)}
      {error, _changes} -> {:noreply, refused(socket, error)}
      _ -> {:noreply, refused(socket, {:error, :unknown_fact})}
    end
  end

  # The conflict card in the fact panel (ontic.attention.conflict_object):
  # Keep this one, Keep both and Combine, as on Home. An action that leaves
  # another fact standing moves the panel to it, and its Undo moves back.
  def handle_event("conflict-keep", %{"item" => item, "keep" => keep}, socket)
      when keep in ~w(a b both) do
    %{panel: %{fact: shown, conflict_card: card}} = socket.assigns

    case Attention.resolve_conflict(item, String.to_existing_atom(keep)) do
      {:ok, %{change_id: change_id}} ->
        kept = card && Enum.find(card.sides, &(&1.key == keep))

        if kept && kept.fact.id != shown.id do
          socket = toast(socket, "Conflict resolved.", change_id, {kept.fact.ref, shown.ref})
          {:noreply, patch_after_write(socket, kept.fact.ref)}
        else
          {:noreply, socket |> toast("Conflict resolved.", change_id) |> load_show()}
        end

      error ->
        {:noreply, socket |> refused(error) |> load_show()}
    end
  end

  def handle_event("conflict-combine", _params, %{assigns: %{panel: panel}} = socket) do
    case panel && panel.conflict_card do
      %{draft: draft} when is_binary(draft) -> {:noreply, assign(socket, combining: draft)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("conflict-edit", %{"text" => text}, socket),
    do: {:noreply, assign(socket, combining: text)}

  def handle_event("conflict-cancel", _params, socket),
    do: {:noreply, assign(socket, combining: nil)}

  def handle_event("conflict-save", %{"item" => item, "text" => text}, socket) do
    %{panel: %{fact: shown, conflict_card: card}} = socket.assigns

    case Attention.combine_conflict(item, text) do
      {:ok, %{change_id: change_id, fact: fact}} ->
        label = (card && card.label) || "value"

        socket =
          socket
          |> assign(combining: nil)
          |> toast("Combined into one #{label}.", change_id, {fact.ref, shown.ref})

        {:noreply, patch_after_write(socket, fact.ref)}

      error ->
        {:noreply, socket |> assign(combining: text) |> refused(error)}
    end
  end

  def handle_event(
        "confirm-these",
        %{"batch" => batch},
        %{assigns: %{reviewing?: true, review: "unreviewed", review_batch: batch}} = socket
      ) do
    %{project: project, source: source, review_shown_ids: shown} = socket.assigns

    case Ontology.confirm_unreviewed(:owner, shown, project, source) do
      {:ok, %{change_id: change_id, facts: facts}} ->
        n = length(facts)

        {:noreply,
         socket
         |> toast("Confirmed #{n} #{if(n == 1, do: "fact", else: "facts")}.", change_id)
         |> assign_review_batch([])
         |> assign(review_limit: Facts.review_limit())
         |> load_show(:after_bulk_confirm)}

      error ->
        {:noreply, socket |> refused(error) |> load_show(:keep_review)}
    end
  end

  def handle_event("confirm-these", _params, socket), do: {:noreply, socket}

  def handle_event("undo", %{"change" => change_id}, socket) do
    back = undo_ref(socket.assigns, change_id)

    case Ledger.collect(fn -> Ontology.undo(:owner, change_id) end) do
      {{:ok, _undone}, [change]} ->
        socket =
          socket
          |> own_change(change.id)
          |> assign(fact_toast: nil)
          |> put_flash(:info, "Undone.")

        if back,
          do: {:noreply, patch_after_write(socket, back, :reload)},
          else: {:noreply, load_show(socket)}

      {error, _changes} ->
        {:noreply, socket |> assign(fact_toast: nil) |> refused(error)}
    end
  end

  def handle_event("retry-fact-history", _params, socket) do
    case socket.assigns.panel do
      %{history: %{}} ->
        {:noreply, socket |> update(:panel, &%{&1 | history: nil}) |> load_history()}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("dismiss-toast", _params, socket),
    do: {:noreply, assign(socket, fact_toast: nil)}

  def handle_event("open-author", params, %{assigns: %{project: %Project{} = project}} = socket) do
    mode = if params["mode"] == "decision", do: :decision, else: :fact

    {:noreply,
     assign(socket,
       author_sheet: %{
         mode: mode,
         project_id: project.id,
         projects: Projects.list(as: :owner),
         reset_token: System.unique_integer([:positive])
       }
     )}
  end

  def handle_event("undo-authored-fact", %{"fact_id" => fact_id}, socket) do
    case Ontology.retract(:owner, fact_id) do
      {:ok, _fact} ->
        {:noreply,
         socket
         |> assign(fact_toast: nil)
         |> put_flash(:info, "Undone.")
         |> load_show()}

      error ->
        {:noreply, socket |> assign(fact_toast: nil) |> refused(error)}
    end
  end

  def handle_event(
        "toggle-project-autonomy",
        %{"key" => key},
        %{assigns: %{project: %Project{} = project}} = socket
      ) do
    if key in Autonomy.boolean_keys() do
      current = Autonomy.normalize(project.autonomy)
      next = Map.put(current, key, not Map.get(current, key, false))
      save_project_autonomy(socket, project, next)
    else
      {:noreply, socket}
    end
  end

  def handle_event(
        "save-project-autonomy-allowlists",
        %{"autonomy" => params},
        %{assigns: %{project: %Project{} = project}} = socket
      ) do
    current = Autonomy.normalize(project.autonomy)

    next =
      current
      |> Map.put("slack_channels", parse_allowlist(params["slack_channels"]))
      |> Map.put("jira_projects", parse_allowlist(params["jira_projects"]))

    save_project_autonomy(socket, project, next)
  end

  def handle_event("validate-upload", _params, socket), do: {:noreply, socket}

  def handle_event("cancel-upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :transcript, ref)}

  def handle_event("questions-change", %{"questions" => texts}, socket) do
    drafts = drafts(texts, socket.assigns.questions)
    {:noreply, assign(socket, drafts: drafts, typed: typed(socket.assigns.questions, drafts))}
  end

  def handle_event("save-questions", %{"questions" => texts}, socket) do
    case Handover.save_questions(:owner, socket.assigns.project, texts) do
      {:ok, %{changed: 0}} ->
        {:noreply, put_flash(socket, :info, "Nothing changed.")}

      {:ok, %{written: written}} ->
        message =
          if written == Handover.count(),
            do: "Saved all #{written} questions.",
            else: "Saved. #{written} of #{Handover.count()} questions have text so far."

        {:noreply,
         socket
         |> assign(drafts: %{})
         |> put_flash(:info, message)
         |> HandoverTab.start_backfill()
         |> load_show()}

      error ->
        {:noreply, refused(socket, error)}
    end
  end

  def handle_event(
        "scan-impact",
        %{"ref" => ref},
        %{assigns: %{tab: "truth", truth: truth, project: project}} = socket
      ) do
    if truth && is_nil(truth.at) && truth.impact != :loading &&
         List.keymember?(truth.revisions, ref, 0) do
      {:noreply,
       socket
       |> assign(:truth, %{truth | impact: :loading})
       |> start_async({:impact, project.id, ref}, fn ->
         Ontic.Ontology.ImpactScan.run(project, ref)
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("decision-search", %{"decisions" => %{"q" => q}}, socket) when is_binary(q) do
    {:noreply,
     push_patch(socket,
       to: href(socket.assigns, %{"date" => nil, "q" => if(q != "", do: q), "fact" => nil}),
       replace: true
     )}
  end

  def handle_event("decision-filter", %{"filter" => view}, socket)
      when view in ~w(current attention history) do
    {:noreply,
     push_patch(socket, to: href(socket.assigns, %{"date" => nil, "view" => view, "fact" => nil}))}
  end

  def handle_event("truth-date", %{"truth" => %{"date" => date}} = params, socket) do
    view = if params["view"] == "changes", do: "changes", else: "past"

    {:noreply,
     push_patch(socket,
       to: href(socket.assigns, %{"date" => date, "view" => view, "fact" => nil})
     )}
  end

  def handle_event("timeline-earlier", _params, %{assigns: %{tab: "timeline"}} = socket) do
    {:noreply, append_timeline(socket, @timeline_page_size, false)}
  end

  def handle_event("pick-downloads", params, socket) do
    {:noreply, assign(socket, picked: picked(params))}
  end

  def handle_event("refresh-downloads", _params, socket) do
    {:noreply, socket |> assign(archive_error: nil) |> start_downloads()}
  end

  def handle_event("import", params, socket) do
    names = picked(params)
    paths = for file <- socket.assigns.downloads, file.name in names, do: file.path
    project = socket.assigns.project

    {:noreply,
     socket
     |> assign(importing: true, archive_error: nil)
     |> start_async(:import, fn -> Archive.import(project, paths) end)}
  end

  def handle_event(event, %{"ticket" => ref}, socket)
      when event in ~w(stop_delegated_worker dismiss_delegated_worker) do
    action = String.trim_trailing(event, "_delegated_worker")
    socket = OnticWeb.WorkerCards.act(socket, action, ref, socket.assigns.project)
    {:noreply, load_tab_with_stats(socket, :reload)}
  end

  def handle_event("approve_hold", %{"id" => id} = params, socket) do
    case Holds.approve(:owner, id, OnticWeb.ObjectComponents.approval_opts(params)) do
      {:ok, _hold} ->
        {:noreply,
         socket
         |> load_tab_with_stats(:reload)
         |> put_flash(:info, OnticWeb.ObjectComponents.approval_done(params))}

      {:error, :decided} ->
        {:noreply,
         socket
         |> load_tab_with_stats(:reload)
         |> put_flash(:error, "Already decided elsewhere. Nothing changed.")}

      {:error, :not_live} ->
        {:noreply,
         socket
         |> load_tab_with_stats(:reload)
         |> put_flash(:error, "The session did not answer in time. Try again.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, OnticWeb.ObjectComponents.approval_failed(reason))}
    end
  end

  def handle_event("allow_session_hold", %{"id" => id} = params, socket) do
    case Holds.approve(:owner, id, scope: :session, note: params["note"]) do
      {:ok, hold} ->
        {:noreply, socket |> load_tab_with_stats(:reload) |> put_flash(:info, hold.result)}

      {:error, :decided} ->
        {:noreply,
         socket
         |> load_tab_with_stats(:reload)
         |> put_flash(:error, "Already decided elsewhere. Nothing changed.")}

      {:error, :not_live} ->
        {:noreply,
         socket
         |> load_tab_with_stats(:reload)
         |> put_flash(:error, "The session did not answer in time. Try again.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, OnticWeb.ObjectComponents.approval_failed(reason))}
    end
  end

  def handle_event("deny_hold", %{"id" => id} = params, socket) do
    case Holds.deny(:owner, id, Ontic.Holds.Words.clean(params["note"])) do
      {:ok, hold} ->
        flash =
          if hold.kind in [:tool, :ask, :cross_domain, :field_change],
            do: "Denied.",
            else: "Dismissed."

        {:noreply, socket |> load_tab_with_stats(:reload) |> put_flash(:info, flash)}

      {:error, :decided} ->
        {:noreply,
         socket
         |> load_tab_with_stats(:reload)
         |> put_flash(:error, "Already decided elsewhere. Nothing changed.")}

      {:error, :not_live} ->
        {:noreply,
         socket
         |> load_tab_with_stats(:reload)
         |> put_flash(:error, "The session did not answer in time. Try again.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not dismiss. Try again.")}
    end
  end

  def handle_event("answer_decision_ask", %{"id" => id, "choice" => choice} = params, socket) do
    case OnticWeb.ThreadGuard.answer_decision(id, choice, params["note"]) do
      {:ok, hold} ->
        toast = OnticWeb.Live.Shell.decision_flash(hold.answer, %{id: hold.id})
        OnticWeb.Live.Shell.flash(:info, toast)
        {:noreply, load_tab_with_stats(socket, :reload)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not save that decision. Try again.")}
    end
  end

  def handle_event("pm-undo", %{"id" => id}, socket) do
    socket =
      case Commitment.undo(socket.assigns.project, id) do
        {:ok, row} ->
          Commitment.broadcast(row.project_id)
          put_flash(socket, :info, Commitment.receipt(row))

        _changed ->
          put_flash(
            socket,
            :error,
            "The instruction changed. Check the ticket before trying again."
          )
      end

    {:noreply, load_tab_with_stats(socket, :reload)}
  end

  def handle_event("retry_commitment", %{"id" => id}, socket) do
    _ = OnticWeb.ThreadGuard.retry_commitment(id)
    {:noreply, load_tab_with_stats(socket, :reload)}
  end

  def handle_event("resolve_commitment", %{"id" => id}, socket) do
    _ = OnticWeb.ThreadGuard.resolve_commitment(id, :done)
    {:noreply, load_tab_with_stats(socket, :reload)}
  end

  # /prs has the buttons for one that a linked machine watches.
  def handle_event("open_pr_details", %{"id" => id}, socket) do
    if Enum.any?(socket.assigns.linked_work.pr_groups, &(&1.id == id)) do
      {:noreply, push_navigate(socket, to: ~p"/prs?#{[item: id]}")}
    else
      group =
        OnticWeb.PrWatchView.load_detail(id) ||
          find_project_pr_group(socket.assigns[:project_work], id)

      {:noreply, assign(socket, pr_detail_id: id, pr_detail_group: group)}
    end
  end

  def handle_event("remote_" <> action, %{"instance" => name, "ticket" => ref}, socket)
      when action in ~w(stop start_now) do
    if name in socket.assigns.linked_work.machines,
      do: {:noreply, OnticWeb.WorkerCards.operate(socket, name, action, ref)},
      else: {:noreply, socket}
  end

  def handle_event("close_pr_details", _params, socket) do
    {:noreply, assign(socket, pr_detail_id: nil, pr_detail_group: nil)}
  end

  def handle_event("check_now_pr_watch", %{"id" => id}, socket) do
    case Ontic.PrWatcher.check_now_watch(id) do
      :ok ->
        {:noreply, put_flash(socket, :info, "Check queued.")}

      {:error, :not_active} ->
        {:noreply,
         socket
         |> load_tab_with_stats(:reload)
         |> put_flash(:error, "That pull request watch is no longer active.")}

      {:error, :no_account} ->
        {:noreply, put_flash(socket, :error, "No GitHub account is set for that domain.")}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The check was not queued. " <> Ontic.Reason.words(reason, "A PR check")
         )}
    end
  end

  def handle_event("stop_pr_watch", %{"id" => id}, socket) do
    case Ontic.PrWatcher.stop(id) do
      {:ok, _watch} ->
        {:noreply,
         socket
         |> load_tab_with_stats(:reload)
         |> put_flash(:info, "Stopped watching.")}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> load_tab_with_stats(:reload)
         |> put_flash(:error, "That pull request watch was already stopped.")}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Ontic still watches it. " <> Ontic.Reason.words(reason, "Ending a PR watch")
         )}
    end
  end

  defp picked(%{"import" => %{"files" => names}}) when is_list(names), do: names
  defp picked(_params), do: []

  # The question fields whose text differs from what is saved, by number.
  defp drafts(texts, questions) do
    for {key, text} <- texts,
        {n, ""} <- [Integer.parse(key)],
        text != saved_text(questions[n]),
        into: %{},
        do: {n, text}
  end

  defp saved_text(nil), do: ""
  defp saved_text(question), do: question.text

  @impl Phoenix.LiveView
  def handle_async(key, result, %{assigns: %{live_action: :remote}} = socket),
    do: Linked.handle_async(key, result, socket)

  def handle_async({:remote, _action, _instance, _ref} = asked, answer, socket),
    do: OnticWeb.WorkerCards.result(asked, answer, socket)

  def handle_async({:load_tab, token}, {:ok, {tab_key, payload}}, socket) do
    view = socket.private.project_view

    if view.tab_token == token and view.tab_key == tab_key do
      {:noreply,
       socket
       |> put_private(:project_pin_refs, nil)
       |> assign(tab_error: nil)
       |> apply_tab_payload(payload)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:load_tab, _token}, {:exit, :shutdown}, socket), do: {:noreply, socket}

  def handle_async({:load_tab, _token}, {:exit, {:shutdown, _reason}}, socket),
    do: {:noreply, socket}

  def handle_async({:load_tab, token}, {:exit, reason}, socket) do
    if socket.private.project_view.tab_token == token do
      Logger.warning(
        "Could not load tab #{inspect(socket.assigns[:tab])} for project #{socket.assigns.project.slug}: #{inspect(reason)}"
      )

      failure = %{
        what: "Loading project tab",
        error: "Could not load this tab. Try reloading.",
        at: DateTime.utc_now(),
        records: [{"project", socket.assigns.project.slug}],
        modules: ["OnticWeb.ProjectLive"]
      }

      {:noreply,
       socket
       |> assign(loading?: false, tab_error: failure)
       |> put_flash(:error, "Could not load this tab. Try reloading.")}
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:impact, id, ref},
        response,
        %{assigns: %{tab: "truth", project: %{id: id}, truth: %{impact: :loading} = truth}} =
          socket
      ) do
    result =
      with {:ok, report} when is_map(report) <- response,
           true <- List.keymember?(truth.revisions, ref, 0) do
        report
      else
        _ -> :stale
      end

    {:noreply, assign(socket, :truth, %{truth | impact: result})}
  end

  def handle_async({:impact, _, _}, _, socket), do: {:noreply, socket}

  def handle_async(
        {:starter, path, _token} = request,
        result,
        %{assigns: %{starter: request}} = socket
      ) do
    case result do
      {:ok, {:ok, %{workdir: ^path} = project, items}} ->
        next_decision(socket, project, items)

      {:ok, {:error, reason}} ->
        {:noreply, assign(socket, starter: {:failed, reason})}

      other ->
        {:noreply, assign(socket, starter: {:failed, other})}
    end
  end

  def handle_async({:starter, _, _}, _result, socket), do: {:noreply, socket}

  def handle_async(:downloads, {:ok, result}, %{assigns: %{tab: "handover"}} = socket) do
    {:noreply, socket |> assign(downloads_pending: false) |> put_downloads(result)}
  end

  def handle_async(:downloads, {:exit, _reason}, %{assigns: %{tab: "handover"}} = socket) do
    {:noreply,
     socket
     |> assign(downloads_pending: false)
     |> put_downloads({:error, "Could not read Downloads. Check Downloads again."})}
  end

  def handle_async(:bw_check, {:ok, {unlisted, missing}}, %{assigns: %{tab: tab}} = socket)
      when tab in ["handover", "backfill"] do
    {:noreply, assign(socket, hs_unlisted: unlisted, hs_no_board: missing)}
  end

  def handle_async(
        {:backfill_tab, _name} = name,
        result,
        %{assigns: %{tab: "backfill"}} = socket
      ),
      do: BackfillTab.handle_async(name, result, socket)

  def handle_async({:backfill_tab, _name}, _result, socket), do: {:noreply, socket}

  def handle_async(key, _result, socket) when key in [:downloads, :bw_check],
    do: {:noreply, socket}

  def handle_async({kind, _instance} = key, result, socket)
      when kind in [:project_offer, :set_up_project],
      do: {:noreply, SetUp.answered(socket, key, result)}

  def handle_async({:ask_there, _pm, _said, _before, _text} = asked, result, socket),
    do: {:noreply, AskThere.answered(socket, asked, result)}

  def handle_async({:make_lead, instance}, result, socket),
    do: {:noreply, socket |> Leading.given(instance, result) |> assign_leads()}

  def handle_async({:move_pm, machine}, result, %{assigns: %{project: project}} = socket) do
    socket = assign(socket, lead_busy: false)

    case result do
      {:ok, {:ok, project}} ->
        {:noreply,
         socket
         |> FactsLine.await_next(machine)
         |> saved(project, :info, "Saved. The PM runs on #{machine} now.")}

      _not_moved ->
        reason = with {:ok, {:error, reason}} <- result, do: reason
        why = Leading.failed(reason, machine)
        {:noreply, saved(socket, project, :error, "Saved, but the PM did not move. #{why}")}
    end
  end

  # The other machine took this one's pin, or gave a newer one, which the ledger's notice brings.
  def handle_async({:tell_lead, _instance}, _result, socket), do: {:noreply, socket}

  def handle_async({:draft_offer, instance}, result, socket),
    do: {:noreply, SetUp.draft_answered(socket, instance, result)}

  # The other ticked machines come after the PM's own, so that none of them makes a second PM.
  def handle_async({:new_pm_there, machine, project}, result, socket) do
    case result do
      {:ok, {:ok, project, note}} ->
        said = ["Created #{project.name}. Its PM runs on #{machine}.", note]
        socket = put_flash(socket, :info, said |> Enum.reject(&is_nil/1) |> Enum.join(" "))
        {:noreply, set_up_ticked(socket, project)}

      _not_there ->
        reason = with {:ok, {:error, reason}} <- result, do: reason
        why = Leading.failed(reason, machine)
        text = "Created #{project.name}, but its PM did not start on #{machine}. #{why}"
        {:noreply, saved(socket, project, :error, text)}
    end
  end

  # The project here stands either way. Its page asks the machine again and has the button.
  def handle_async({:set_up_new, instance, slug}, result, socket) do
    {socket, say} = SetUp.new_answered(socket, instance, result)
    said = Enum.reject([Phoenix.Flash.get(socket.assigns.flash, :error), say], &is_nil/1)
    socket = if say, do: put_flash(socket, :error, Enum.join(said, " ")), else: socket

    if socket.assigns.set_up_waits == [],
      do: {:noreply, push_navigate(socket, to: "/projects/" <> slug)},
      else: {:noreply, socket}
  end

  def handle_async({:new_thread_there, _instance}, {:ok, {:ok, path}}, socket),
    do: {:noreply, push_navigate(socket, to: path)}

  def handle_async({:new_thread_there, instance}, result, socket) do
    reason = with {:ok, {:error, reason}} <- result, do: reason

    {:noreply,
     socket
     |> update(:starting, &MapSet.delete(&1, instance))
     |> put_flash(:error, Linked.not_started(reason, instance))}
  end

  def handle_async(:import, {:ok, {:ok, archive}}, socket) do
    n = length(archive.files)

    {:noreply,
     socket
     |> assign(importing: false, picked: [])
     |> put_flash(
       :info,
       "Imported #{n} #{if(n == 1, do: "file", else: "files")}. Ontic keeps them read-only."
     )
     |> load_show()}
  end

  def handle_async(:import, {:ok, {:error, error}}, socket) do
    {:noreply, assign(socket, importing: false, archive_error: Archive.message(error))}
  end

  def handle_async(:import, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket,
       importing: false,
       archive_error: "The import stopped and imported nothing. Try again."
     )}
  end

  def handle_async(
        {:fact_history, ref, _token},
        {:ok, {ref, history}},
        %{assigns: %{fact_ref: ref, panel: %{}}} = socket
      ),
      do: {:noreply, update(socket, :panel, &%{&1 | history: history})}

  def handle_async({:fact_history, _ref, _token}, {:exit, :shutdown}, socket),
    do: {:noreply, socket}

  def handle_async({:fact_history, _ref, _token}, {:exit, {:shutdown, _reason}}, socket),
    do: {:noreply, socket}

  def handle_async(
        {:fact_history, ref, _token},
        {:exit, reason},
        %{assigns: %{fact_ref: ref, panel: %{fact: fact}}} = socket
      ) do
    error = OnticWeb.ThreadLive.Thread.reason_word(reason)
    Logger.warning("Could not load history for fact #{fact.ref}: #{error}")

    failure = %{
      what: "Loading fact history",
      error: error,
      at: DateTime.utc_now(),
      records: [{"fact", fact.ref}, {"project", socket.assigns.project.slug}],
      modules: ["OnticWeb.ProjectLive", "OnticWeb.ProjectLive.Facts"]
    }

    {:noreply, update(socket, :panel, &%{&1 | history: failure})}
  end

  def handle_async({:fact_history, _ref, _token}, _result, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_info(message, %{assigns: %{live_action: :remote}} = socket),
    do: Linked.handle_info(message, socket)

  def handle_info({:ledger_changed, notice}, %{assigns: %{live_action: :show}} = socket) do
    %{change_id: id, tables: tables} = notice
    own = socket.private.project_view.last_own_change_id
    # The accounts topic carries other projects' changes too.
    mine? =
      socket.assigns.project.id in Map.get(notice, :project_ids, [socket.assigns.project.id])

    relevant =
      (mine? and Enum.any?(tables, &(&1 in @fact_tables))) or
        (mine? and socket.assigns.tab in ["handover", "backfill"] and
           Enum.any?(tables, &(&1 in @handover_tables))) or
        (mine? and socket.assigns.tab == "work" and
           Enum.any?(
             tables,
             &(&1 in ~w(workers sessions holds pending_items pm_commitments pm_proposals agent_promises))
           )) or
        (socket.assigns.tab == "accounts" and "accounts" in tables)

    if id != own and relevant do
      case socket.private[:project_refresh] do
        {token, timer, pending} ->
          {:noreply,
           put_private(socket, :project_refresh, {token, timer, Enum.uniq(pending ++ tables)})}

        nil ->
          token = make_ref()
          timer = Process.send_after(self(), {:project_refresh, token}, @refresh_ms)
          {:noreply, put_private(socket, :project_refresh, {token, timer, tables})}
      end
    else
      {:noreply, socket}
    end
  end

  # Ticket changes redraw the Overview's board counts and the Board tab,
  # once per 200 ms burst.
  def handle_info({:bw_tickets_changed, _path, _ids, _sha}, socket),
    do: {:noreply, arm_bw(socket)}

  def handle_info({:bw_board_state, _path, _state}, socket), do: {:noreply, arm_bw(socket)}

  def handle_info({:bw_refresh, token}, socket) do
    case socket.private[:bw_refresh] do
      {^token, _timer} ->
        socket = put_private(socket, :bw_refresh, nil)

        socket =
          case socket.assigns do
            %{tab: "tickets"} ->
              OnticWeb.ProjectLive.Tickets.refresh(socket)

            %{tab: "overview", ticket_boards: boards} ->
              assign(socket, board_summary: board_summary(boards))

            _other ->
              socket
          end

        {:noreply, socket}

      _stale ->
        {:noreply, socket}
    end
  end

  def handle_info({:project_refresh, token}, socket) do
    case socket.private[:project_refresh] do
      {^token, timer, tables} ->
        Process.cancel_timer(timer)
        socket = put_private(socket, :project_refresh, nil)
        if "nodes" in tables, do: OnticWeb.ArtifactsDrawer.refresh()
        socket = if "projects" in tables, do: reload_project(socket), else: socket
        socket = load_show(socket, :keep_review)

        case socket.assigns.panel do
          %{fact: %{retired_at: %DateTime{}}, now_ref: ref} when is_binary(ref) ->
            {:noreply, push_patch(socket, to: href(socket.assigns, %{"fact" => ref}))}

          _panel ->
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:fact_toast_expired, id}, socket) do
    case socket.assigns.fact_toast do
      %{id: ^id} -> {:noreply, assign(socket, fact_toast: nil)}
      _other -> {:noreply, socket}
    end
  end

  def handle_info({:handover, message}, socket), do: HandoverTab.handle_info(message, socket)

  def handle_info({:backfill_tab, message}, %{assigns: %{tab: "backfill"}} = socket),
    do: BackfillTab.handle_info(message, socket)

  def handle_info({:repos_catalog_updated, _count}, %{assigns: %{live_action: :index}} = socket),
    do: {:noreply, load_catalog(socket)}

  def handle_info({:domain_focus_changed, focus}, %{assigns: %{live_action: :index}} = socket),
    do: {:noreply, socket |> assign(domain: focus_domain(focus)) |> assign_index_view()}

  def handle_info(:fleet_refreshed, %{assigns: %{live_action: :index}} = socket),
    do:
      {:noreply,
       socket
       |> assign(peer_projects: Linked.only_there(Remote.projects()))
       |> assign_index_view()
       |> put_led()}

  def handle_info(
        :fleet_refreshed,
        %{assigns: %{live_action: :show, project: project}} = socket
      ),
      do: {:noreply, put_peers(socket, project)}

  def handle_info(
        {:fact_sync, machine},
        %{assigns: %{live_action: :show, project: project}} = socket
      ),
      do: {:noreply, FactsLine.heard(socket, project, machine)}

  def handle_info({:set_up_ask, key}, %{assigns: %{live_action: :new}} = socket),
    do: {:noreply, SetUp.ask_draft(socket, key)}

  def handle_info({:pr_watch, target}, %{assigns: %{live_action: :show, tab: "work"}} = socket) do
    if project_pr_relevant?(socket.assigns, target),
      do: {:noreply, load_tab_with_stats(socket, :reload)},
      else: {:noreply, socket}
  end

  def handle_info({:pin_toast_expired, id}, socket) do
    case socket.assigns[:pin_toast] do
      %{id: ^id} -> {:noreply, assign(socket, pin_toast: nil)}
      _other -> {:noreply, socket}
    end
  end

  def handle_info({:archive_toast_expired, id}, socket) do
    case socket.assigns[:archive_toast] do
      %{id: ^id} -> {:noreply, assign(socket, archive_toast: nil)}
      _other -> {:noreply, socket}
    end
  end

  def handle_info({:fact_author, :close}, socket) do
    {:noreply, assign(socket, author_sheet: nil)}
  end

  def handle_info({:fact_author, {:saved, payload}}, socket) do
    text = if payload.mode == :decision, do: "Added decision.", else: "Added fact."

    socket =
      socket
      |> assign(author_sheet: nil)
      |> author_toast(text, payload)
      |> load_show()

    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp project_pr_relevant?(assigns, {kind, ref} = target) do
    work = assigns[:project_work] || %{}
    groups = work[:pr_groups] || []
    lead = assigns[:lead]
    project = assigns[:project]
    target_key = "#{kind}:#{ref}"

    already_shown? =
      Enum.any?(groups, fn g ->
        Enum.any?(g.watchers, &(&1.target_key == target_key))
      end)

    direct_member? =
      case {kind, ref} do
        {:agent, id} ->
          (lead && lead.id == id) || (project && project.lead_agent_id == id)

        {:thread, id} ->
          if is_binary(id) and project do
            Ontic.Repo.exists?(
              from t in Ontic.Threads.Thread,
                where: t.id == ^id and t.project_id == ^project.id
            )
          else
            false
          end

        {:worker, ticket_ref} ->
          workers = (work[:active_workers] || []) ++ (work[:recent_workers] || [])
          Enum.any?(workers, &(&1.worker.ticket_ref == ticket_ref))

        _ ->
          false
      end

    already_shown? or direct_member? or
      OnticWeb.PrWatchView.target_watches_repo?(target, project && project.repo_key)
  end

  defp project_pr_relevant?(_assigns, _target), do: false

  defp find_project_pr_group(%{pr_groups: groups}, id) when is_list(groups) do
    Enum.find(groups, fn g -> g.id == id or id in g.watch_ids end)
  end

  defp find_project_pr_group(_work, _id), do: nil

  defp arm_bw(%{assigns: %{live_action: :show}} = socket) do
    if socket.private[:bw_refresh] do
      socket
    else
      token = make_ref()

      put_private(
        socket,
        :bw_refresh,
        {token, Process.send_after(self(), {:bw_refresh, token}, @refresh_ms)}
      )
    end
  end

  defp arm_bw(socket), do: socket

  defp reload_project(socket) do
    project = Projects.get(socket.assigns.project.id, as: :owner) || socket.assigns.project

    socket
    |> assign(project: project, handover?: Handover.handover?(project))
    |> assign_leads()
  end

  defp assign_leads(socket), do: assign(socket, leads(socket.assigns.project))

  defp patch_after_write(socket, ref, mode \\ :keep_review) do
    socket = put_private(socket, :project_view, %{socket.private.project_view | dirty?: mode})
    push_patch(socket, to: href(socket.assigns, %{"fact" => ref}))
  end

  defp own_change(socket, id) do
    put_private(socket, :project_view, %{socket.private.project_view | last_own_change_id: id})
  end

  defp pin(socket, pinned?, mode) do
    project = socket.assigns.project

    case Projects.update(:owner, project, %{rail_pinned: pinned?}) do
      {:ok, project} when mode == :toast ->
        id = System.unique_integer([:positive])
        Process.send_after(self(), {:pin_toast_expired, id}, @toast_ms)

        text =
          if pinned?,
            do: "Pinned #{project.name} to the sidebar.",
            else: "Unpinned #{project.name} from the sidebar."

        assign(socket, project: project, pin_toast: %{id: id, text: text, undo: not pinned?})

      {:ok, project} ->
        socket |> assign(project: project, pin_toast: nil) |> put_flash(:info, "Undone.")

      error ->
        refused(socket, error)
    end
  end

  defp next_decision(socket, project, []) do
    {:noreply,
     push_navigate(assign(socket, :starter, nil), to: ~p"/projects/#{project.slug}?tab=tickets")}
  end

  defp next_decision(socket, project, items) do
    {:noreply,
     assign(socket,
       starter: %{
         token: Ecto.UUID.generate(),
         project: project,
         items: items,
         form: nil,
         failed: false
       }
     )}
  end

  defp starter_board(assigns) do
    assigns =
      assign(assigns,
        pending?: match?({:starter, _, _}, assigns.starter),
        failed: with({:failed, reason} <- assigns.starter, do: board_message(reason))
      )

    ~H"""
    <section id="starter-board" class="grid min-w-0 gap-2">
      <%= if is_map(@starter) do %>
        <% item = hd(@starter.items) %>
        <h3 class="text-body font-semibold text-ink">Keep this project decision?</h3>
        <p class="text-meta text-graphite wrap-anywhere">
          {item.file} at line {item.line} · {String.slice(item.commit, 0, 10)}
        </p>
        <p class="text-body text-ink wrap-anywhere">{item.text}</p>
        <.refusal :if={@starter.failed} id="decision-refused">
          Could not save this decision. Check the text or skip it.
        </.refusal>
        <.form
          :if={@starter.form}
          for={@starter.form}
          id="decision-edit"
          class="grid gap-2"
          phx-submit="keep-decision"
        >
          <input type="hidden" name="suggestion" value={@starter.token} />
          <.input
            field={@starter.form[:text]}
            type="textarea"
            label="Decision"
            required
            maxlength="1000"
          />
          <div class="flex flex-wrap gap-2">
            <.button id="decision-save" size="sm" type="submit" phx-disable-with="Saving">
              Keep edit
            </.button>
            <.button
              id="decision-cancel"
              size="sm"
              intent={:tertiary}
              type="button"
              phx-click="cancel-decision-edit"
              phx-value-suggestion={@starter.token}
            >
              Cancel
            </.button>
          </div>
        </.form>
        <div class="flex flex-wrap gap-2">
          <.button
            :if={!@starter.form}
            id="decision-keep"
            size="sm"
            phx-click="keep-decision"
            phx-value-suggestion={@starter.token}
          >
            Keep
          </.button>
          <.button
            :if={!@starter.form}
            id="decision-change"
            size="sm"
            intent={:tertiary}
            phx-click="edit-decision"
            phx-value-suggestion={@starter.token}
          >
            Edit
          </.button>
          <.button
            id="decision-skip"
            size="sm"
            intent={:tertiary}
            phx-click="skip-decision"
            phx-value-suggestion={@starter.token}
          >
            Skip
          </.button>
        </div>
      <% else %>
        <p class="text-meta text-graphite">
          Ontic uses or creates a local beadwork branch without switching your checkout. An existing local board stays available offline.
          Without a local board, Ontic uses a private board if the checkout is read-only, your Git identity is missing, or a remote is unreachable and no other remote has a board.
        </p>
        <.failure
          :if={is_binary(@failed)}
          id="local-board-failure"
          failure={%{what: "Add board", error: @failed, modules: ["Ontic.Bw.Provision"]}}
        >
          {@failed}
        </.failure>
        <.button id="add-local-board" phx-click="add-local-board" disabled={@pending?}>
          {if @pending?, do: "Adding board", else: "Add repo and local board"}
        </.button>
      <% end %>
    </section>
    """
  end

  # Why no board was attached, with the way out where the owner has one.
  defp board_message(:missing_bundle),
    do: "Beadwork is missing or cannot run. Reinstall Ontic and try again."

  defp board_message(:git_unavailable),
    do: "Git is not installed on this machine. Install it, then add the board."

  defp board_message(:no_commit),
    do: "Git found no commit in this repo. Make its first commit, then add the board."

  defp board_message(:stale_repo),
    do: "This repo moved or changed since the list loaded. Refresh the list and review it again."

  defp board_message({:tracked_elsewhere, %Project{name: name, workdir: path}}),
    do: "#{name} already tracks this repo in #{path || "another folder"}. Add the board there."

  defp board_message(:tracking_failed),
    do:
      "This repo's beadwork branch does not match its remote's. Fix the branch with git, then add the board."

  defp board_message(:invalid_board),
    do: "This repo has a beadwork branch, but bw cannot read a board in it."

  defp board_message(:invalid_repo),
    do: "This folder is not the top folder of a git repo. Review the top folder."

  defp board_message(reason) when reason in [:seed_failed, :companion_failed],
    do: "bw could not make a board for this repo. The Operator finds out why."

  defp board_message({:domain_mismatch, _project} = reason), do: repo_message({:error, reason})
  defp board_message(:domain_mismatch), do: repo_message({:error, :domain_mismatch})
  defp board_message(text) when is_binary(text), do: text

  defp board_message(reason) do
    Logger.warning("Could not attach a board: #{inspect(reason)}")
    "Could not attach the board. Ontic's log on this machine has the reason."
  end

  defp repo_message({:error, :unknown_repo}),
    do: "Ontic no longer lists that repo. Refresh the list, or review the repo by its folder."

  defp repo_message({:error, {:domain_mismatch, %Project{name: name}}}),
    do:
      "#{name} already works in this folder in the other domain. Open it and change its domain first."

  defp repo_message({:error, :domain_mismatch}),
    do: "That repo's domain changed since the list loaded. Refresh the list and try again."

  # Any login of either domain would do, so this machine has none at all.
  defp repo_message({:error, {:no_allowed_profile, _domain}}),
    do: OnticWeb.Live.Shell.thread_error(:no_agent)

  defp repo_message({:error, {:domain_rule, reason}}), do: reason

  defp repo_message({:error, {:led_elsewhere, machine}}),
    do:
      "The PM of this project runs on #{machine}. Chat with it there, or pick Run the PM here on the project page."

  defp repo_message(_error), do: message(:failed)

  defp handle_progress(:transcript, entry, socket) do
    if entry.done?, do: store(socket, entry), else: {:noreply, socket}
  end

  defp store(socket, entry) do
    project = socket.assigns.project

    result =
      consume_uploaded_entry(socket, entry, fn %{path: path, sha256: sha256} ->
        {:ok, Uploads.store(:owner, project, path, entry.client_name, sha256: sha256)}
      end)

    case result do
      {:ok, %{upload: upload}} ->
        {:noreply, socket |> put_flash(:info, uploaded(upload)) |> load_show()}

      {:error, :enospc} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The disk is full, so #{entry.client_name} was not saved. Free some space, then upload it again."
         )}

      {:error, _reason} ->
        {:noreply,
         put_flash(socket, :error, "Could not save #{entry.client_name}. Upload it again.")}
    end
  end

  defp uploaded(upload) do
    if Ontic.Sources.readable?(upload.path),
      do: "Uploaded #{upload.name}.",
      else:
        "Uploaded #{upload.name}. Ontic can't read this kind of file, so it finds no facts in it."
  end

  ## Writes

  defp save(socket, nil, changeset) do
    lead = Ecto.Changeset.get_field(changeset, :lead_agent_id)

    # Each write is its own change, in order: the project, then its new
    # manager, then the Handover items. A manager that could not be made
    # leaves the project standing and says why on its page.
    with {:ok, project} <- Projects.create(:owner, Form.create_attrs(changeset)),
         {:ok, project} <- set_lead(project, lead),
         there = new_pm_there(socket.assigns),
         pm = new_pm(project, is_nil(there) and Form.create_pm?(changeset)),
         {:ok, _items} <- Handover.open_items(:owner, project) do
      if there,
        do: {:noreply, SetUp.run_pm(socket, project, there)},
        else: {:noreply, socket |> new_pm_flash(project, pm) |> set_up_ticked(project)}
    else
      {:error, %Ecto.Changeset{} = error} -> {:noreply, refuse_form(socket, changeset, error)}
      {:error, reason} -> {:noreply, assign(socket, form_error: message(reason))}
    end
  end

  defp save(%{assigns: %{lead_busy: true}} = socket, _project, _changeset), do: {:noreply, socket}

  defp save(socket, project, changeset) do
    with {:ok, project} <- update(project, Form.changes(project, changeset)),
         {:ok, _items} <- Handover.open_items(:owner, project) do
      {:noreply, move_pm(socket, project)}
    else
      {:error, %Ecto.Changeset{} = error} ->
        {:noreply, refuse_form(socket, changeset, error)}

      {:error, reason} ->
        {:noreply, assign(socket, form_error: message(reason))}
    end
  end

  # The project's page opens once every ticked machine answered.
  defp set_up_ticked(socket, project) do
    case SetUp.run_ticked(socket, project) do
      {true, socket} -> socket
      {false, socket} -> push_navigate(socket, to: "/projects/" <> project.slug)
    end
  end

  defp update(project, changes) when changes == %{}, do: {:ok, project}
  defp update(project, changes), do: Projects.update(:owner, project, changes)

  # The machine is saved last, by the move the project page has too.
  defp move_pm(%{assigns: %{pm_on: machine} = assigns} = socket, project) do
    cond do
      not moves_pm?(assigns) ->
        saved(socket, project, :info, "Saved.")

      machine == Ontic.Instances.name() ->
        case LeadPin.take(project) do
          {:ok, project} ->
            FactSync.soon()

            socket
            |> FactsLine.await_next(assigns.pm_today)
            |> saved(project, :info, "Saved. The PM runs on #{machine} now.")

          {:error, why} ->
            saved(socket, project, :error, "Saved, but the PM did not move. #{why}")
        end

      true ->
        socket
        |> assign(project: project, lead_busy: true)
        |> start_async({:move_pm, machine}, fn -> Remote.take_lead(machine, project) end)
    end
  end

  defp saved(socket, project, kind, text),
    do: socket |> put_flash(kind, text) |> push_navigate(to: "/projects/" <> project.slug)

  defp new_pm(_project, false), do: :none

  # A project whose PM runs on a linked machine needs none here.
  defp new_pm(project, true) do
    with {:error, {:led_elsewhere, machine}} <- Lead.ensure(:owner, project), do: {:on, machine}
  end

  defp new_pm_flash(socket, _project, :none), do: socket

  defp new_pm_flash(socket, project, {:ok, pm}),
    do: put_flash(socket, :info, "Created #{project.name} with #{pm.name} as its PM.")

  defp new_pm_flash(socket, project, {:on, machine}),
    do: put_flash(socket, :info, "Created #{project.name}. Its PM runs on #{machine}.")

  defp new_pm_flash(socket, project, {:error, reason}) do
    Logger.warning("project form: no PM for #{project.slug}: #{inspect(reason)}")

    why =
      case reason do
        {:no_allowed_profile, _domain} ->
          OnticWeb.Live.Shell.thread_error(:no_agent)

        _other ->
          "Making it failed."
      end

    put_flash(
      socket,
      :error,
      "Created #{project.name}, but not its PM. #{why}"
    )
  end

  defp set_lead(project, nil), do: {:ok, project}
  defp set_lead(project, ""), do: {:ok, project}
  defp set_lead(project, lead), do: Projects.update(:owner, project, %{lead_agent_id: lead})

  defp refuse_form(socket, changeset, %Ecto.Changeset{errors: errors}) do
    changeset =
      Enum.reduce(errors, changeset, fn
        {:slug, {_msg, opts}}, cs ->
          if opts[:constraint] == :unique,
            do: Ecto.Changeset.add_error(cs, :slug, "Another project has this short name"),
            else: cs

        {field, {msg, _opts}}, cs ->
          Ecto.Changeset.add_error(cs, field, msg)
      end)

    put_form(socket, Map.put(changeset, :action, :insert))
  end

  defp fact(ref) do
    case Ontology.get(ref, as: :owner) do
      {:ok, %Ontic.Ontology.Fact{} = fact} -> {:ok, fact}
      _ -> {:error, :unknown_fact}
    end
  end

  defp check_project(fact, project) do
    if fact.project_id == project.id or
         (fact.predicate != "agreement" and
            Enum.any?(Projects.node_ids(project), &(&1 in [fact.subject_id, fact.object_node_id]))) do
      :ok
    else
      {:error, :foreign_fact}
    end
  end

  defp change_value(%{predicate: "agreement"} = fact, %{value: value}),
    do: Ontology.revise_agreement(:owner, fact, value)

  defp change_value(fact, new), do: Ontology.correct(:owner, fact.id, new)

  defp retire_value(%{predicate: "agreement"} = fact),
    do: Ontology.revise_agreement(:owner, fact, :retire)

  defp retire_value(fact), do: Ontology.retract(:owner, fact.id)

  # The new object for a correction: the value, or a node of the old
  # object's kind with that name.
  defp corrected(%{object_node_id: nil}, value), do: {:ok, %{value: value}}

  defp corrected(%{object_node: old}, name) do
    with {:ok, node} <-
           Ontology.create_node(:owner, %{
             kind: old.kind_key,
             name: name,
             domain: old.domain,
             project_id: old.project_id
           }),
         do: {:ok, %{object_id: node.id}}
  end

  # Save correction and Override move the panel to the fact they leave
  # standing; their Undo moves it back to the fact the action started on.
  defp undo_ref(%{fact_toast: %{change_id: id, back: {shown, before}}, fact_ref: shown}, id),
    do: before

  defp undo_ref(_assigns, _change_id), do: nil

  # `back` is {ref the action opened, ref it started on}, for an action that
  # moves the panel to another fact.
  defp toast(socket, text, change_id, back \\ nil) do
    id = System.unique_integer([:positive])
    Process.send_after(self(), {:fact_toast_expired, id}, @toast_ms)

    socket
    |> own_change(change_id)
    |> assign(fact_toast: %{id: id, text: text, change_id: change_id, back: back})
  end

  defp author_toast(socket, text, %{undo_mode: :change, change_id: change_id})
       when is_binary(change_id),
       do: toast(socket, text, change_id)

  defp author_toast(socket, text, %{undo_mode: :retract, fact: %{id: fact_id}}) do
    id = System.unique_integer([:positive])
    Process.send_after(self(), {:fact_toast_expired, id}, @toast_ms)
    assign(socket, fact_toast: %{id: id, text: text, undo_fact_id: fact_id})
  end

  defp author_toast(socket, text, _payload), do: put_flash(socket, :info, text)

  defp save_project_autonomy(socket, project, autonomy_map) do
    case Projects.update_autonomy(:owner, project, autonomy_map) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(project: updated, autonomy_error: nil)
         |> put_flash(:info, "Saved autonomy settings.")}

      {:error, reason} when is_binary(reason) ->
        {:noreply, assign(socket, autonomy_error: reason)}

      {:error, _reason} ->
        {:noreply, assign(socket, autonomy_error: "Could not save autonomy settings.")}
    end
  end

  defp parse_allowlist(raw) when is_binary(raw) do
    raw
    |> String.split(~r/[\s,]+/, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp parse_allowlist(_other), do: []

  defp refused(socket, {:error, reason}), do: put_flash(socket, :error, message(reason))
  defp refused(socket, other), do: put_flash(socket, :error, message(other))

  defp message(:decision_changed),
    do: "This decision changed. Open the current decision and try again."

  defp message(:invalid_agreement),
    do: "Check the decision for secrets and shorten it before saving."

  defp message(:changed_since),
    do:
      "Undo did nothing because the fact changed again after that. Its History shows the newer change."

  defp message(:resolved), do: "That conflict is already resolved. Nothing changed."
  defp message(:blank), do: "Write the combined value first, or Cancel."

  defp message(:nothing_to_override), do: "There is no earlier value to put back."

  defp message(:foreign_fact), do: "Open this fact in its own project to edit it."

  defp message(:unknown_fact),
    do:
      "That fact was corrected or replaced since, so nothing changed. Its History shows the current value."

  defp message(:no_facts), do: "Nothing left to confirm."
  defp message({:domain_rule, reason}), do: reason
  defp message(_reason), do: "That did not work. Try again."

  ## Render

  @impl Phoenix.LiveView
  def render(%{live_action: :index} = assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page>
        <.page_head crumbs={@crumbs} title="Projects">
          <:actions>
            <.button id="refresh-repos" intent={:tertiary} phx-click="refresh-repos">
              <%= if @catalog_status && @catalog_status.refreshing? do %>
                <.spinner size="md" /> Refreshing
              <% else %>
                <.icon name="hero-arrow-path-mini" class="size-4" /> Refresh
              <% end %>
            </.button>
            <.button intent={:primary} id="new-project" navigate={~p"/projects/new"}>
              <.icon name="hero-plus-mini" class="size-4" /> New project
            </.button>
          </:actions>
          <:bar>
            <.icon_button
              id="new-project-bar"
              icon="hero-plus"
              label="New project"
              navigate={~p"/projects/new"}
            />
          </:bar>
        </.page_head>

        <div
          :if={@error}
          id="projects-error"
          role="alert"
          class="flex items-center gap-3 rounded-xl border border-line bg-raised px-4 py-3 shadow-hairline"
        >
          <.icon name="hero-exclamation-triangle-mini" class="size-4.5 text-stuck-ink" />
          <span class="flex-1 text-body-sm text-ink">{@error}</span>
          <.button id="projects-retry" size="sm" phx-click="retry">Retry</.button>
        </div>

        <.empty_state :if={is_nil(@error) and @empty?} id="projects-empty" icon="hero-folder">
          No projects yet.
        </.empty_state>

        <.form
          :if={@repo_picker}
          id="repo-picker"
          for={@repo_picker}
          phx-submit="choose-folder"
          class="mb-4 grid gap-2"
        >
          <.input
            field={@repo_picker[:folder]}
            label="Local Git folder"
            placeholder="/src/my-project"
            required
          />
          <.refusal :if={@folder_error} id="repo-folder-refusal">
            Choose a Git checkout by its full path outside private folders.
          </.refusal>
          <div>
            <.button type="submit" id="choose-folder" phx-disable-with="Checking folder">
              Review repo
            </.button>
          </div>
        </.form>

        <.repo_scan_failure
          :if={@catalog_status && (@catalog_status.root_errors != %{} or @catalog_status.error)}
          status={@catalog_status}
        />

        <form
          :if={is_nil(@error) and not @empty?}
          id="projects-filter"
          phx-change="filter"
          phx-submit="filter"
          class="mb-5 flex flex-col gap-2 desk:flex-row desk:items-center"
        >
          <.input
            bare
            type="search"
            id="projects-q"
            name="q"
            value={@q}
            size="sm"
            placeholder="Filter by name or folder"
            autocomplete="off"
            aria-label="Filter projects and repos"
            phx-debounce="150"
            class="max-desk:text-body desk:w-72"
          />
          <div class="flex flex-wrap items-center gap-2">
            <.segmented
              id="projects-domain"
              label="Domain"
              value={if(@domain, do: Atom.to_string(@domain), else: "all")}
              name="domain"
              on_pick="filter-domain"
              class={[OnticWeb.DomainFocus.mark_tints(), "max-desk:w-full"]}
              options={OnticWeb.DomainFocus.options()}
            />
            <.button
              id="projects-show-archived"
              type="button"
              intent={:tertiary}
              size="sm"
              pressed={@show_archived?}
              phx-click="toggle-archived"
              class="max-desk:hidden"
            >
              Show archived
              <.badge :if={@archived_projects != []} tone={:quiet}>
                {length(@archived_projects)}
              </.badge>
            </.button>
            <.button
              :if={@filtered?}
              type="button"
              intent={:tertiary}
              size="sm"
              id="clear-filters"
              phx-click="clear-filters"
            >
              Clear filters
            </.button>
          </div>
        </form>

        <.empty_state
          :if={
            @filtered? and @hidden > 0 and @shown_projects == [] and @repo_total == 0 and
              @shown_peers == [] and
              (not @show_archived? or @shown_archived == [])
          }
          id="projects-no-match"
          icon="hero-funnel"
        >
          Nothing matches these filters. {if @hidden == 1,
            do: "1 project or repo is hidden.",
            else: "#{@hidden} projects and repos are hidden."}
        </.empty_state>

        <section :if={@shown_projects != []} aria-labelledby="projects-h" class="mb-6">
          <h2 id="projects-h" class="mb-2 flex items-center gap-2 px-1 text-body font-semibold">
            Projects
            <.badge tone={:quiet}>{length(@shown_projects)}</.badge>
          </h2>
          <ul id="projects" class="flex flex-col gap-2 max-desk:gap-0">
            <.project_row
              :for={project <- @shown_projects}
              project={project}
              pm={@pms[project.id]}
              there={@led[project.id]}
            />
          </ul>
        </section>

        <section :if={@repos != []} aria-labelledby="repos-h">
          <h2 id="repos-h" class="mb-2 flex items-center gap-2 px-1 text-body font-semibold">
            Repos
            <.badge tone={:quiet}>{@repo_total}</.badge>
          </h2>
          <ul id="repos" class="flex flex-col gap-2 max-desk:gap-0">
            <%= for row <- @repos do %>
              <%= case row do %>
                <% {:project, project} -> %>
                  <.project_row
                    project={project}
                    pm={@pms[project.id]}
                    there={@led[project.id]}
                    chat
                  />
                <% {:repo, entry} -> %>
                  <.repo_row entry={entry} />
              <% end %>
            <% end %>
          </ul>
          <.button
            :if={length(@repos) < @repo_total}
            intent={:tertiary}
            id="repos-show-all"
            phx-click="show-all-repos"
            class="mt-2"
          >
            Show all {@repo_total} repos
          </.button>
        </section>
        <section
          :if={@show_archived?}
          id="projects-archived"
          aria-labelledby="projects-archived-h"
          class="mt-6"
        >
          <h2
            id="projects-archived-h"
            class="mb-2 flex items-center gap-2 px-1 text-body font-semibold"
          >
            Archived projects
            <.badge :if={@shown_archived != []} tone={:quiet}>{length(@shown_archived)}</.badge>
          </h2>
          <.empty_state
            :if={@shown_archived == []}
            id="projects-archived-empty"
            icon="hero-archive-box"
          >
            No archived projects.
          </.empty_state>
          <ul
            :if={@shown_archived != []}
            id="archived-projects"
            class="flex flex-col gap-2 max-desk:gap-0"
          >
            <.project_row
              :for={project <- @shown_archived}
              project={project}
              pm={@pms[project.id]}
              archived
            />
          </ul>
        </section>
        <.peer_projects projects={@shown_peers} />
        <%!-- The phone keeps the page's secondary actions in one row at the
             end of the list (docs/design/STYLE.md, Phone rows). --%>
        <div
          :if={is_nil(@error)}
          id="projects-phone-actions"
          class="mt-6 flex flex-wrap items-center gap-2 desk:hidden"
        >
          <.button
            :if={not @empty?}
            id="projects-show-archived-phone"
            type="button"
            intent={:tertiary}
            pressed={@show_archived?}
            phx-click="toggle-archived"
          >
            Show archived
            <.badge :if={@archived_projects != []} tone={:quiet}>
              {length(@archived_projects)}
            </.badge>
          </.button>
          <.button id="refresh-repos-phone" intent={:tertiary} phx-click="refresh-repos">
            <%= if @catalog_status && @catalog_status.refreshing? do %>
              <.spinner size="md" /> Refreshing
            <% else %>
              <.icon name="hero-arrow-path-mini" class="size-4" /> Refresh
            <% end %>
          </.button>
        </div>
      </.page>
      <.repo_sheet
        :if={@repo_sheet}
        sheet={@repo_sheet}
        attached={is_map(@starter)}
        close={~p"/projects"}
      >
        <.starter_board starter={@starter} />
      </.repo_sheet>
      <:toast>
        <.toast
          :if={@archive_toast}
          id="archive-project-toast"
          undo="undo-archive-project"
          undo_value={%{id: @archive_toast.project_id}}
          dismiss="dismiss-archive-toast"
        >
          Archived {@archive_toast.name}.
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end

  def render(%{live_action: :remote} = assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <Linked.page_body {assigns} />
    </Layouts.app>
    """
  end

  def render(%{live_action: action} = assigns) when action in [:new, :edit] do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page>
        <.page_head
          crumbs={@crumbs}
          title={if(@project, do: "Edit #{@project.name}", else: "New project")}
        />

        <.form
          for={@form}
          id="project-form"
          phx-change="validate"
          phx-submit="save"
          class="flex flex-col gap-2 rounded-xl border border-line bg-raised px-5 pt-5 pb-4 shadow-hairline"
        >
          <.input field={@form[:name]} id="project-name" label="Name" autocomplete="off" />
          <.input
            field={@form[:slug]}
            id="project-slug"
            label="Short name"
            autocomplete="off"
          />
          <p class="-mt-1 mb-2 text-meta text-graphite">
            The project's address is /projects/{@form[:slug].value || "short-name"}.{if @project,
              do: " A new one breaks old links. Files stay where they are."}
          </p>
          <.input
            field={@form[:description]}
            id="project-description"
            type="textarea"
            rows="3"
            label="Description"
            placeholder="What the project is for, in a sentence or two"
            maxlength={Ontic.Projects.Project.description_max()}
          />
          <div class="grid gap-x-4 sm:grid-cols-2">
            <.picker
              field={@form[:kind]}
              id="project-kind"
              label="Kind"
              options={[{"Unit", "unit"}, {"Initiative", "initiative"}, {"Program", "program"}]}
            />
            <.picker
              field={@form[:domain]}
              id="project-domain"
              label="Domain"
              options={[{"Work", "work"}, {"Personal", "personal"}]}
            />
          </div>
          <.picker
            field={@form[:lead_agent_id]}
            id="project-lead"
            label="PM"
            prompt={if(@project, do: "No PM")}
            value={if(@new_pm, do: elem(Form.new_pm_option(), 1), else: @form[:lead_agent_id].value)}
            options={lead_options(@project, @agents)}
          />
          <p :if={@new_pm} id="project-new-pm-note" class="-mt-1 mb-2 text-meta text-graphite">
            Creates {new_pm_name(@form[:name].value)}{if(new_pm_there(assigns), do: " on " <> @pm_on)} with the project.
          </p>
          <.picker
            :if={@pm_machines != [] and (@project != nil or SetUp.leads(assigns) == [])}
            id="project-pm-machine"
            name="pm_machine"
            label="The PM runs on"
            prompt={if(is_nil(@pm_today), do: "Not picked yet")}
            value={@pm_on}
            options={for(machine <- @pm_machines, do: {machine, machine})}
          />
          <p
            :if={
              @project != nil and @pm_machines != [] and (is_nil(@pm_today) or @pm_on != @pm_today)
            }
            id="project-pm-move"
            class="-mt-1 mb-2 text-meta text-graphite"
          >
            <%= cond do %>
              <% is_nil(@pm_on) -> %>
                Each machine keeps its own PM until you pick one.
              <% is_nil(@pm_today) -> %>
                The PM on {@pm_on} runs the project. Any other one then starts nothing on its own.
              <% true -> %>
                The PM on {@pm_on} takes over. The one on {@pm_today} then starts nothing on its own.
            <% end %>
          </p>
          <.picker
            field={@form[:parent_id]}
            id="project-parent"
            label="Part of"
            prompt="No parent project"
            options={@parents}
          />
          <.input
            field={@form[:workdir]}
            id="project-workdir"
            label="Working folder"
            placeholder="An absolute path on this machine"
            autocomplete="off"
          />
          <.refusal :if={@workdir_refusal} id="workdir-refusal" class="-mt-1 mb-2">
            {@workdir_refusal}
          </.refusal>
          <.input
            field={@form[:handover_from]}
            id="project-handover"
            label="Takes over from"
            placeholder="An old fleet agent, such as triage-chief"
            autocomplete="off"
          />
          <p class="-mt-1 mb-2 text-meta text-graphite">
            Adds a Handover tab for moving this agent's work into Ontic.
          </p>
          <.new_project_places
            :if={is_nil(@project)}
            places={SetUp.rows(assigns, new_pm_there(assigns))}
            leads={SetUp.leads(assigns)}
            ticked={@set_up_ticked}
          />
          <p :if={@form_error} id="form-error" role="alert" class="text-body-sm text-stuck-ink">
            {@form_error}
          </p>
          <div class="mt-2 flex items-center justify-end gap-2 border-t border-line pt-4">
            <.button
              intent={:tertiary}
              id="project-cancel"
              navigate={if(@project, do: "/projects/" <> @project.slug, else: ~p"/projects")}
            >
              Cancel
            </.button>
            <.button
              intent={:primary}
              type="submit"
              id="project-submit"
              disabled={not @ready or @lead_busy or @set_up_waits != []}
            >
              {cond do
                @lead_busy -> "Moving the PM to " <> @pm_on
                @project -> "Save changes"
                @set_up_waits != [] -> "Setting up on " <> Enum.join(@set_up_waits, " and ")
                true -> "Create project"
              end}
            </.button>
          </div>
        </.form>
        <section
          :if={@project}
          id="project-archive-card"
          aria-labelledby="project-archive-h"
          class="mt-6 flex flex-wrap items-center justify-between gap-3 rounded-xl border border-line bg-raised px-5 py-4 shadow-hairline"
        >
          <div class="min-w-0 flex-1">
            <h2 id="project-archive-h" class="text-body font-semibold text-ink">
              {if @project.archived_at, do: "Archived project", else: "Archive project"}
            </h2>
            <p class="mt-0.5 text-meta text-graphite">
              {if @project.archived_at,
                do: "This project is hidden from active lists. Restore it to bring it back.",
                else:
                  "Hides this project from active lists and the sidebar. Facts and threads stay intact."}
            </p>
          </div>
          <.button
            :if={is_nil(@project.archived_at)}
            id="archive-project"
            type="button"
            intent={:secondary}
            size="sm"
            phx-click="archive-project"
          >
            <.icon name="hero-archive-box-mini" class="size-4" /> Archive project
          </.button>
          <.button
            :if={not is_nil(@project.archived_at)}
            id="restore-project"
            type="button"
            intent={:recovery}
            size="sm"
            phx-click="unarchive-project"
          >
            Restore project
          </.button>
        </section>
      </.page>
      <:toast>
        <.toast
          :if={@archive_toast}
          id="archive-project-toast"
          undo="undo-archive-project"
          undo_value={%{id: @archive_toast.project_id}}
          dismiss="dismiss-archive-toast"
        >
          Archived {@archive_toast.name}.
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <:overlays>
        <.live_component
          module={OnticWeb.ArtifactsDrawer}
          id="artifacts-drawer"
          of={{:project, @project}}
        />
        <.live_component
          :if={@author_sheet}
          module={FactAuthorSheet}
          id="fact-author-sheet"
          mode={@author_sheet.mode}
          project_id={@author_sheet.project_id}
          reset_token={@author_sheet.reset_token}
          default_domain={@project.domain}
          projects={@author_sheet.projects}
        />
      </:overlays>
      <form id="upload-form" phx-change="validate-upload" phx-submit="validate-upload" class="sr-only">
        <.live_file_input upload={@uploads.transcript} />
      </form>
      <.page width={:work}>
        <.project_head
          project={@project}
          lead={@lead}
          chat={@lead_chat}
          machines={Machines.read(assigns)}
          facts={
            FactsLine.read(
              @fact_standing,
              if(@led_there, do: 0, else: @stats["conflict"] || 0),
              @facts_kept
            )
          }
          crumbs={@crumbs}
          upload_ref={@uploads.transcript.ref}
        />
        <.upload_list upload={@uploads.transcript} />
        <%!-- What a tab loads stands under the tabs, so they never move under the pointer. --%>
        <.project_tabs base={"/projects/" <> @project.slug} tab={@tab} handover={@handover?} />
        <.project_threads
          :if={@tab == "overview" && not @loading?}
          lead={@lead}
          rows={
            @open_threads
            |> thread_rows(@threads, @peer_threads, @lead, @domain_focus)
            |> Enum.reject(&(&1.path == lead_path(@lead_chat)))
          }
          archived={@archived_threads}
          show_archived={@show_archived}
          show_all={@show_all_threads}
        />
        <div :if={not @loading? and @reviewing?} class="mb-4">
          <.stats_row stats={@stats} base={"/projects/" <> @project.slug} />
        </div>
        <details
          :if={
            not @loading? and not @reviewing? and @tab == "overview" and
              Enum.any?(Facts.reviews(), &(@stats[&1] > 0))
          }
          class="mb-4"
        >
          <summary class="min-h-(--o-hit) cursor-pointer py-3 text-meta font-semibold text-ink-2">
            Review sources and changes
          </summary>
          <.stats_row stats={@stats} base={"/projects/" <> @project.slug} />
        </details>

        <%= cond do %>
          <% @loading? -> %>
            <div
              id="project-tab-loading"
              class="flex items-center gap-2 py-8 text-body-sm text-graphite"
            >
              <.spinner size="sm" /> Loading
            </div>
          <% @tab_error -> %>
            <.failure id="project-tab-failure" failure={@tab_error}>
              {@tab_error.error}
            </.failure>
          <% @tab == "work" -> %>
            <OnticWeb.Components.ThreadTrustComponents.project_work_tab
              :if={assigns[:project_work]}
              project={@project}
              work={@project_work}
              linked={@linked_work}
              now={DateTime.utc_now()}
            />
          <% @tab == "tickets" -> %>
            <div
              :if={
                @project.repo_key &&
                  (@bwt.boards == [] or @bwt.setup_incomplete? or not is_nil(@starter))
              }
              class="mb-6"
            >
              <.starter_board starter={@starter} />
            </div>
            <OnticWeb.ProjectLive.BoardsThere.line there={@boards_there} />
            <OnticWeb.ProjectLive.Tickets.tab bwt={@bwt} project={@project} />
            <OnticWeb.ProjectLive.BoardsThere.tab there={@boards_there} />
          <% @tab == "worktrees" -> %>
            <.not_listed
              id="project-worktrees-not-listed"
              what="Worktrees"
              machines={@linked_work.machines}
              class="mb-3"
            />
            <OnticWeb.ProjectLive.Worktrees.tab wt={@wt} project={@project} lead={@lead} />
          <% @tab == "accounts" -> %>
            <OnticWeb.ProjectLive.People.tab ppl={@ppl} project={@project} />
          <% @tab == "backfill" -> %>
            <BackfillTab.tab
              project={@project}
              pm={AskThere.pm(assigns)}
              stats={@stats}
              scan={@bf_scan}
              selected={@bf_selected}
              import={@bf_import}
              importing={@bf_importing}
              archive={@bf_archive}
              estimate={@bf_estimate}
              kind={@bf_kind}
              value={@bf_value}
              source_error={@bf_source_error}
              resolving={@bf_resolving}
              list={@hs_list}
              run={@hs_run}
              failed_at={@hs_failed_at}
              unlisted={@hs_unlisted}
              no_board={@hs_no_board}
              digest={@hs_digest}
              now={@hs_now}
              target={@hs_target}
              harness={@bf_harness}
              pending={@bf_pending}
            />
          <% @tab == "handover" -> %>
            <HandoverTab.tab
              project={@project}
              lead={@lead_chat || @lead}
              elsewhere?={@led_there != nil}
              pm={AskThere.pm(assigns)}
              stats={@stats}
              questions={@questions}
              typed={@typed}
              drafts={@drafts}
              downloads={@downloads}
              downloads_pending={@downloads_pending}
              downloads_error={@downloads_error}
              picked={@picked}
              archive={@archive}
              archive_error={@archive_error}
              importing={@importing}
              list={@hs_list}
              run={@hs_run}
              failed_at={@hs_failed_at}
              unlisted={@hs_unlisted}
              no_board={@hs_no_board}
              digest={@hs_digest}
              missed={@hs_missed}
              missed_text={@hs_missed_text}
              acceptance_revision={@hs_acceptance_revision}
              now={@hs_now}
              target={@hs_target}
            />
          <% true -> %>
            <%!-- With the sync on, the line about the facts in the head says how they stand. --%>
            <.not_listed
              :if={!FactSync.on?()}
              id="project-facts-not-listed"
              what="Facts and decisions"
              machines={@linked_work.machines}
              class="mb-3"
            />
            <.project_columns single={@reviewing? and is_nil(@panel)}>
              <%= cond do %>
                <% @tab == "truth" and not is_nil(@truth) -> %>
                  <Truth.tab
                    truth={@truth}
                    links={@truth_links}
                    project={@project}
                    stats={@stats}
                    base={"/projects/" <> @project.slug}
                    panel={@panel}
                    ref={@fact_ref}
                    rows={@streams.truth_rows}
                  />
                <% @tab == "timeline" -> %>
                  <.timeline
                    entries={@streams.timeline}
                    empty={@timeline_empty?}
                    more={@timeline_more?}
                    base={"/projects/" <> @project.slug}
                  />
                <% @reviewing? -> %>
                  <.review_list
                    rows={@review_rows}
                    batch={@review_batch}
                    review={@review}
                    source_label={@source_label}
                    clear={href(assigns, %{"review" => nil, "source" => nil, "fact" => nil})}
                    total={@review_total}
                    more={@review_more?}
                  />
                <% true -> %>
                  <.overview
                    project={@project}
                    lead={@lead_chat || @lead}
                    board={@board}
                    misaligned={@misaligned?}
                    ticket_boards={@ticket_boards}
                    board_summary={@board_summary}
                    sections={@sections}
                    sources={@sources}
                    sources_total={@sources_total}
                    count={@stats["total"]}
                    base={"/projects/" <> @project.slug}
                    autonomy_error={@autonomy_error}
                  />
              <% end %>
              <:aside>
                <.row_context id="project-ctx" ctx={@ctx} />
                <.fact_panel
                  :if={@panel}
                  panel={@panel}
                  close={href(assigns, %{"fact" => nil})}
                  correcting={@correcting}
                  combining={@combining}
                />
              </:aside>
            </.project_columns>
        <% end %>
      </.page>
      <% pr_detail_group =
        @pr_detail_group ||
          if assigns[:pr_detail_id] && assigns[:project_work] do
            find_project_pr_group(assigns.project_work, @pr_detail_id)
          end %>
      <OnticWeb.Components.PrComponents.pr_details_drawer
        :if={pr_detail_group}
        group={pr_detail_group}
        now={DateTime.utc_now()}
        close="close_pr_details"
        on_check_now="check_now_pr_watch"
        on_edit_wake={nil}
        on_stop="stop_pr_watch"
        page={"/projects/" <> @project.slug}
      />
      <:toast>
        <.fact_toast toast={@fact_toast} />
        <OnticWeb.HandoverComponents.hs_toast toast={@hs_toast} />
        <.toast
          :if={@pin_toast}
          id="pin-toast"
          undo="pin-undo"
          undo_value={%{pinned: to_string(@pin_toast.undo)}}
          dismiss="dismiss-pin-toast"
        >
          {@pin_toast.text}
        </.toast>
        <.toast
          :if={@archive_toast}
          id="archive-project-toast"
          undo="undo-archive-project"
          undo_value={%{id: @archive_toast.project_id}}
          dismiss="dismiss-archive-toast"
        >
          Archived {@archive_toast.name}.
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end

  attr :entries, :any, required: true
  attr :empty, :boolean, required: true
  attr :more, :boolean, required: true
  attr :base, :string, required: true

  defp timeline(assigns) do
    ~H"""
    <.empty_state :if={@empty} id="timeline-empty" icon="hero-clock">
      No decisions or fact changes yet.
    </.empty_state>
    <%!-- The timeline reads as a transcript; facts and sources have their own menus. --%>
    <ol id="timeline" phx-update="stream" data-no-menu aria-labelledby="tab-timeline">
      <li :for={{id, entry} <- @entries} id={id} data-entry={entry.kind}>
        <%= case entry.kind do %>
          <% :month -> %>
            <h2 class="mt-4 mb-1 px-2 text-meta font-semibold text-graphite">
              {Calendar.strftime(entry.at, "%B %Y")}
            </h2>
          <% :visit -> %>
            <p
              id="timeline-visit"
              class="my-2 flex items-center gap-2 border-y border-line py-2 text-meta text-graphite"
            >
              <.icon name="hero-clock-mini" class="size-4 text-icon" /> You were here
            </p>
          <% kind -> %>
            <.link
              patch={@base <> "?" <> URI.encode_query(tab: "timeline", fact: entry.ref)}
              data-fact-ref={entry.ref}
              aria-current={entry.open && "true"}
              class={[
                current_bar(:row),
                "flex min-h-(--o-hit) items-center gap-2 rounded-md px-2 py-2 text-body-sm text-ink hover:bg-hover"
              ]}
            >
              <Glyphs.kind_glyph
                kind={if(kind == :decision, do: :decision, else: :note)}
                marks={entry.marks}
                class="size-4"
              />
              <span class="min-w-0 flex-1 wrap-break-word">
                <span :if={entry.action} class="mb-1 block text-caption text-graphite">
                  <.who actor={entry.actor}>
                    {entry.actor_name} {timeline_verb(entry.action)}
                  </.who>
                </span>
                {entry.statement}
              </span>
              <time
                datetime={DateTime.to_iso8601(entry.at)}
                class="shrink-0 text-caption text-graphite"
              >
                {Stamp.stamp(entry.at)}
              </time>
            </.link>
        <% end %>
      </li>
    </ol>
    <.button :if={@more} id="timeline-earlier" intent={:tertiary} phx-click="timeline-earlier">
      Show earlier
    </.button>
    """
  end

  defp timeline_verb(:confirmed), do: "confirmed"
  defp timeline_verb(:undid), do: "undid a change"

  attr :base, :string, required: true
  attr :tab, :string, required: true
  attr :handover, :boolean, required: true

  defp project_tabs(assigns) do
    assigns =
      assign(
        assigns,
        :tabs,
        [
          {"overview", "Overview", "hero-squares-2x2-mini", assigns.base},
          {"work", "Work", "hero-cpu-chip-mini", assigns.base <> "?tab=work"},
          {"tickets", "Board", "hero-rectangle-stack-mini", assigns.base <> "?tab=tickets"},
          {"truth", "Decisions", "hero-map-mini", assigns.base <> "?tab=truth"},
          {"timeline", "Timeline", "hero-clock-mini", assigns.base <> "?tab=timeline"},
          {"worktrees", "Worktrees", "hero-share-mini", assigns.base <> "?tab=worktrees"},
          {"accounts", "Accounts", "hero-user-group-mini", assigns.base <> "?tab=accounts"}
        ] ++
          if(assigns.handover,
            do: [
              {"handover", "Handover", "hero-arrows-right-left-mini",
               assigns.base <> "?tab=handover"}
            ],
            else: [
              {"backfill", "Backfill", "hero-arrow-down-tray-mini",
               assigns.base <> "?tab=backfill"}
            ]
          )
      )

    ~H"""
    <Tabs.strip tabs={@tabs} tab={@tab} />
    """
  end

  attr :project, :map, required: true
  attr :board, :map, default: nil
  attr :misaligned, :boolean, default: false
  attr :ticket_boards, :list, required: true
  attr :board_summary, :map, default: nil
  attr :sections, :list, required: true
  attr :sources, :list, required: true
  attr :count, :integer, required: true
  attr :lead, :map, default: nil
  attr :sources_total, :integer, required: true
  attr :base, :string, required: true
  attr :autonomy_error, :string, default: nil

  defp overview(assigns) do
    eff = Autonomy.effective(assigns.project, nil)
    active_autonomy = Enum.count(Autonomy.boolean_keys(), &(eff[&1] == true))
    assigns = assign(assigns, :active_autonomy, active_autonomy)

    ~H"""
    <div id="project-memory-actions" class="mb-4 flex flex-wrap items-center gap-2">
      <.button
        id="project-add-fact"
        intent={:secondary}
        size="sm"
        phx-click="open-author"
        phx-value-mode="fact"
      >
        <.icon name="hero-plus-mini" class="size-4" /> Add fact
      </.button>
      <.button
        id="project-add-decision"
        intent={:tertiary}
        size="sm"
        phx-click="open-author"
        phx-value-mode="decision"
      >
        <.icon name="hero-plus-mini" class="size-4" /> Add decision
      </.button>
      <a
        href="#project-autonomy"
        id="project-autonomy-jump"
        class="inline-flex min-h-(--o-hit) items-center gap-1.5 rounded-md px-2 text-meta font-medium text-ink-2 hover:bg-hover hover:text-ink desk:min-h-(--o-control-sm)"
      >
        <.lamp
          id="project-overview-autonomy-lamp"
          kind={if(@active_autonomy > 0, do: "live", else: "quiet")}
          variant={:text}
        >
          {if @active_autonomy > 0, do: "Autonomy active", else: "Drafts only"}
        </.lamp>
        <.badge :if={@active_autonomy > 0} id="project-overview-autonomy-count" tone={:quiet}>
          {@active_autonomy}
        </.badge>
        <.icon name="hero-arrow-down-mini" class="size-3.5 text-icon" />
      </a>
      <.button
        id="project-open-memory"
        intent={:tertiary}
        size="sm"
        navigate={~p"/memory?project=#{@project.id}"}
        class="ml-auto"
      >
        Browse all memory
      </.button>
    </div>
    <div
      :if={@ticket_boards != [] or @board}
      id="project-board"
      class="mb-4 flex flex-wrap items-center gap-x-4 gap-y-1"
    >
      <%!-- Each board reads as its mark, its name (a link to its tickets on
      /tickets) and its counts; one button opens the project's Board tab. --%>
      <nav
        :if={@ticket_boards != []}
        id="project-board-tickets"
        aria-label="Board tickets"
        class="flex flex-wrap items-center gap-x-4 gap-y-1"
      >
        <span :for={board <- @ticket_boards} class="inline-flex min-w-0 items-center gap-2">
          <.link
            id={"project-board-" <> board.slug}
            navigate={~p"/tickets?#{%{board: board.slug}}"}
            aria-label={"All " <> board.name <> " tickets"}
            class="inline-flex min-h-(--o-control-sm) min-w-0 items-center gap-1.5 text-meta font-semibold text-ink underline underline-offset-2 max-desk:min-h-(--o-hit)"
          >
            <OnticWeb.Glyphs.kind_glyph kind={:ticket} class="size-4 shrink-0" />
            <span class="wrap-anywhere">{board.name}</span>
          </.link>
          <span
            :if={@board_summary}
            id={"project-board-summary-" <> board.slug}
            class="text-meta text-graphite"
          >
            {OnticWeb.ProjectLive.Tickets.counts_text(@board_summary.by_board[board.slug])}
          </span>
        </span>
      </nav>
      <.button
        :if={@ticket_boards != []}
        id="project-board-view-tickets"
        patch={@base <> "?tab=tickets"}
        size="sm"
      >
        Open board
      </.button>
      <.button
        :if={match?(%{state: :unlisted}, @board)}
        id="add-board"
        size="sm"
        phx-click="add-board"
      >
        <.icon name="hero-plus-mini" class="size-4" /> Add board
      </.button>
      <span
        :if={match?(%{state: :listed, board: %{configured?: false}}, @board)}
        class="inline-flex items-center gap-2 text-body-sm text-ink-2"
      >
        <.switch
          id="watch-on-home"
          on={@board.board.watch_on_home}
          label="Watch on Home"
          phx-click="watch-on-home"
        />
        <span aria-hidden="true">Watch on Home</span>
      </span>
    </div>
    <div
      :if={@misaligned}
      id="align-card"
      class="mb-4 flex flex-col gap-2 desk:flex-row desk:items-center"
    >
      <.refusal id="align-refusal" class="flex-1">
        This repo's board is personal, but {@project.name} is a work project, so {@lead.name} can't read
        its tickets on a work profile.
      </.refusal>
      <.button id="align-personal" phx-click="align-personal" class="shrink-0">
        Move project and PM to personal
      </.button>
    </div>
    <.project_autonomy_card project={@project} error={@autonomy_error} />
    <.empty_state
      :if={@count == 0}
      id="overview-empty"
      icon="hero-document-text"
      class={["wrap-anywhere", @sources != [] && "mb-6"]}
    >
      {cond do
        @lead -> "No facts yet. Upload a transcript, or ask #{@lead.name} to add what it knows."
        true -> "No facts yet. Upload a transcript, or chat with its PM."
      end}
    </.empty_state>
    <.row_menus
      :if={@count > 0 or @sources != []}
      id="overview"
      rows="[id^=fact-row-], [id^=source-row-]"
      class="block"
    >
      <.section
        :for={section <- @sections}
        id={section.id}
        title={section.title}
        glyph={section_glyph(section.id)}
      >
        <.fact_row
          :for={row <- section.facts}
          :key={row.fact.ref}
          fact={row.fact}
          statement={row.statement}
          glyph={row.glyph}
          sub={row.sub}
          href={row.href}
          open={row.open}
          changed_by={row.changed_by}
        />
        <.button
          :if={section.id == "decisions"}
          id="view-all-decisions"
          patch={@base <> "?tab=truth"}
          intent={:tertiary}
          size="sm"
          class="self-start"
        >
          View all
        </.button>
        <.button
          :if={length(section.facts) < section.total}
          id={"section-more-" <> section.id}
          phx-click="section-more"
          phx-value-section={section.id}
          intent={:secondary}
          class="self-start m-2"
        >
          Show {Facts.section_page()} more
        </.button>
      </.section>
      <.section
        :if={@sources != []}
        id="sources"
        title="Sources"
        glyph={:source}
        count={@sources_total}
      >
        <.source_row
          :for={%{source: source, count: n, label: label} <- @sources}
          :key={source.id}
          source={source}
          label={label}
          count={n}
          href={@base <> "?source=" <> source.id}
        />
        <.button
          :if={length(@sources) < @sources_total}
          id="sources-more"
          phx-click="sources-more"
          intent={:secondary}
          class="self-start m-2"
        >
          Show {Facts.sources_limit()} more
        </.button>
      </.section>
    </.row_menus>
    """
  end

  @autonomy_boolean_keys Autonomy.boolean_keys()

  @autonomy_groups [
    {"Slack",
     [
       {"slack_reply", "Reply in Slack threads"},
       {"slack_post", "Post top-level Slack messages"},
       {"slack_react_mark", "Add reactions and mark read"}
     ]},
    {"Jira",
     [
       {"jira_comment", "Comment on Jira issues"},
       {"jira_transition", "Transition Jira issues"},
       {"jira_edit", "Create and edit Jira issues"}
     ]},
    {"Coordination",
     [
       {"cross_domain", "Cross domains without asking"},
       {"linked_messages", nil},
       {"routines_auto", "Start routines and commands without asking"},
       {"outside_agents", "Run outside agent CLIs in guarded mode"}
     ]}
  ]

  attr :project, :map, required: true
  attr :error, :string, default: nil

  defp project_autonomy_card(assigns) do
    eff = Autonomy.effective(assigns.project, nil)
    active_autonomy = Enum.count(@autonomy_boolean_keys, &(eff[&1] == true))

    allowlist_form =
      to_form(
        %{
          "slack_channels" => Enum.join(eff["slack_channels"], ", "),
          "jira_projects" => Enum.join(eff["jira_projects"], ", ")
        },
        as: :autonomy
      )

    assigns =
      assign(assigns,
        eff: eff,
        active_autonomy: active_autonomy,
        # The domain of the links that keep this project out.
        other: if(assigns.project.domain == :work, do: :personal, else: :work),
        groups: @autonomy_groups,
        allowlist_form: allowlist_form
      )

    ~H"""
    <section
      id="project-autonomy"
      aria-labelledby="project-autonomy-h"
      class="mb-6 scroll-mt-16 rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline"
    >
      <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
        <h2 id="project-autonomy-h" class="text-body font-semibold tracking-snug text-ink">
          Autonomy
        </h2>
        <div class="flex items-center gap-2">
          <%= if @active_autonomy > 0 do %>
            <.lamp id="project-autonomy-active" kind="live" variant={:pill}>
              Autonomy active
            </.lamp>
            <.badge id="project-autonomy-count" tone={:quiet}>{@active_autonomy}</.badge>
          <% else %>
            <.lamp id="project-autonomy-quiet" kind="quiet" variant={:text}>Drafts only</.lamp>
          <% end %>
        </div>
      </div>

      <.refusal :if={@error} id="project-autonomy-error" class="mb-3">{@error}</.refusal>

      <div class="grid gap-5">
        <div :for={{group_title, items} <- @groups}>
          <h3 class="mb-1.5 text-meta font-semibold text-graphite">{group_title}</h3>
          <ul class="divide-y divide-line">
            <li :for={{key, label} <- items} class="flex items-center justify-between gap-4 py-2">
              <span class="min-w-0 flex-1 text-body-sm text-ink">
                {label || Autonomy.link_label(@other)}
                <span :if={key == "linked_messages"} class="block text-meta text-graphite">
                  A linked machine that is only for {@other} then shows this project, its PM, its threads and its workers.
                  People and agents there read these threads and write to them.
                  You can answer its questions and approvals there.
                  Pictures and files you attach to a message can be opened on both machines.
                  Starting workers, tickets, memory and all other files stay closed.
                  Everything written in these threads can be read there, also what it says about other projects.
                </span>
              </span>
              <.switch
                id={"project-autonomy-" <> key}
                on={@eff[key] == true}
                label={label || Autonomy.link_label(@other)}
                phx-click="toggle-project-autonomy"
                phx-value-key={key}
              />
            </li>
          </ul>
        </div>
      </div>

      <.form
        for={@allowlist_form}
        id="project-autonomy-allowlists"
        phx-submit="save-project-autonomy-allowlists"
        class="mt-4 grid gap-3 border-t border-line pt-4 sm:grid-cols-2"
      >
        <.input
          id="project-autonomy-slack-channels"
          field={@allowlist_form[:slack_channels]}
          label="Slack channel IDs"
          placeholder="Blank allows any channel"
          autocomplete="off"
        />
        <.input
          id="project-autonomy-jira-projects"
          field={@allowlist_form[:jira_projects]}
          label="Jira project keys"
          placeholder="Blank allows any project"
          autocomplete="off"
        />
        <div class="flex items-center justify-end sm:col-span-2">
          <.button
            id="project-autonomy-save-allowlists"
            type="submit"
            intent={:secondary}
            size="sm"
            phx-disable-with="Saving"
          >
            Save allowlists
          </.button>
        </div>
      </.form>
    </section>
    """
  end

  defp section_glyph("reference"), do: :project
  defp section_glyph("attention"), do: :decision
  defp section_glyph("people"), do: :person
  defp section_glyph("decisions"), do: :decision
  defp section_glyph("tickets"), do: :ticket
  defp section_glyph("conversations"), do: :source
  defp section_glyph("artifacts"), do: :artifact
  defp section_glyph("agents"), do: :agent

  attr :single, :boolean, required: true
  slot :inner_block, required: true
  slot :aside, required: true

  defp project_columns(assigns) do
    ~H"""
    <%= if @single do %>
      {render_slot(@inner_block)}
      {render_slot(@aside)}
    <% else %>
      <div class="panel:flex panel:items-start panel:gap-6">
        <div class="min-w-0 flex-1">{render_slot(@inner_block)}</div>
        {render_slot(@aside)}
      </div>
    <% end %>
    """
  end

  attr :rows, :list, required: true
  attr :batch, :string, required: true
  attr :review, :string, default: nil
  attr :source_label, :string, default: nil
  attr :clear, :string, required: true
  attr :total, :integer, required: true
  attr :more, :boolean, required: true

  defp review_list(assigns) do
    ~H"""
    <section id="review-list" aria-labelledby="review-title">
      <div class="mb-3 flex flex-wrap items-center gap-2">
        <h2 id="review-title" class="text-body font-semibold tracking-snug">
          {review_title(@review, @source_label, @total)}
        </h2>
        <.link
          patch={@clear}
          id="review-clear"
          class="inline-flex min-h-(--o-control-sm) items-center rounded-md px-2 text-meta font-semibold text-ink-2 hover:bg-hover hover:text-ink"
        >
          Show all facts
        </.link>
        <.button
          :if={@review == "unreviewed" and @rows != []}
          id="confirm-these"
          phx-click="confirm-these"
          phx-value-batch={@batch}
          class="ml-auto"
        >
          <.icon name="hero-check-mini" class="size-4" /> Confirm these {length(@rows)}
        </.button>
      </div>
      <.row_menus
        :if={@rows != []}
        id="review-rows"
        rows="[id^=fact-row-]"
        class="flex flex-col gap-0.5 rounded-xl border border-line bg-raised p-1.5 shadow-hairline"
      >
        <.fact_row
          :for={row <- @rows}
          :key={row.fact.ref}
          fact={row.fact}
          statement={row.statement}
          glyph={row.glyph}
          sub={row.sub}
          href={row.href}
          open={row.open}
          changed_by={row.changed_by}
          review_context={@review}
        />
      </.row_menus>
      <.button :if={@more} id="review-more" phx-click="review-more" intent={:secondary} class="mt-3">
        Show {Facts.review_limit()} more
      </.button>
    </section>
    """
  end

  # The list's count leads its title: "12 unreviewed facts from #support-triage, Oct 18".
  # An empty list says so in its title alone: "No unreviewed facts".
  # `source` is the phrase Facts.sentence_label/1 builds.
  defp review_title(review, source, 0), do: review_empty(review, source)

  defp review_title(review, source, n) do
    noun = if n == 1, do: "fact", else: "facts"

    base =
      case review do
        "unreviewed" -> "#{n} unreviewed #{noun}"
        "conflict" -> "#{n} #{noun} in conflict"
        "changed" -> "#{n} #{noun} an agent changed"
        "gone" -> "#{n} #{noun} with a missing source"
        nil -> "#{n} #{noun}"
      end

    if source, do: "#{base} #{source}", else: base
  end

  defp review_empty(review, source) do
    base =
      case review do
        "unreviewed" -> "No unreviewed facts"
        "conflict" -> "No facts in conflict"
        "changed" -> "No facts an agent changed"
        "gone" -> "No facts with a missing source"
        nil -> "No facts"
      end

    if source, do: "#{base} #{source}", else: base
  end

  # The projects that only another machine has. Each opens its page there.
  attr :projects, :list, required: true

  defp peer_projects(assigns) do
    ~H"""
    <section :if={@projects != []} id="peer-projects" class="mt-6">
      <h2 class="mb-2 text-meta font-semibold text-graphite">On other machines</h2>
      <ul class="grid gap-1">
        <li :for={p <- @projects}>
          <.link
            id={"peer-project-row-" <> p.key}
            navigate={p.path}
            class="flex min-h-(--o-row) items-center gap-2.5 rounded-md px-2 py-1.5 hover:bg-hover max-desk:min-h-(--o-hit)"
          >
            <Glyphs.kind_glyph kind={:project} class="size-3.5 text-icon" />
            <span class="grid min-w-0 flex-1">
              <span class="truncate text-body-sm text-ink">{p.name}</span>
              <span :if={p.domain || p.pm} class="truncate text-meta text-graphite">
                {p.domain && OnticWeb.ProjectComponents.domain_label(p.domain) <> " project."}{p.pm &&
                  " PM: #{p.pm}."}
              </span>
            </span>
            <.instance_tag name={p.instance} class="shrink-0" />
            <.icon name="hero-chevron-right-mini" class="size-4 text-icon" />
          </.link>
        </li>
      </ul>
    </section>
    """
  end
end
