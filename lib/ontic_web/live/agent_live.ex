defmodule OnticWeb.AgentLive do
  @moduledoc """
  The agent pages (ontic.agents, ontic.domains.req.runs_on_grid):

    * `:index` at /agents lists chat agents first, then Templates (worker
      templates and system agents), each row `#agent-row-<slug>` linking to
      its page, and carries `#new-agent`. Under a domain focus other than
      All it hides the other domain's agents (an agent's project's domain,
      else personal on a personal profile) and says how many, with Show
      all. An agent's page opens from its link under any focus.
    * `:new` at /agents/new edits a draft definition with the same parts as
      an agent page; Create agent writes v1 through `Ontic.Agents.create/2`
      and opens the agent's page. Its Project select also offers a new
      project (ontic.agents.new_agent_inline_project): the draft then holds
      the project's name, domain and whether the agent leads it, the grid
      reads that domain, and Create agent checks the project and the agent
      before it writes the project, then the agent, then the lead.
    * `:show` at /agents/:slug shows the definition, the Runs on grid, the
      permission picker and every version newest first with its diff and
      Restore.

  Every change on an agent page saves at once as a new version through
  `Ontic.Agents.update/5` or `Ontic.Agents.restore_version/5` with the
  version the page loaded as `expected_version` and the owner as the actor.
  A save that lands reads "Saved as vN."; a stale one reads "Saved by
  someone else as vN. Reload." and keeps the unsaved instructions. While
  the instructions hold unsaved text, the field carries the dirty bar, the
  card head a "Not saved" lamp, and the form the LeaveGuard hook (app.js),
  which asks before a link, browser Back or a reload leaves the page while
  the field's text differs from its data-saved, the saved text.

  The skills and mcpd mounts pickers and the grid read what this machine
  has from `Ontic.HostCatalog`'s snapshot. A connected page asks for a scan
  when that snapshot is stale and redraws when one lands.

  The owner puts an agent on any profile the grid offers
  (`OnticWeb.AgentLive.Grid`). A save on one they turned off shows
  `Agents.update`'s reason and writes nothing.
  """
  use OnticWeb, :live_view

  import Ecto.Query, only: [from: 2]
  import OnticWeb.AgentComponents, except: [agent_row: 1]

  import OnticWeb.ShellComponents,
    only: [
      archived_agent: 2,
      badge: 1,
      focus_note: 1,
      lamp: 1,
      linked_machines: 0,
      not_listed: 1,
      page: 1,
      page_head: 1
    ]

  alias Ontic.{
    Agents,
    Autonomy,
    Domains,
    HostCatalog,
    Instances,
    Pending,
    Projects,
    Repo,
    Runtime,
    Schedules,
    Watches
  }

  require Logger
  alias Ontic.Agents.{Agent, Blueprints, Presence, Rest, Version}
  alias Ontic.Evals.Sweeps
  alias Ontic.Fleet.Store, as: FleetStore
  alias Ontic.Harness.Models
  alias Ontic.Ledger.Change
  alias Ontic.Projects.{Instance, Lead, Project}
  alias Ontic.Schedules.{Cadence, Schedule}
  alias Ontic.Watches.Watch
  alias OnticWeb.{AgentComponents, ChiefRest, DomainFocus}
  alias OnticWeb.Live.Shell
  alias OnticWeb.AgentLive.{Diff, Grid, Sent}

  @actor :owner
  @toast_ms 30_000
  @history_page_size 10
  @new_project "__new__"
  # What only the form of a new agent holds.
  @form_keys [
    :new_project?,
    :new_project_name,
    :new_project_domain,
    :make_lead?,
    :login_picked?
  ]
  @blueprint_icons %{
    "project_pm" => "hero-clipboard-document-check",
    "slack_jira_monitor" => "hero-inbox-stack",
    "pr_watchdog" => "hero-code-bracket-square",
    "research_analyst" => "hero-magnifying-glass",
    "worker_template" => "hero-wrench"
  }

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    loaded? = connected?(socket)

    # The pickers and the grid read what this machine has from the catalog's
    # last scan, and redraw when a scan this visit asked for lands.
    if loaded? do
      Phoenix.PubSub.subscribe(Ontic.PubSub, HostCatalog.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Schedules.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Watches.topic())
      # What its artifacts are stored on, for the pane.
      Phoenix.PubSub.subscribe(Ontic.PubSub, "nodes:global")
      HostCatalog.look()
    end

    {:ok,
     assign(socket,
       refusal: nil,
       loaded?: loaded?,
       show_loading?: false,
       agent: nil,
       version: nil,
       history: [],
       history_total: 0,
       history_more?: false,
       history_before_n: nil,
       host: HostCatalog.snapshot(),
       ctx: nil,
       loop_sheet: nil,
       show_archived?: false,
       archive_toast: nil,
       chief_rest: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    socket = apply_action(socket, socket.assigns.live_action, params)

    # Artifacts in an agent's menu on /agents lands with the pane open.
    if params["artifacts"] == "1" and socket.assigns.live_action == :show,
      do: {:noreply, OnticWeb.ArtifactsDrawer.open(socket)},
      else: {:noreply, socket}
  end

  defp apply_action(%{assigns: %{loaded?: false}} = socket, _action, _params), do: socket

  defp apply_action(socket, :index, _params) do
    {raw_agents, domains, projects} =
      Repo.read_many([
        fn -> Agents.list(include_archived: true) end,
        fn -> Domains.snapshot(nil) end,
        fn -> Projects.list(as: :owner, include_archived: true) end
      ])

    # The plain chat agent is no agent the owner edits: a New thread talks to it.
    agents = Enum.reject(raw_agents, &(&1.slug == Ontic.Threads.plain_slug()))
    {archived, active} = Enum.split_with(agents, & &1.archived_at)
    {chat, templates} = Enum.split_with(active, &(&1.kind == :chat))

    assign(socket,
      chat: chat,
      templates: templates,
      archived: archived,
      versions: Agents.current_versions(agents),
      domains: domains,
      projects: Map.new(projects, &{&1.id, &1}),
      picks: picks(agents)
    )
  end

  defp apply_action(socket, :new, _params) do
    {projects, agents, in_use} =
      Repo.read_many([
        fn -> Projects.list(as: :owner) end,
        &Agents.list/0,
        &Agents.active_profiles/0
      ])

    project = Enum.find(projects, &(&1.domain == :personal)) || List.first(projects)

    harness = if Runtime.Profiles.native?(), do: :codex, else: :claude

    draft = %{
      name: "",
      project_id: project && project.id,
      kind: :chat,
      instructions: "",
      tools: ["ontology.*", "status.*"],
      tools_off: [],
      skills: [],
      mcpd_mounts: [],
      builtin_tools: true,
      harness: harness,
      model: if(harness == :codex, do: Models.default_model(harness), else: "opus"),
      effort: nil,
      profile: nil,
      permission: if(Runtime.Profiles.native_policy?(harness), do: :ask, else: :run_free),
      autonomy: %{},
      blueprint_role: nil,
      default_instance: nil,
      new_project?: false,
      new_project_name: "",
      new_project_domain: :work,
      make_lead?: true,
      login_picked?: false
    }

    socket
    |> assign(
      projects: projects,
      live_picks: Map.values(picks(agents)),
      in_use: in_use,
      hosts: host_options(nil),
      draft: draft,
      browse: draft.harness,
      browse_model: nil,
      refusal: nil,
      new_project_error: nil
    )
    |> regrid()
  end

  defp apply_action(socket, :show, %{"slug" => slug}) do
    case Agents.get(slug) do
      nil ->
        socket
        |> put_flash(:error, "No agent matches that link.")
        |> push_navigate(to: ~p"/agents")

      agent ->
        host = socket.assigns.host

        socket
        |> assign(
          agent: agent,
          show_loading?: true,
          browse_model: nil,
          refusal: nil,
          loop_sheet: nil,
          chief_rest: nil
        )
        |> start_async(:load_agent, fn -> {agent.id, fetch_agent_detail(agent, host)} end)
    end
  end

  @impl Phoenix.LiveView
  def handle_async(:load_agent, {:ok, {agent_id, data}}, socket) do
    if socket.assigns[:agent] && socket.assigns.agent.id == agent_id do
      {:noreply,
       socket
       |> assign(data)
       |> assign(
         show_loading?: false,
         draft_instructions: data.version.instructions,
         browse: data.version.harness,
         browse_model: nil,
         refusal: nil,
         loop_sheet: nil
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:load_agent, {:exit, :shutdown}, socket), do: {:noreply, socket}
  def handle_async(:load_agent, {:exit, {:shutdown, _reason}}, socket), do: {:noreply, socket}

  def handle_async(:load_agent, {:exit, reason}, socket) do
    Logger.warning("Could not load agent detail: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(show_loading?: false)
     |> put_flash(:error, "Could not load this agent. Try reloading.")}
  end

  # The agent page's data: the agent and its current version, its project,
  # the grid rows, its icon and paginated versions newest first.
  defp fetch_agent_detail(agent, host) do
    {agents, version, project, in_use, {hist, more?, before_n}, total, pr_watch_count, routines,
     watches, sent} =
      Repo.read_many([
        &Agents.list/0,
        fn -> Agents.current_version(agent) end,
        fn -> agent.project_id && Projects.get(agent.project_id, as: :owner) end,
        &Agents.active_profiles/0,
        fn -> history_page(agent, nil, @history_page_size) end,
        fn -> history_count(agent) end,
        fn ->
          if(agent.kind == :chat, do: OnticWeb.PrWatchView.count_for_agent(agent.id), else: 0)
        end,
        fn -> agent_routines(agent) end,
        fn -> agent_watches(agent) end,
        fn -> Sent.load(agent.id) end
      ])

    rows = Grid.rows(project, in_use, host)

    %{
      agent: agent,
      version: version,
      project: project,
      in_use: in_use,
      hosts: host_options(version.default_instance),
      rows: rows,
      local_choices: local_choices(rows, version),
      pick: Map.get(picks(agents), agent.id),
      runs_on: runs(version),
      history: hist,
      history_total: max(total, length(hist)),
      history_more?: more?,
      history_before_n: before_n,
      open_diffs: %{},
      pr_watch_count: pr_watch_count,
      routines: routines,
      watches: watches,
      sent: sent,
      chiefs: chiefs(agent),
      paused: if(Rest.machine(agent), do: Rest.paused(agent))
    }
  end

  # The linked machines whose chief of staff the owner can use in place of this one.
  defp chiefs(agent), do: if(Rest.chief?(agent), do: Rest.machines(), else: [])

  defp load(socket, agent) do
    assign(socket, fetch_agent_detail(agent, socket.assigns.host))
  end

  defp archived_words(agent), do: archived_agent(agent.name, Presence.thread_count(agent))

  defp agent_routines(agent) do
    Repo.all(
      from s in Schedule,
        where: s.agent_id == ^agent.id and is_nil(s.deleted_at),
        order_by: [asc: s.inserted_at]
    )
  end

  defp agent_watches(agent) do
    Repo.all(
      from w in Watch,
        where:
          w.status in [:active, :paused] and
            ((w.target_type == :agent and w.target_id == ^agent.id) or
               w.created_by_agent_id == ^agent.id),
        order_by: [asc: w.next_run_at, asc: w.inserted_at]
    )
  end

  defp host_options(current_instance) do
    local = Instances.name()

    db_names =
      Repo.all(from i in Instance, order_by: [desc: i.self, asc: i.name], select: i.name)

    peer_names =
      FleetStore.list()
      |> Enum.map(& &1.name)

    names =
      ([local] ++
         db_names ++
         peer_names ++ Ontic.Instances.Config.host().known_hosts() ++ [current_instance])
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
      |> Enum.uniq()

    Enum.map(names, fn name ->
      if name == local, do: {"#{name} (this machine)", name}, else: {name, name}
    end)
  end

  defp history_count(agent) do
    Repo.aggregate(from(v in Version, where: v.agent_id == ^agent.id), :count)
  end

  defp history_page(agent, before_n, page_size) do
    query =
      from v in Version,
        where: v.agent_id == ^agent.id,
        order_by: [desc: v.n],
        limit: ^(page_size + 1),
        select: struct(v, [:n, :change_id, :inserted_at])

    query =
      if is_integer(before_n),
        do: from(v in query, where: v.n < ^before_n),
        else: query

    fetched = Repo.all(query)
    more? = length(fetched) > page_size
    versions = Enum.take(fetched, page_size)

    ids = versions |> Enum.map(& &1.change_id) |> Enum.reject(&is_nil/1)

    changes =
      if ids == [],
        do: %{},
        else: Map.new(Repo.all(from c in Change, where: c.id in ^ids), &{&1.id, &1})

    names = Agents.actor_names(Map.values(changes))
    rows = for version <- versions, do: history_row(version, changes[version.change_id], names)

    next_before_n =
      case List.last(versions) do
        nil -> before_n
        last -> last.n
      end

    {rows, more?, next_before_n}
  end

  defp history_row(version, change, names) do
    %{
      n: version.n,
      at: if(change, do: change.at, else: version.inserted_at),
      who: if(change, do: who(change, names), else: "Unknown"),
      what: what(change, version.n == 1)
    }
  end

  # A version's title from its change record: Created, "Restored v3", or
  # the fields it changed, read from rows stored with the agent's name too
  # ("Changed Triage PM: tools" reads "Changed tools"). With no record, no
  # title: the version number beside it says enough.
  defp what(_change, true), do: "Created"
  defp what(nil, _before), do: nil

  defp what(%Change{restores_ref: "agent_versions:" <> ref}, _before),
    do: "Restored v" <> (ref |> String.split(":") |> List.last())

  defp what(%Change{reason: reason}, _before),
    do: Regex.replace(~r/\AChanged .+?: /, reason, "Changed ")

  defp who(%Change{actor_kind: :agent, actor_id: id}, names),
    do: Map.get(names, id, "An agent")

  defp who(%Change{actor_kind: kind, actor_id: id}, _names), do: Pending.who({kind, id})

  defp grid_rows(%{assigns: assigns}),
    do: Grid.rows(assigns.project, assigns.in_use, assigns.host)

  # /agents/new: the grid for the draft's project, and a profile the rule
  # allows when the draft's no longer is. A new project is a stub with the
  # domain picked for it, so the grid draws what that domain allows.
  defp regrid(socket) do
    %{draft: draft, projects: projects, in_use: in_use, host: host} = socket.assigns

    project =
      if draft.new_project?,
        do: %Project{domain: draft.new_project_domain},
        else: Enum.find(projects, &(&1.id == draft.project_id))

    rows = Grid.rows(project, in_use, host)

    # The owner's own pick stays. Until they make one, the login follows the
    # project's domain.
    draft =
      if draft.login_picked? and Grid.allowed?(rows, draft.harness, draft.profile),
        do: draft,
        else: %{draft | profile: default_profile(rows, draft.harness, draft.profile, project)}

    socket |> assign(project: project, rows: rows) |> assign_profile(draft)
  end

  defp default_profile(rows, harness, profile, project) do
    rows = Enum.filter(rows, &(&1.key == harness))
    domain = Domains.snapshot_loaded(project).project_domain || :personal

    with {_harness, name} <- Grid.default_login(rows, {harness, profile}, domain), do: name
  end

  defp assign_profile(socket, draft) do
    choices = local_choices(socket.assigns.rows, draft)
    tools = Ontic.Mcp.Mounts.keep(draft.tools, choices)
    assign(socket, local_choices: choices, draft: %{draft | tools: tools})
  end

  defp local_choices(rows, definition) do
    if profile = profile_row(rows, definition),
      do: Ontic.Mcp.Mounts.choices(profile.domain_key || :work),
      else: []
  end

  defp profile_row(rows, definition) do
    rows
    |> Enum.find_value([], &(&1.key == definition.harness && &1.profiles))
    |> Enum.find(&(&1.name == definition.profile))
  end

  defp known_grant?(socket, "local." <> _ = grant), do: approved_local?(definition(socket), grant)

  defp known_grant?(socket, grant) do
    AgentComponents.known_tool?(grant) or
      Enum.any?(socket.assigns.host.mounts, &(&1.name == grant))
  end

  defp approved_local?(%{harness: harness, profile: profile}, grant) when is_binary(profile) do
    {harness, profile}
    |> Domains.domain_of()
    |> Ontic.Mcp.Mounts.choices()
    |> Enum.any?(&(&1.grant == grant))
  end

  defp approved_local?(_, _), do: false

  attr :tools, :list, required: true
  attr :choices, :list, required: true

  defp local_mounts(assigns) do
    assigns = assign(assigns, all?: "local.*" in assigns.tools)

    ~H"""
    <div id="local-mounts" class="mt-4 grid gap-2 border-t border-line pt-3">
      <h3 class="text-body-sm font-semibold">Local MCP servers</h3>
      <p class="text-meta text-graphite">
        <%= if @all? do %>
          All local reads are on. Remove local.* under Tools to choose individual reads.
        <% else %>
          Choose the reads this profile can use in new sessions.
        <% end %>
      </p>
      <div :for={item <- @choices} class="flex items-center justify-between gap-3">
        <div class="min-w-0 wrap-anywhere">
          <p class="text-body-sm font-medium">{item.server} · {item.tool}</p>
          <p class="text-meta text-graphite">
            {if item.transport == :http, do: "HTTP", else: "stdio"}
          </p>
        </div>
        <.switch
          id={("mount-" <> item.grant) |> String.replace(".", "-")}
          label={item.server <> " " <> item.tool}
          on={@all? or item.grant in @tools}
          disabled={@all?}
          phx-click="toggle_tool"
          phx-value-grant={item.grant}
        />
      </div>
    </div>
    """
  end

  # The definition the shared parts draw: the draft on /agents/new, the
  # current version on an agent page.
  defp definition(%{assigns: %{live_action: :new, draft: draft}}), do: draft
  defp definition(%{assigns: %{version: version}}), do: Version.definition(version)

  defp tools_off(%{assigns: %{live_action: :new, draft: draft}}), do: draft.tools_off
  defp tools_off(%{assigns: %{version: version}}), do: Agents.tools_off(version)

  # A change from the shared parts: on /agents/new it edits the draft, and
  # the grid shows the draft's harness; on an agent page it saves a version.
  # A refusal shows inside the card whose control was refused (`card`).
  defp login_picked(%{assigns: %{live_action: :new}} = socket),
    do: update(socket, :draft, &%{&1 | login_picked?: true})

  defp login_picked(socket), do: socket

  defp change(%{assigns: %{live_action: :new}} = socket, attrs, _card) do
    draft = Map.merge(socket.assigns.draft, attrs)
    socket = assign(socket, draft: draft, browse: draft.harness, browse_model: nil, refusal: nil)

    if Map.has_key?(attrs, :profile) or Map.has_key?(attrs, :harness),
      do: assign_profile(socket, draft),
      else: socket
  end

  defp change(socket, attrs, card), do: save(socket, attrs, card)

  defp restore(socket, k) do
    %{agent: agent} = socket.assigns

    Agents.restore_version(@actor, agent, k, agent.version)
    |> saved(socket, "history", fn n -> "Restored v#{k} as v#{n}." end)
  end

  # A chat agent's live session takes a permission once it saved as a new
  # version, as the thread's switch does (ontic.runtime.floor.live_permission).
  # A pick the save refused, a stale one, or one that saved nothing leaves the
  # session as it is. Only the canonical chat takes it: a project thread
  # keeps its own permission pick (Ontic.Threads).
  defp live_permission(
         %{
           assigns: %{
             live_action: :show,
             agent: %{kind: :chat} = agent,
             version: %{n: n, permission: permission}
           }
         } = socket,
         %{n: before},
         permission
       )
       when n != before do
    with id when is_binary(id) <- Runtime.lookup({:chat, agent.id}),
         do: Runtime.Session.set_permission(id, permission)

    socket
  end

  defp live_permission(socket, _before, _permission), do: socket

  defp save(socket, attrs, card) do
    %{agent: agent, version: agent_version} = socket.assigns
    target = Map.merge(definition(socket), attrs)

    attrs =
      if {target.harness, target.profile} != {agent_version.harness, agent_version.profile} do
        choices = local_choices(socket.assigns.rows, target)
        Map.put(attrs, :tools, Ontic.Mcp.Mounts.keep(target.tools, choices))
      else
        attrs
      end

    Agents.update(@actor, agent, attrs, agent.version)
    |> saved(socket, card, fn n -> "Saved as v#{n}." end)
  end

  defp saved({:ok, %{agent: agent, version: version}}, socket, "tools", receipt) do
    change = Repo.get(Change, version.change_id)
    history = [history_row(version, change, %{}) | socket.assigns.history]

    socket
    |> assign(
      agent: agent,
      version: version,
      history: history,
      history_total: socket.assigns.history_total + 1,
      refusal: nil
    )
    |> put_flash(:info, receipt.(version.n))
  end

  defp saved({:ok, %{version: saved}}, socket, _card, receipt),
    do: socket |> refresh() |> put_flash(:info, receipt.(saved.n))

  defp saved({:error, :no_change}, socket, _card, _receipt), do: socket
  defp saved({:error, reason}, socket, card, _receipt), do: refuse(socket, card, reason)

  # Loads an agent page again after a save, a Restore or Reload. The
  # instructions field keeps an unsaved edit and otherwise shows the loaded
  # version's text, and the grid shows the harness that version runs on.
  defp refresh(socket) do
    %{version: before, draft_instructions: draft} = socket.assigns
    socket = load(socket, Agents.get(socket.assigns.agent.id))
    %{version: now} = socket.assigns
    draft = if draft == before.instructions, do: now.instructions, else: draft

    assign(socket,
      draft_instructions: draft,
      browse: now.harness,
      browse_model: nil,
      refusal: nil
    )
  end

  defp refuse(socket, card, {:stale, n}), do: assign(socket, refusal: {card, {:stale, n}})

  defp refuse(socket, card, {:domain_rule, reason}),
    do: assign(socket, refusal: {card, {:refused, reason}})

  defp refuse(socket, card, {:refused, text}),
    do: assign(socket, refusal: {card, {:refused, text}})

  defp refuse(socket, card, {:no_version, k}),
    do: assign(socket, refusal: {card, {:refused, "There is no v#{k} to restore."}})

  defp refuse(socket, card, text) when is_binary(text),
    do: assign(socket, refusal: {card, {:refused, text}})

  defp refuse(socket, card, %Ecto.Changeset{} = changeset),
    do: assign(socket, refusal: {card, {:refused, changeset_reason(changeset)}})

  defp changeset_reason(changeset) do
    case changeset.errors do
      [{:slug, {"has already been taken", _}} | _] ->
        slug = Ecto.Changeset.get_field(changeset, :slug)
        "Another agent already goes by a name like #{slug}. Pick another name."

      [{:slug, _} | _] ->
        "Add a letter or a digit to the name."

      errors ->
        case Enum.find_value(errors, fn
               {:instructions, {_msg, opts}} ->
                 if opts[:validation] == :unknown_placeholder, do: opts[:placeholders]

               _other ->
                 nil
             end) do
          [_ | _] = unknown ->
            Lead.unknown_placeholder_reason(unknown)

          _none ->
            fields = errors |> Keyword.keys() |> Enum.uniq() |> Enum.map(&field_words/1)
            "Nothing saved. Check #{and_list(fields)}."
        end
    end
  end

  @impl Phoenix.LiveView
  def handle_event("browse", %{"harness" => harness}, socket) do
    case {Grid.harness(harness), socket.assigns.live_action} do
      {nil, _action} ->
        {:noreply, socket}

      {key, :new} ->
        {:noreply, pick_harness(socket, key)}

      {key, :show} ->
        {:noreply, assign(socket, browse: key, browse_model: nil)}
    end
  end

  def handle_event("pick_model", %{"model" => model}, socket) do
    if socket.assigns.browse == definition(socket).harness,
      do: {:noreply, change(socket, %{model: model}, "runs-on")},
      else: {:noreply, assign(socket, browse_model: model)}
  end

  # Effort applies to the definition's own harness, so it saves at once on
  # an agent page and edits the draft on /agents/new.
  def handle_event("pick_effort", %{"effort" => level}, socket) do
    harness = definition(socket).harness

    if level == "" or level in Models.efforts(harness),
      do: {:noreply, change(socket, %{effort: if(level == "", do: nil, else: level)}, "runs-on")},
      else: {:noreply, socket}
  end

  def handle_event("pick_default_instance", %{"default_instance" => raw}, socket) do
    value =
      case String.trim(raw || "") do
        "" -> nil
        host -> host
      end

    {:noreply, change(socket, %{default_instance: value}, "runs-on")}
  end

  def handle_event("set_autonomy", %{"key" => key, "mode" => mode}, socket) do
    if key in Autonomy.boolean_keys() do
      current = Autonomy.normalize(definition(socket).autonomy)

      next =
        case mode do
          "allow" -> Map.put(current, key, true)
          "ask" -> Map.put(current, key, false)
          "inherit" -> Map.delete(current, key)
          _other -> current
        end

      {:noreply, change(socket, %{autonomy: next}, "autonomy")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("save_autonomy_allowlists", %{"autonomy" => params}, socket) do
    current = Autonomy.normalize(definition(socket).autonomy)
    slack = parse_allowlist(params["slack_channels"])
    jira = parse_allowlist(params["jira_projects"])

    next =
      current
      |> put_or_drop_allowlist("slack_channels", slack)
      |> put_or_drop_allowlist("jira_projects", jira)

    {:noreply, change(socket, %{autonomy: next}, "autonomy")}
  end

  def handle_event("clear_autonomy_allowlist", %{"key" => key}, socket)
      when key in ["slack_channels", "jira_projects"] do
    current = Autonomy.normalize(definition(socket).autonomy)
    next = Map.delete(current, key)
    {:noreply, change(socket, %{autonomy: next}, "autonomy")}
  end

  def handle_event("clear_autonomy_allowlist", _params, socket), do: {:noreply, socket}

  def handle_event("open_loop_sheet", _params, %{assigns: %{live_action: :show}} = socket) do
    {:noreply, assign(socket, :loop_sheet, blank_loop_sheet())}
  end

  def handle_event("close_loop_sheet", _params, socket) do
    {:noreply, assign(socket, :loop_sheet, nil)}
  end

  def handle_event(
        "apply_loop_preset",
        %{"index" => raw_idx},
        %{assigns: %{live_action: :show, version: version, loop_sheet: sheet}} = socket
      )
      when not is_nil(sheet) do
    presets = Blueprints.suggested_loops(version.blueprint_role)

    case Integer.parse(to_string(raw_idx)) do
      {idx, ""} when idx >= 0 ->
        case Enum.at(presets, idx) do
          nil ->
            {:noreply, socket}

          preset ->
            params = loop_params_from_preset(preset)
            {:noreply, assign(socket, :loop_sheet, build_loop_sheet(params, nil))}
        end

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("apply_loop_preset", _params, socket), do: {:noreply, socket}

  def handle_event(
        "validate_loop",
        %{"loop" => params},
        %{assigns: %{loop_sheet: sheet}} = socket
      )
      when not is_nil(sheet) do
    merged = Map.merge(sheet.params, params)
    {:noreply, assign(socket, :loop_sheet, build_loop_sheet(merged, nil))}
  end

  def handle_event("validate_loop", _params, socket), do: {:noreply, socket}

  def handle_event(
        "save_loop",
        %{"loop" => params},
        %{assigns: %{live_action: :show, agent: agent, loop_sheet: sheet}} = socket
      )
      when not is_nil(sheet),
      do: {:noreply, save_loop(socket, agent, Map.merge(sheet.params, params), [])}

  def handle_event("save_loop", _params, socket), do: {:noreply, socket}

  def handle_event(
        "save_loop_anyway",
        _params,
        %{assigns: %{live_action: :show, agent: agent, loop_sheet: %{} = sheet}} = socket
      ),
      do: {:noreply, save_loop(socket, agent, sheet.params, allow_secret: true)}

  def handle_event("save_loop_anyway", _params, socket), do: {:noreply, socket}

  def handle_event(
        "toggle_routine",
        %{"id" => id},
        %{assigns: %{live_action: :show, agent: agent}} = socket
      ) do
    case Enum.find(socket.assigns.routines, &(&1.id == id)) do
      %Schedule{} = schedule ->
        {:ok, _updated} = Schedules.set_enabled(schedule, not schedule.enabled)

        {:noreply,
         socket
         |> assign(routines: agent_routines(agent))
         |> put_flash(
           :info,
           if(schedule.enabled, do: "Paused #{schedule.name}.", else: "Resumed #{schedule.name}.")
         )}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event(
        "stop_watch",
        %{"id" => id},
        %{assigns: %{live_action: :show, agent: agent}} = socket
      ) do
    case Enum.find(socket.assigns.watches, &(&1.id == id)) do
      %Watch{} = watch ->
        case Watches.cancel_by_owner(watch.id) do
          {:ok, _stopped} ->
            {:noreply,
             socket
             |> assign(watches: agent_watches(agent))
             |> put_flash(:info, "Stopped watch #{watch.label}.")}

          {:error, :not_active} ->
            {:noreply, assign(socket, watches: agent_watches(agent))}
        end

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("pick_profile", %{"harness" => harness, "profile" => profile}, socket) do
    current = definition(socket)
    socket = login_picked(socket)

    case Grid.harness(harness) do
      nil ->
        {:noreply, socket}

      key when key == current.harness ->
        {:noreply, change(socket, %{profile: profile}, "runs-on")}

      key ->
        # A move to another harness saves the harness, the profile and a model
        # that harness offers, as one version.
        model = socket.assigns.browse_model || Grid.model_for(key, current.model)
        attrs = %{harness: key, profile: profile, model: model}

        {:noreply, change(socket, attrs, "runs-on")}
    end
  end

  def handle_event("toggle_tool", %{"grant" => grant}, socket) do
    tools = definition(socket).tools
    off = tools_off(socket)

    cond do
      AgentComponents.tool_on?(grant, tools, off) ->
        off = Enum.uniq(off ++ Ontic.Tools.starts([grant]))
        {:noreply, change(socket, %{tools: List.delete(tools, grant), tools_off: off}, "tools")}

      not known_grant?(socket, grant) ->
        {:noreply, put_flash(socket, :error, "That read is unavailable for this profile.")}

      true ->
        tools = tools ++ [grant]
        off = off -- Ontic.Tools.starts(tools)
        {:noreply, change(socket, %{tools: tools, tools_off: off}, "tools")}
    end
  end

  def handle_event("toggle_builtin", _params, socket),
    do:
      {:noreply, change(socket, %{builtin_tools: not definition(socket).builtin_tools}, "tools")}

  def handle_event("add_item", %{"field" => name, "item" => item}, socket) do
    field = list_field(name)

    item =
      case field do
        :mcpd_mounts -> Ontic.Agents.Version.normalize_mount(item)
        _other -> String.trim(item)
      end

    items = Map.fetch!(definition(socket), field)

    if item == "" or item in items do
      {:noreply, socket}
    else
      socket = change(socket, %{field => items ++ [item]}, "skills-mounts")

      # Only an add that landed clears the box (the .ChipInput hook).
      if item in Map.fetch!(definition(socket), field),
        do: {:noreply, push_event(socket, "chip-added", %{field: name})},
        else: {:noreply, socket}
    end
  end

  def handle_event("remove_item", %{"field" => field, "item" => item}, socket) do
    field = list_field(field)

    {:noreply,
     change(
       socket,
       %{field => List.delete(Map.fetch!(definition(socket), field), item)},
       "skills-mounts"
     )}
  end

  def handle_event("pick_permission", %{"permission" => permission}, socket) do
    permission =
      case permission do
        "run_free" -> :run_free
        "ask" -> :ask
      end

    before = socket.assigns[:version]

    {:noreply,
     socket
     |> change(%{permission: permission}, "permission")
     |> live_permission(before, permission)}
  end

  # An agent page.

  def handle_event("draft", %{"instructions" => text}, socket),
    do: {:noreply, assign(socket, draft_instructions: newlines(text))}

  def handle_event("save_instructions", %{"instructions" => text}, socket) do
    text = newlines(text)

    {:noreply,
     socket |> assign(draft_instructions: text) |> save(%{instructions: text}, "instructions")}
  end

  def handle_event("discard", _params, socket),
    do: {:noreply, assign(socket, draft_instructions: socket.assigns.version.instructions)}

  def handle_event("restore", %{"n" => n}, socket),
    do: {:noreply, restore(socket, String.to_integer(n))}

  def handle_event("reload", _params, socket), do: {:noreply, refresh(socket)}

  # A row's context menu on /agents (ontic.web.shell.req.row_menus): the
  # agent comes from the list the page already holds.
  def handle_event("ctx_open", %{"row" => "agent-row-" <> slug} = params, socket) do
    agents = socket.assigns[:chat] || []
    templates = socket.assigns[:templates] || []
    archived = socket.assigns[:archived] || []

    ctx =
      case Enum.find(agents ++ templates ++ archived, &(&1.slug == slug)) do
        nil -> nil
        agent -> agent_ctx(agent, params, socket.assigns.projects)
      end

    {:noreply, assign(socket, :ctx, ctx)}
  end

  def handle_event("ctx_open", _params, socket), do: {:noreply, socket}
  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, :ctx, nil)}

  def handle_event("toggle_archived", _params, %{assigns: %{live_action: :index}} = socket),
    do: {:noreply, update(socket, :show_archived?, &(!&1))}

  def handle_event(
        "archive_agent",
        _params,
        %{assigns: %{live_action: :show, agent: agent}} = socket
      ) do
    case Agents.archive(@actor, agent) do
      {:ok, archived} ->
        toast_id = System.unique_integer([:positive])
        Process.send_after(self(), {:archive_toast_expired, toast_id}, @toast_ms)

        {:noreply,
         assign(socket,
           agent: archived,
           archive_toast: %{id: toast_id, agent_id: archived.id, text: archived_words(archived)}
         )}

      {:error, :protected} ->
        {:noreply, put_flash(socket, :error, "Core system agents cannot be archived.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not archive #{agent.name}.")}
    end
  end

  def handle_event(
        "unarchive_agent",
        _params,
        %{assigns: %{live_action: :show, agent: agent}} = socket
      ) do
    case Agents.unarchive(@actor, agent) do
      {:ok, restored} ->
        {:noreply,
         socket
         |> assign(archive_toast: nil)
         |> load(restored)
         |> put_flash(
           :info,
           if(agent.rest, do: "#{restored.name} is back.", else: "Restored #{restored.name}.")
         )}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not restore #{agent.name}.")}
    end
  end

  def handle_event(
        "ask_chief_rest",
        %{"machine" => name},
        %{assigns: %{live_action: :show, agent: agent}} = socket
      ) do
    case Enum.find(chiefs(agent), &(&1.name == name)) do
      nil ->
        {:noreply,
         socket
         |> assign(chiefs: chiefs(agent))
         |> put_flash(:error, "#{name} has no Chief of staff now.")}

      machine ->
        {:noreply, assign(socket, chief_rest: ChiefRest.ask(agent, machine))}
    end
  end

  def handle_event("close_chief_rest", _params, socket),
    do: {:noreply, assign(socket, chief_rest: nil)}

  def handle_event(
        "rest_chief",
        _params,
        %{assigns: %{live_action: :show, agent: agent, chief_rest: %{machine: machine} = ask}} =
          socket
      ) do
    case Rest.start(@actor, agent, machine) do
      {:ok, rested} ->
        {:noreply, socket |> assign(chief_rest: nil) |> load(rested)}

      {:error, why} ->
        {:noreply, assign(socket, chief_rest: %{ask | error: why})}
    end
  end

  def handle_event("rest_chief", _params, socket), do: {:noreply, socket}

  def handle_event(
        "archive_agent_row",
        %{"id" => id},
        %{assigns: %{live_action: :index}} = socket
      ) do
    case Agents.archive(@actor, id) do
      {:ok, archived} ->
        toast_id = System.unique_integer([:positive])
        Process.send_after(self(), {:archive_toast_expired, toast_id}, @toast_ms)

        {:noreply,
         socket
         |> assign(
           ctx: nil,
           archive_toast: %{id: toast_id, agent_id: archived.id, text: archived_words(archived)}
         )
         |> apply_action(:index, %{})}

      {:error, :protected} ->
        {:noreply,
         socket
         |> assign(ctx: nil)
         |> put_flash(:error, "Core system agents cannot be archived.")}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(ctx: nil)
         |> put_flash(:error, "Could not archive that agent.")}
    end
  end

  def handle_event("restore_agent", %{"id" => id}, %{assigns: %{live_action: :index}} = socket) do
    case Agents.unarchive(@actor, id) do
      {:ok, restored} ->
        {:noreply,
         socket
         |> assign(ctx: nil, archive_toast: nil)
         |> apply_action(:index, %{})
         |> put_flash(:info, "Restored #{restored.name}.")}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(ctx: nil)
         |> put_flash(:error, "Could not restore that agent.")}
    end
  end

  def handle_event("undo_archive_agent", %{"id" => id}, socket) do
    case Agents.unarchive(@actor, id) do
      {:ok, restored} ->
        socket =
          case socket.assigns.live_action do
            :index -> apply_action(socket, :index, %{})
            :show -> assign(socket, agent: restored)
            _other -> socket
          end

        {:noreply,
         socket
         |> assign(archive_toast: nil)
         |> put_flash(:info, "Undone.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not undo archiving.")}
    end
  end

  def handle_event("dismiss_archive_toast", _params, socket),
    do: {:noreply, assign(socket, archive_toast: nil)}

  def handle_event("show_versions", _params, %{assigns: %{agent: agent}} = socket)
      when not is_nil(agent) do
    {more, has_more?, before_n} =
      history_page(agent, socket.assigns.history_before_n, @history_page_size)

    {:noreply,
     assign(socket,
       history: socket.assigns.history ++ more,
       history_more?: has_more?,
       history_before_n: before_n
     )}
  end

  def handle_event("show_versions", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_version_diff", %{"n" => value}, socket) do
    %{agent: agent, open_diffs: open} = socket.assigns

    with {n, ""} when n > 1 and n <= agent.version <- Integer.parse(value) do
      open =
        if Map.has_key?(open, n) do
          Map.delete(open, n)
        else
          [version, before] =
            Repo.all(
              from v in Version,
                where: v.agent_id == ^agent.id and v.n in ^[n, n - 1],
                order_by: [desc: v.n]
            )

          Map.put(open, n, Diff.diff(before, version))
        end

      {:noreply, assign(socket, :open_diffs, open)}
    else
      _ -> {:noreply, socket}
    end
  end

  # /agents/new.

  def handle_event(
        "pick_blueprint",
        %{"key" => key},
        %{assigns: %{live_action: :new, draft: draft}} = socket
      ) do
    next = Blueprints.apply_to_draft(draft, key)

    {:noreply, socket |> assign(draft: next, refusal: nil) |> regrid()}
  end

  def handle_event(
        "clear_blueprint",
        _params,
        %{assigns: %{live_action: :new, draft: draft}} = socket
      ) do
    {:noreply, assign(socket, draft: %{draft | blueprint_role: nil}, refusal: nil)}
  end

  def handle_event("new_change", %{"agent" => params}, socket),
    do: {:noreply, put_draft(socket, params)}

  def handle_event("create", params, socket) do
    socket = put_draft(socket, Map.get(params, "agent", %{}))
    draft = socket.assigns.draft

    if draft.new_project?,
      do: {:noreply, create_with_project(socket, draft)},
      else: create_agent(socket, draft)
  end

  defp create_agent(socket, draft) do
    case Agents.create(@actor, agent_attrs(draft)) do
      {:ok, %{agent: agent}} ->
        {:noreply,
         socket
         |> put_flash(:info, "Created #{agent.name}.")
         |> push_navigate(to: ~p"/agents/#{agent.slug}")}

      {:error, {:domain_rule, _why} = reason} ->
        {:noreply, refuse(socket, "runs-on", reason)}

      {:error, reason} ->
        {:noreply, refuse(socket, "agent-basics", reason)}
    end
  end

  defp agent_attrs(draft),
    do: draft |> Map.drop(@form_keys) |> Map.put(:slug, slugify(draft.name))

  # Create agent with a new project: the project's name and the agent are
  # checked first, so a refusal writes nothing. Then three writes, each its own change: the
  # project, the agent in it, and the agent as its lead. A write that fails
  # after the project exists lands on the project and says what was made.
  defp create_with_project(socket, draft) do
    attrs = agent_attrs(draft)

    with nil <- new_project_error(draft, :submit),
         :ok <- check_agent(attrs),
         {:ok, project} <- create_project(draft) do
      made(socket, project, attrs, draft)
    else
      message when is_binary(message) ->
        assign(socket, new_project_error: message)

      {:error, card, reason} ->
        refuse(socket, card, reason)
    end
  end

  defp check_agent(attrs) do
    agent_cs = Agent.changeset(%Agent{version: 1}, attrs)
    version_cs = Version.changeset(%Version{n: 1}, attrs)

    refusal =
      if attrs.kind != :worker_template,
        do: Domains.refusal({attrs.harness, attrs.profile})

    cond do
      not agent_cs.valid? -> {:error, "agent-basics", agent_cs}
      not version_cs.valid? -> {:error, "agent-basics", version_cs}
      Agents.get(attrs.slug) -> {:error, "agent-basics", taken(agent_cs)}
      refusal -> {:error, "runs-on", {:domain_rule, refusal}}
      true -> :ok
    end
  end

  defp taken(changeset),
    do: Ecto.Changeset.add_error(changeset, :slug, "has already been taken")

  defp create_project(draft) do
    name = String.trim(draft.new_project_name)

    case Projects.create(@actor, %{name: name, domain: draft.new_project_domain}) do
      {:ok, project} -> {:ok, project}
      {:error, reason} -> {:error, "agent-new-project", {:refused, project_reason(reason)}}
    end
  end

  defp made(socket, project, attrs, draft) do
    with {:ok, %{agent: agent}} <- Agents.create(@actor, Map.put(attrs, :project_id, project.id)),
         {:ok, lead} <- make_lead(project, agent, draft) do
      receipt =
        if lead == true,
          do: "Created #{project.name} with #{agent.name} as its PM.",
          else: "Created #{project.name} and #{agent.name}. For #{project.name}: #{lead}"

      socket |> put_flash(:info, receipt) |> push_navigate(to: ~p"/agents/#{agent.slug}")
    else
      {:error, reason} ->
        Logger.warning("new agent: #{project.slug} made, agent failed: #{inspect(reason)}")

        late(
          socket,
          project,
          "Created #{project.name}, but not #{attrs.name}. #{late_reason(reason)}"
        )

      {:error, agent, reason} ->
        Logger.warning("new agent: #{agent.slug} made, lead failed: #{inspect(reason)}")

        late(
          socket,
          project,
          "Created #{project.name} and #{agent.name}, but #{agent.name} is not its PM yet. " <>
            "Pick it with Edit project."
        )
    end
  end

  defp make_lead(project, %{kind: :chat} = agent, %{make_lead?: true}) do
    case Projects.update(@actor, project, %{lead_agent_id: agent.id}) do
      {:ok, _project} -> {:ok, true}
      {:error, reason} -> {:error, agent, reason}
    end
  end

  # Every project has a PM, so one that this agent is not gets its own.
  defp make_lead(project, _agent, _draft),
    do: {:ok, Lead.outcome(Lead.ensure(@actor, project))}

  defp late(socket, project, message),
    do: socket |> put_flash(:error, message) |> push_navigate(to: ~p"/projects/#{project.slug}")

  defp late_reason({:domain_rule, reason}), do: reason
  defp late_reason(%Ecto.Changeset{} = changeset), do: changeset_reason(changeset)
  defp late_reason(_reason), do: "Create the agent again from New agent."

  defp project_reason(%Ecto.Changeset{errors: errors} = changeset) do
    cond do
      Keyword.has_key?(errors, :slug) ->
        slug_taken(Ecto.Changeset.get_field(changeset, :slug))

      Keyword.has_key?(errors, :name) ->
        "A project named #{Ecto.Changeset.get_field(changeset, :name)} already exists. Pick another name."

      true ->
        "The project did not save. Check its name and domain."
    end
  end

  defp project_reason({:domain_rule, reason}), do: reason
  defp project_reason(_reason), do: "The project did not save. Try again."

  # What stands in the way of the new project, or nil. While they type, an
  # empty name says nothing; a submit says it is missing.
  defp new_project_error(%{new_project?: false}, _when), do: nil

  defp new_project_error(%{new_project_name: name}, moment) do
    name = String.trim(name)
    slug = Project.slugify(name)

    cond do
      name == "" and moment == :submit ->
        "Name the new project."

      name == "" ->
        nil

      slug in [nil, ""] ->
        "Add a letter or a digit to the project's name."

      Projects.get_by_slug(slug, as: :owner) ->
        slug_taken(slug)

      true ->
        nil
    end
  end

  # The form has no short name field, so a taken one names the project that
  # holds it and the address they would share.
  defp slug_taken(slug) do
    case Projects.get_by_slug(slug, as: :owner) do
      nil -> "Another project already uses /projects/#{slug}. Pick another name."
      project -> "#{project.name} already uses /projects/#{slug}. Pick another name."
    end
  end

  # On /agents/new nothing saves until Create agent, so a harness pick goes
  # into the draft with that harness's first allowed profile and a model it
  # offers.
  defp pick_harness(%{assigns: %{draft: %{harness: key}}} = socket, key), do: socket

  defp pick_harness(socket, key) do
    %{draft: draft, rows: rows} = socket.assigns

    change(
      socket,
      %{
        harness: key,
        profile: default_profile(rows, key, nil, socket.assigns.project),
        model: Grid.model_for(key, draft.model),
        effort: Models.keep_effort(key, draft.effort)
      },
      "runs-on"
    )
  end

  # The new agent's name, project, kind and instructions from its form. A
  # project change redraws the grid for the new project's domain. The new
  # project pick never stands as a project id: it sets new_project?, and
  # its name, domain and lead box fill the rest of the draft.
  defp put_draft(socket, params) do
    before = socket.assigns.draft

    {project_id, new_project?} =
      case Map.fetch(params, "project_id") do
        {:ok, @new_project} -> {nil, true}
        {:ok, ""} -> {nil, false}
        {:ok, id} -> {id, false}
        :error -> {before.project_id, before.new_project?}
      end

    draft = %{
      before
      | name: Map.get(params, "name", before.name),
        instructions: params |> Map.get("instructions", before.instructions) |> newlines(),
        project_id: project_id,
        new_project?: new_project?,
        new_project_name: Map.get(params, "new_project_name", before.new_project_name),
        new_project_domain:
          new_project_domain(params, before, new_project? and not before.new_project?, socket),
        make_lead?:
          case Map.get(params, "make_lead") do
            "true" -> true
            "false" -> false
            _other -> before.make_lead?
          end,
        kind:
          case Map.get(params, "kind") do
            "worker_template" -> :worker_template
            "chat" -> :chat
            _other -> before.kind
          end
    }

    socket = assign(socket, draft: draft, new_project_error: new_project_error(draft, :typing))

    if Map.take(draft, [:project_id, :new_project?, :new_project_domain]) ==
         Map.take(before, [:project_id, :new_project?, :new_project_domain]),
       do: socket,
       else: regrid(socket)
  end

  # A new project starts in work, or in personal when the agent's profile
  # is personal, so the pick it has stays allowed.
  defp new_project_domain(_params, before, true = _opened, socket) do
    profile = profile_row(socket.assigns.rows, before)
    if profile && profile.domain_key == :personal, do: :personal, else: :work
  end

  defp new_project_domain(params, before, false, _socket) do
    case Map.get(params, "new_project_domain") do
      "work" -> :work
      "personal" -> :personal
      _other -> before.new_project_domain
    end
  end

  # Browsers send a textarea's line breaks as CRLF; instructions keep LF, so
  # text that only went through a form never reads as changed.
  defp newlines(text), do: String.replace(text, "\r\n", "\n")

  defp list_field("skills"), do: :skills
  defp list_field("mcpd_mounts"), do: :mcpd_mounts

  # A catalog scan landed: the grid and the pickers' notes redraw, and the
  # pickers' lists take the new options.
  @impl Phoenix.LiveView
  def handle_info({:ledger_changed, %{tables: tables}}, socket) do
    socket = if "nodes" in tables, do: artifacts_changed(socket), else: socket

    if "profile_domains" in tables,
      do: handle_info({:host_catalog, :updated}, socket),
      else: {:noreply, socket}
  end

  def handle_info(:artifacts_refresh, socket) do
    if socket.assigns.live_action == :show and socket.assigns.agent,
      do: OnticWeb.ArtifactsDrawer.refresh()

    {:noreply, put_private(socket, :artifacts_refresh?, false)}
  end

  def handle_info({:host_catalog, :updated}, socket) do
    host = HostCatalog.snapshot()
    socket = assign(socket, host: host)

    socket =
      case socket.assigns do
        %{live_action: :new, draft: _draft} -> regrid(socket)
        %{live_action: :show, rows: _rows} -> assign(socket, rows: grid_rows(socket))
        _other -> socket
      end

    {:noreply, push_catalog(socket, host)}
  end

  def handle_info(
        {:schedules, _id},
        %{assigns: %{live_action: :show, show_loading?: false, agent: agent}} = socket
      ) do
    {:noreply, assign(socket, routines: agent_routines(agent))}
  end

  def handle_info(
        {:watches, _target},
        %{assigns: %{live_action: :show, show_loading?: false, agent: agent}} = socket
      ) do
    {:noreply, assign(socket, watches: agent_watches(agent))}
  end

  def handle_info({:archive_toast_expired, id}, socket) do
    case socket.assigns[:archive_toast] do
      %{id: ^id} -> {:noreply, assign(socket, archive_toast: nil)}
      _other -> {:noreply, socket}
    end
  end

  # The shell's hooks pass some of their messages on, such as
  # {:attention, :changed}; the page has nothing more to do for them.
  def handle_info(_message, socket), do: {:noreply, socket}

  # Once per burst, as /artifacts does.
  defp artifacts_changed(%{private: %{artifacts_refresh?: true}} = socket), do: socket

  defp artifacts_changed(socket) do
    Process.send_after(self(), :artifacts_refresh, 500)
    put_private(socket, :artifacts_refresh?, true)
  end

  defp push_catalog(
         %{assigns: %{live_action: action}} = socket,
         %{checked_at: %DateTime{}} = host
       )
       when action in [:new, :show] do
    [
      {"catalog:skills", AgentComponents.skill_options(host)},
      {"catalog:mcpd_mounts", AgentComponents.mount_options(host)}
    ]
    |> Enum.reduce(socket, fn {event, options}, socket ->
      push_event(socket, event, %{hash: :erlang.phash2(options), options: options})
    end)
  end

  defp push_catalog(socket, _host), do: socket

  @impl Phoenix.LiveView
  def render(%{loaded?: false} = assigns) do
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
        <.page_head crumbs={@crumbs} />
      </.page>
    </Layouts.app>
    """
  end

  def render(%{live_action: :index} = assigns) do
    domain = &agent_domain(&1, assigns)
    {chat, hidden_chat} = DomainFocus.split(assigns.chat, assigns.domain_focus, domain)

    {templates, hidden_templates} =
      DomainFocus.split(assigns.templates, assigns.domain_focus, domain)

    {archived, _hidden_archived} =
      DomainFocus.split(assigns.archived, assigns.domain_focus, domain)

    assigns =
      assign(assigns,
        shown_chat: chat,
        shown_templates: templates,
        shown_archived: archived,
        hidden: hidden_chat + hidden_templates
      )

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page id="agents-page">
        <.page_head crumbs={@crumbs}>
          <:actions>
            <.button
              id="agents-show-archived"
              type="button"
              intent={:tertiary}
              size="sm"
              pressed={@show_archived?}
              phx-click="toggle_archived"
            >
              Show archived
              <.badge :if={@archived != []} tone={:quiet}>{length(@archived)}</.badge>
            </.button>
            <.button id="new-agent" intent={:primary} navigate={~p"/agents/new"}>
              <.icon name="hero-plus-mini" class="size-4" /> New agent
            </.button>
          </:actions>
        </.page_head>

        <.not_listed
          id="agents-not-listed"
          what="Agents"
          machines={linked_machines()}
          class="mb-4"
        />
        <.focus_note
          id="agents-focus"
          focus={@domain_focus}
          hidden={@hidden}
          noun="agent"
          class="mb-4"
        />

        <.empty_state
          :if={@chat == [] and @templates == [] and not @show_archived?}
          id="agents-empty"
          icon="hero-user-group"
        >
          No agents yet. Make one with New agent.
        </.empty_state>

        <.row_menus id="agents-menus" rows="[id^=agent-row-]">
          <section
            :if={@shown_chat != []}
            id="agents-chat"
            aria-labelledby="agents-chat-h"
            class="mb-7"
          >
            <h2 id="agents-chat-h" class={group_heading()}>Chat agents</h2>
            <div class="overflow-hidden rounded-xl border border-line bg-raised shadow-hairline">
              <.agent_row
                :for={agent <- @shown_chat}
                agent={agent}
                runs_on={definition_runs(@versions[agent.id], @domains)}
                pick={@picks[agent.id]}
                tag={project_tag(agent, @projects)}
              />
            </div>
          </section>

          <section
            :if={@shown_templates != []}
            id="agents-templates"
            aria-labelledby="agents-templates-h"
          >
            <h2 id="agents-templates-h" class={group_heading()}>Templates and system agents</h2>
            <div class="overflow-hidden rounded-xl border border-line bg-raised shadow-hairline">
              <.agent_row
                :for={agent <- @shown_templates}
                agent={agent}
                runs_on={definition_runs(@versions[agent.id], @domains)}
                tag={kind_label(agent.kind)}
              />
            </div>
          </section>

          <section
            :if={@show_archived?}
            id="agents-archived"
            aria-labelledby="agents-archived-h"
            class="mt-7"
          >
            <h2 id="agents-archived-h" class={group_heading()}>Archived agents</h2>
            <.empty_state
              :if={@shown_archived == []}
              id="agents-archived-empty"
              icon="hero-archive-box"
            >
              No archived agents.
            </.empty_state>
            <div
              :if={@shown_archived != []}
              class="overflow-hidden rounded-xl border border-line bg-raised shadow-hairline"
            >
              <.agent_row
                :for={agent <- @shown_archived}
                agent={agent}
                runs_on={definition_runs(@versions[agent.id], @domains)}
                pick={@picks[agent.id]}
                tag={
                  if(agent.kind == :chat,
                    do: project_tag(agent, @projects),
                    else: kind_label(agent.kind)
                  )
                }
                archived
              />
            </div>
          </section>
        </.row_menus>
        <.agent_menu :if={@ctx} ctx={@ctx} />
      </.page>
      <:toast>
        <.toast
          :if={@archive_toast}
          id="archive-agent-toast"
          undo="undo_archive_agent"
          undo_value={%{id: @archive_toast.agent_id}}
          dismiss="dismiss_archive_toast"
        >
          {@archive_toast.text}
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end

  def render(%{live_action: :new} = assigns) do
    assigns =
      assign(assigns,
        preview_pick: preview_pick(assigns.draft, assigns.live_picks),
        creatable?:
          String.trim(assigns.draft.name) != "" and
            Grid.allowed?(assigns.rows, assigns.draft.harness, assigns.draft.profile) and
            (not assigns.draft.new_project? or
               (String.trim(assigns.draft.new_project_name) != "" and
                  is_nil(assigns.new_project_error)))
      )

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
      dock={:save_bar}
    >
      <.page id="new-agent-page">
        <.page_head crumbs={@crumbs} />

        <div class="grid gap-4">
          <.new_blueprint_picker selected={@draft.blueprint_role} />

          <.form
            for={%{}}
            as={:agent}
            id="new-agent-form"
            phx-change="new_change"
            phx-submit="create"
            class="grid gap-4"
          >
            <section
              id="agent-basics"
              class="grid gap-5 rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline"
            >
              <.card_refusal refusal={@refusal} card="agent-basics" />
              <div>
                <label for="agent-name" class={label_class()}>Name</label>
                <.input
                  bare
                  id="agent-name"
                  name="agent[name]"
                  value={@draft.name}
                  autocomplete="off"
                  phx-debounce="150"
                />
                <p
                  :if={@draft.kind == :chat}
                  id="agent-icon-preview"
                  class="mt-1.5 flex items-center gap-2 text-meta text-graphite"
                >
                  <.agent_mark :if={@preview_pick} mark={@preview_pick} size={20} />
                  <span>{icon_preview(@preview_pick)}</span>
                </p>
              </div>
              <div>
                <.picker
                  id="agent-project"
                  name="agent[project_id]"
                  label="Project"
                  options={project_options(@projects)}
                  value={if(@draft.new_project?, do: "__new__", else: @draft.project_id || "")}
                  label_class={label_class()}
                  class={nil}
                />
              </div>
              <.new_project_fields
                :if={@draft.new_project?}
                draft={@draft}
                error={@new_project_error}
                refusal={@refusal}
              />
              <fieldset>
                <legend class={label_class()}>Kind</legend>
                <div class="grid gap-2 desk:grid-cols-2">
                  <label
                    :for={
                      {value, label, about} <- [
                        {:chat, "Chat agent", "Has a thread you talk in"},
                        {:worker_template, "Worker template",
                         "Each bw ticket gets a worker made from it"}
                      ]
                    }
                    for={"agent-kind-#{value}"}
                    class={[
                      "flex cursor-pointer items-start gap-3 rounded-lg border px-3.5 py-3 transition-colors duration-(--o-dur-fast)",
                      if(@draft.kind == value,
                        do: "border-ink ring-1 ring-ink",
                        else: "border-line-strong hover:border-graphite"
                      )
                    ]}
                  >
                    <input
                      id={"agent-kind-#{value}"}
                      type="radio"
                      name="agent[kind]"
                      value={value}
                      checked={@draft.kind == value}
                      class="mt-1 size-4 accent-ink"
                    />
                    <span class="flex flex-col gap-0.5">
                      <b class="text-body-sm font-semibold">{label}</b>
                      <span class="text-meta text-graphite">{about}</span>
                    </span>
                  </label>
                </div>
              </fieldset>
            </section>

            <.card title="Instructions">
              <label for="agent-instructions" class="sr-only">Instructions</label>
              <.input
                bare
                type="textarea"
                id="agent-instructions"
                name="agent[instructions]"
                value={@draft.instructions}
                rows="8"
                phx-debounce="250"
                class={new_instructions_class()}
              />
            </.card>
          </.form>

          <.card title="Tools">
            <.tool_switches
              local_choices={@local_choices}
              tools={@draft.tools}
              tools_off={@draft.tools_off}
              builtin_tools={@draft.builtin_tools}
              harness={@draft.harness}
            />
          </.card>

          <.card id="skills-mounts" title="Skills and MCP servers">
            <.local_mounts :if={@local_choices != []} choices={@local_choices} tools={@draft.tools} />
            <.skills_and_mounts
              skills={@draft.skills}
              mounts={@draft.mcpd_mounts}
              host={@host}
              harness={@draft.harness}
              profile={@draft.profile}
              rows={@rows}
            />
          </.card>

          <.card id="runs-on" title="Runs on">
            <.card_refusal refusal={@refusal} card="runs-on" />
            <.runs_on_grid
              rows={@rows}
              browse={@browse}
              harness={@draft.harness}
              profile={@draft.profile}
              model={shown_model(@browse, @draft, @browse_model)}
              name={if(@draft.name == "", do: "the agent", else: @draft.name)}
              current_label="Picked"
              saves={false}
            />
            <.effort_picker
              harness={@draft.harness}
              profile={@draft[:profile]}
              model={@draft[:model]}
              effort={@draft.effort}
            />
            <.host_affinity_picker default_instance={@draft.default_instance} hosts={@hosts} />
          </.card>

          <.card id="permission" title="Permission">
            <.card_refusal refusal={@refusal} card="permission" />
            <.permission_picker permission={@draft.permission} />
            <:note>{floor_note(@draft.autonomy, @project)}</:note>
          </.card>

          <.autonomy_grants_card
            autonomy={@draft.autonomy}
            project={@project}
            refusal={@refusal}
            persisted={false}
          />

          <div
            id="new-agent-bar"
            data-band="bottom"
            class="sticky bottom-0 layer-sticky -mx-1 flex items-center gap-2 rounded-xl border border-line bg-glass px-3 py-2.5 shadow-raise backdrop-blur-lg"
          >
            <.button intent={:tertiary} navigate={~p"/agents"} id="new-agent-cancel">Cancel</.button>
            <span class="flex-1"></span>
            <.button
              id="create-agent"
              type="submit"
              form="new-agent-form"
              intent={:primary}
              disabled={not @creatable?}
            >
              Create agent
            </.button>
          </div>
        </div>
      </.page>
    </Layouts.app>
    """
  end

  def render(%{live_action: :show} = assigns) do
    assigns =
      if assigns.show_loading? do
        assigns
      else
        assign(assigns,
          dirty?: assigns.draft_instructions != assigns.version.instructions,
          definition: Version.definition(assigns.version)
        )
      end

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
          :if={@agent}
          module={OnticWeb.ArtifactsDrawer}
          id="artifacts-drawer"
          of={{:agent, @agent}}
        />
        <.standing_loop_sheet
          :if={not @show_loading? and @loop_sheet}
          agent={@agent}
          sheet={@loop_sheet}
          suggested={Blueprints.suggested_loops(@version.blueprint_role)}
        />
        <ChiefRest.rest_sheet
          :if={not @show_loading? and @chief_rest}
          agent={@agent}
          ask={@chief_rest}
        />
      </:overlays>
      <.page id="agent-page" width={:work}>
        <div :if={@show_loading?}>
          <.page_head crumbs={@crumbs} />
          <div
            id="agent-loading"
            class="flex items-center gap-2 py-8 text-body-sm text-graphite"
          >
            <.spinner size="sm" /> Loading
          </div>
        </div>
        <div :if={not @show_loading?}>
          <.page_head crumbs={@crumbs}>
            <:description>{about(@agent, @project)}</:description>
          </.page_head>

          <div id="agent-summary" class="-mt-1 mb-5 flex flex-wrap items-center gap-x-3 gap-y-2">
            <.agent_mark
              mark={Ontic.Agents.Icon.mark_for(@pick || @agent)}
              size={40}
              label={@pick && "#{@agent.name}'s icon, a #{icon_words(@pick)}"}
            />
            <.runs_on {@runs_on} id="agent-runs" variant={:tags} />
            <.badge :if={@version.blueprint_role} id="agent-blueprint" tone={:quiet}>
              {Blueprints.label(@version.blueprint_role)}
            </.badge>
            <.instance_tag
              :if={@version.default_instance}
              id="agent-default-instance"
              name={@version.default_instance}
            />
            <div class="flex basis-full flex-wrap items-center gap-x-3 gap-y-2 desk:contents">
              <.button
                :if={@agent.kind == :chat}
                id="agent-prs-link"
                navigate={"/prs?target=agent:" <> @agent.id}
                intent={:tertiary}
                size="sm"
                class="gap-1.5"
              >
                <.icon name="hero-code-bracket-square-mini" class="size-4 text-icon" /> Pull requests
                <.badge :if={@pr_watch_count > 0} tone={:quiet}>{@pr_watch_count}</.badge>
              </.button>
              <.button
                :for={machine <- @chiefs}
                :if={is_nil(@agent.archived_at)}
                id={"use-chief-" <> machine.name}
                type="button"
                intent={:secondary}
                size="sm"
                phx-click="ask_chief_rest"
                phx-value-machine={machine.name}
              >
                Use the one on {machine.name}
              </.button>
              <.lamp
                :if={not is_nil(@agent.archived_at) and !@paused}
                id="agent-archived-lamp"
                kind="quiet"
                variant={:text}
              >
                Archived
              </.lamp>
              <.button
                :if={not is_nil(@agent.archived_at) and !@paused}
                id="restore-agent"
                type="button"
                intent={:recovery}
                size="sm"
                phx-click="unarchive_agent"
              >
                Restore
              </.button>
              <.button
                :if={is_nil(@agent.archived_at) and not Agents.protected?(@agent)}
                id="archive-agent"
                type="button"
                intent={:secondary}
                size="sm"
                phx-click="archive_agent"
                class="max-desk:hidden"
              >
                <.icon name="hero-archive-box-mini" class="size-4" /> Archive agent
              </.button>
              <.live_component
                module={OnticWeb.DrawerToggle}
                id="artifacts-trigger"
                look={:button}
                size="sm"
                class="desk:ml-auto"
              />
              <.menu
                :if={is_nil(@agent.archived_at) and not Agents.protected?(@agent)}
                id="agent-more"
                label="Agent actions"
                class="ml-auto desk:hidden"
              >
                <:trigger label="Agent actions" icon="hero-ellipsis-horizontal-mini" />
                <:item
                  id="agent-more-archive"
                  icon="hero-archive-box-mini"
                  on_pick={JS.push("archive_agent")}
                >
                  Archive agent
                </:item>
              </.menu>
            </div>
          </div>

          <ChiefRest.resting_card
            :if={@paused}
            agent={@agent}
            paused={@paused}
            gone?={Rest.machine(@agent) not in Enum.map(@chiefs, & &1.name)}
          />

          <div class="grid grid-cols-1 items-start gap-4 xl:grid-cols-3">
            <div class="grid min-w-0 grid-cols-1 gap-4 xl:col-span-2">
              <.card id="instructions" title="Instructions">
                <:aside>
                  <.lamp :if={@dirty?} id="instructions-unsaved" kind="turn">Not saved</.lamp>
                </:aside>
                <.card_refusal refusal={@refusal} card="instructions" />
                <form
                  id="instructions-form"
                  phx-change="draft"
                  phx-submit="save_instructions"
                  phx-hook="LeaveGuard"
                  data-leave="Leave and lose your edit to the instructions?"
                >
                  <label for="instructions-input" class="sr-only">Instructions</label>
                  <.input
                    bare
                    type="textarea"
                    id="instructions-input"
                    name="instructions"
                    value={@draft_instructions}
                    data-saved={@version.instructions}
                    rows="12"
                    phx-debounce="200"
                    dirty={@dirty?}
                    class={instructions_class()}
                  />
                  <.button
                    :if={long?(@draft_instructions)}
                    id="instructions-full"
                    type="button"
                    intent={:tertiary}
                    size="sm"
                    aria-expanded="false"
                    aria-controls="instructions-input"
                    phx-click={
                      JS.toggle_attribute({"aria-expanded", "true", "false"})
                      |> JS.toggle_attribute({"data-full", "true"}, to: "#instructions-input")
                    }
                    class="group mt-1 desk:hidden"
                  >
                    <span class="group-aria-expanded:hidden">Show all</span>
                    <span class="hidden group-aria-expanded:inline">Show less</span>
                  </.button>
                  <div class="mt-3 flex items-start justify-end gap-2">
                    <div :if={!@dirty?} class="mr-auto flex min-w-0 flex-wrap items-center gap-2">
                      <.button
                        id="try-change"
                        intent={:secondary}
                        navigate={~p"/evals/new?agent=#{@agent.slug}"}
                      >
                        Try a change
                      </.button>
                      <.button
                        :if={@agent.kind == :chat and Sweeps.parts(@version.instructions || "") != []}
                        id="sweep-link"
                        intent={:tertiary}
                        navigate={~p"/evals/sweeps/#{@agent.slug}"}
                      >
                        Sweep
                      </.button>
                    </div>
                    <.button
                      :if={@dirty?}
                      id="discard-instructions"
                      type="button"
                      intent={:tertiary}
                      phx-click="discard"
                    >
                      Discard edit
                    </.button>
                    <.button
                      id="save-instructions"
                      type="submit"
                      intent={:primary}
                      disabled={not @dirty?}
                    >
                      Save as v{@agent.version + 1}
                    </.button>
                  </div>
                </form>
                <:note :if={@agent.slug == Lead.template_slug()}>
                  Placeholders filled when a new PM is made: {"{{project}}"}, {"{{owner}}"} and {"{{review_label}}"}.
                </:note>
              </.card>

              <Sent.sent_card :if={@sent} sent={@sent} />

              <.card id="tools" title="Tools">
                <.card_refusal refusal={@refusal} card="tools" />
                <.tool_switches
                  local_choices={@local_choices}
                  tools={@version.tools}
                  tools_off={Agents.tools_off(@version)}
                  builtin_tools={@version.builtin_tools}
                  harness={@version.harness}
                />
                <:note>
                  Switches save right away, and Restore undoes any change. Permission changes apply right away. Other changes apply on the next session.
                </:note>
              </.card>

              <.card id="own-servers-card" title="Your MCP servers">
                <.live_component
                  module={OnticWeb.OwnServersSwitch}
                  id="own-servers"
                  chain={[{:agent, @agent.id}, :all]}
                  harness={@version.harness}
                />
              </.card>

              <.card id="skills-mounts" title="Skills and MCP servers">
                <.card_refusal refusal={@refusal} card="skills-mounts" />
                <.local_mounts
                  :if={@local_choices != []}
                  choices={@local_choices}
                  tools={@version.tools}
                />
                <.skills_and_mounts
                  skills={@version.skills}
                  mounts={@version.mcpd_mounts}
                  host={@host}
                  harness={@version.harness}
                  profile={@version.profile}
                  rows={@rows}
                />
              </.card>

              <.card id="runs-on" title="Runs on">
                <.card_refusal refusal={@refusal} card="runs-on" />
                <.runs_on_grid
                  rows={@rows}
                  browse={@browse}
                  harness={@version.harness}
                  profile={@version.profile}
                  model={shown_model(@browse, @definition, @browse_model)}
                  name={@agent.name}
                />
                <.effort_picker
                  harness={@version.harness}
                  profile={@version.profile}
                  model={@version.model}
                  effort={@version.effort}
                />
                <.host_affinity_picker
                  default_instance={@version.default_instance}
                  hosts={@hosts}
                />
                <:note>
                  The agent uses the saved settings in its next session.
                </:note>
              </.card>

              <.card id="permission" title="Permission">
                <.card_refusal refusal={@refusal} card="permission" />
                <.permission_picker permission={@version.permission} />
                <:note>{floor_note(@version.autonomy, @project)}</:note>
              </.card>

              <.autonomy_grants_card
                autonomy={@version.autonomy}
                project={@project}
                refusal={@refusal}
              />

              <.standing_loops_card agent={@agent} routines={@routines} watches={@watches} />
            </div>

            <.card id="history" title="Version history" class="min-w-0">
              <.card_refusal refusal={@refusal} card="history" />
              <:aside>
                <.badge tone={:quiet}>{@history_total}</.badge>
              </:aside>
              <Diff.version_list
                versions={@history}
                current={@version.n}
                open={@open_diffs}
              />
              <.button
                :if={@history_more?}
                id="versions-more"
                intent={:secondary}
                phx-click="show_versions"
                class="mt-3 w-full desk:w-auto"
              >
                Show older versions
              </.button>
            </.card>
          </div>
        </div>
      </.page>
      <:toast>
        <.toast
          :if={@archive_toast}
          id="archive-agent-toast"
          undo="undo_archive_agent"
          undo_value={%{id: @archive_toast.agent_id}}
          dismiss="dismiss_archive_toast"
        >
          {@archive_toast.text}
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end

  attr :agent, :map, required: true
  attr :runs_on, :map, required: true
  attr :pick, :map, default: nil
  attr :tag, :string, required: true
  attr :archived, :boolean, default: false

  defp agent_row(assigns) do
    ~H"""
    <div :if={@archived} class="flex items-center border-t border-line first:border-t-0">
      <.link
        navigate={~p"/agents/#{@agent.slug}"}
        id={"agent-row-" <> @agent.slug}
        class="group flex min-h-(--o-row-lg) min-w-0 flex-1 items-center gap-3 px-4 py-2.5 transition-colors duration-(--o-dur-fast) hover:bg-hover"
      >
        <.agent_mark mark={Ontic.Agents.Icon.mark_for(@pick || @agent)} />
        <span class="flex min-w-0 flex-1 flex-col gap-0.5">
          <span class="flex flex-wrap items-center gap-2">
            <b class="truncate text-body-sm leading-meta font-semibold">{@agent.name}</b>
            <.lamp kind="quiet" variant={:text} class="shrink-0">Archived</.lamp>
          </span>
          <.runs_on
            {@runs_on}
            id={"agent-runs-" <> @agent.slug}
            class="truncate text-meta text-graphite"
          />
        </span>
        <span class="shrink-0 rounded-xs bg-well px-2 py-0.5 text-caption font-semibold text-graphite max-desk:hidden">
          {@tag}
        </span>
      </.link>
      <.button
        id={"agent-restore-" <> @agent.slug}
        type="button"
        intent={:recovery}
        size="sm"
        phx-click="restore_agent"
        phx-value-id={@agent.id}
        class="mr-3 shrink-0"
      >
        Restore
      </.button>
    </div>
    <.link
      :if={not @archived}
      navigate={~p"/agents/#{@agent.slug}"}
      id={"agent-row-" <> @agent.slug}
      class="group flex min-h-(--o-row-lg) items-center gap-3 border-t border-line px-4 py-2.5 transition-colors duration-(--o-dur-fast) first:border-t-0 hover:bg-hover"
    >
      <.agent_mark mark={Ontic.Agents.Icon.mark_for(@pick || @agent)} />
      <span class="flex min-w-0 flex-1 flex-col gap-0.5">
        <b class="truncate text-body-sm leading-meta font-semibold">{@agent.name}</b>
        <.runs_on
          {@runs_on}
          id={"agent-runs-" <> @agent.slug}
          class="truncate text-meta text-graphite"
        />
      </span>
      <span class="shrink-0 rounded-xs bg-well px-2 py-0.5 text-caption font-semibold text-graphite max-desk:hidden">
        {@tag}
      </span>
      <.icon
        name="hero-chevron-right-mini"
        class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5"
      />
    </.link>
    """
  end

  defp agent_ctx(agent, params, projects) do
    lead = Enum.find_value(projects, fn {_id, p} -> p.lead_agent_id == agent.id && p end)

    %{
      dom: "agent-row-" <> agent.slug,
      x: point(params["x"]),
      y: point(params["y"]),
      agent: agent,
      chat?: agent.kind == :chat,
      protected?: Agents.protected?(agent),
      archived?: not is_nil(agent.archived_at),
      open: "/chat/" <> agent.slug,
      new_here: if(lead, do: %{project_id: lead.id, pick: "machine"}, else: %{agent: agent.slug})
    }
  end

  defp point(n) when is_integer(n), do: n
  defp point(n) when is_float(n), do: round(n)
  defp point(_n), do: 0

  attr :ctx, :map, required: true

  # Only what the agent can do: a chat agent opens its chat and a new
  # thread; every agent opens its page and copies its slug.
  defp agent_menu(assigns) do
    ~H"""
    <.context_menu
      id="agents-ctx-menu"
      label="Agent actions"
      x={@ctx.x}
      y={@ctx.y}
      close="ctx_close"
      opener={@ctx.dom}
    >
      <:item
        :if={@ctx.chat?}
        id="agents-ctx-open"
        icon="hero-chat-bubble-left-mini"
        navigate={@ctx.open}
      >
        Open chat
      </:item>
      <:item
        :if={@ctx.chat?}
        id="agents-ctx-new"
        icon="hero-pencil-square-mini"
        on_pick={JS.push(Shell.new_thread_event(), value: @ctx.new_here)}
      >
        New thread
      </:item>
      <:item
        id="agents-ctx-edit"
        icon="hero-adjustments-horizontal-mini"
        navigate={"/agents/" <> @ctx.agent.slug}
      >
        Edit agent
      </:item>
      <:item
        id="agents-ctx-artifacts"
        icon="hero-window-mini"
        navigate={"/agents/#{@ctx.agent.slug}?artifacts=1"}
      >
        Open Artifacts
      </:item>
      <:item
        id="agents-ctx-copy-slug"
        icon="hero-hashtag-mini"
        copy={@ctx.agent.slug}
        on_pick={JS.push("shell_copied", value: %{what: "slug"})}
      >
        Copy slug
      </:item>
      <:item
        :if={not @ctx.protected? and not @ctx.archived?}
        id="agents-ctx-archive"
        icon="hero-archive-box-mini"
        group={:danger}
        separated
        on_pick={JS.push("archive_agent_row", value: %{id: @ctx.agent.id})}
      >
        Archive agent
      </:item>
      <:item
        :if={@ctx.archived?}
        id="agents-ctx-restore"
        icon="hero-arrow-uturn-left-mini"
        on_pick={JS.push("restore_agent", value: %{id: @ctx.agent.id})}
      >
        Restore agent
      </:item>
    </.context_menu>
    """
  end

  # An agent's domain for the focus, from what the list already read: its
  # project's (or the project it leads), else personal when its profile is.
  defp agent_domain(agent, %{projects: projects, versions: versions, domains: domains}) do
    project =
      projects[agent.project_id] ||
        Enum.find_value(projects, fn {_id, p} -> p.lead_agent_id == agent.id && p end)

    version = versions[agent.id]

    cond do
      project ->
        project.domain

      agent.slug in DomainFocus.own_agents() ->
        nil

      version && Domains.mapped_domain(domains, {version.harness, version.profile}) == :personal ->
        :personal

      true ->
        nil
    end
  end

  defp definition_runs(version, domains) do
    %{
      harness: version.harness,
      model: version.model,
      profile: version.profile,
      domain: Domains.mapped_domain(domains, {version.harness, version.profile}) || :work,
      permission: version.permission
    }
  end

  # The effort level the definition's sessions run at
  # (ontic.agents.effort): Default and each level its harness takes,
  # one tap each, Default naming the level it runs at when Ontic can tell
  # ("Default (High)"). A move to another harness keeps it when that
  # harness takes it (Ontic.Agents.update/5).
  attr :harness, :atom, required: true
  attr :profile, :string, default: nil
  attr :model, :string, default: nil
  attr :effort, :any, required: true

  defp effort_picker(assigns) do
    default = Models.default_effort(assigns.harness, assigns.profile, assigns.model)

    assigns =
      assign(assigns,
        options:
          for(
            level <- [nil | Models.efforts(assigns.harness)],
            do: %{value: level || "", label: Models.effort_label(level, default)}
          ),
        value: (assigns.effort && to_string(assigns.effort)) || ""
      )

    ~H"""
    <div id="effort-row" class="mt-4 flex flex-wrap items-center gap-x-3 gap-y-2">
      <span class="w-16 shrink-0 text-meta font-semibold text-ink-2">Effort</span>
      <.segmented
        id="effort-picker"
        label="Effort"
        value={@value}
        name="effort"
        on_pick="pick_effort"
        options={@options}
        size="sm"
        wrap
        class="min-w-0 flex-1 max-desk:basis-full"
      />
    </div>
    """
  end

  # The new project's name, domain and lead box, under the Project select
  # while it picks a new project.
  attr :draft, :map, required: true
  attr :error, :string, default: nil
  attr :refusal, :any, required: true

  defp new_project_fields(assigns) do
    ~H"""
    <fieldset id="agent-new-project" class="-mt-2 rounded-lg border border-line px-4 pt-2 pb-2">
      <legend class="px-1 text-meta font-semibold text-graphite">New project</legend>
      <.card_refusal refusal={@refusal} card="agent-new-project" />
      <div class="grid gap-x-3 desk:grid-cols-3">
        <div class="desk:col-span-2">
          <.input
            id="agent-new-project-name"
            name="agent[new_project_name]"
            label="Project name"
            value={@draft.new_project_name}
            errors={List.wrap(@error)}
            autocomplete="off"
            phx-debounce="150"
          />
        </div>
        <div>
          <.picker
            id="agent-new-project-domain"
            name="agent[new_project_domain]"
            label="Domain"
            options={[{"Work", "work"}, {"Personal", "personal"}]}
            value={@draft.new_project_domain}
          />
          <p id="agent-new-project-domain-note" class="-mt-1 mb-2 text-meta text-graphite">
            {domain_note(@draft.new_project_domain)}
          </p>
        </div>
      </div>
      <.input
        :if={@draft.kind == :chat}
        type="checkbox"
        id="agent-new-project-lead"
        name="agent[make_lead]"
        label="Make this agent the project's PM"
        checked={@draft.make_lead?}
      />
    </fieldset>
    """
  end

  # A refused change, inside the card whose control was refused
  # (docs/design/STYLE.md, Placement): `refusal` is {card, why}, and only
  # that card draws it.
  attr :refusal, :any, required: true
  attr :card, :string, required: true

  defp card_refusal(assigns) do
    assigns = assign(assigns, :why, why(assigns.refusal, assigns.card))

    ~H"""
    <%= case @why do %>
      <% {:stale, n} -> %>
        <.refusal id="agent-refusal" class="mb-3">
          Your change did not save. This agent became v{n} while the page was open.
          <.button id="agent-reload" type="button" size="xs" phx-click="reload" class="ml-1">
            Reload
          </.button>
        </.refusal>
      <% {:refused, text} -> %>
        <.refusal id="agent-refusal" class="mb-3">{text}</.refusal>
      <% nil -> %>
    <% end %>
    """
  end

  defp why({card, why}, card), do: why
  defp why(_refusal, _card), do: nil

  defp group_heading, do: "mb-2 px-1 text-meta font-semibold text-graphite"
  defp label_class, do: "mb-1.5 block text-body-sm font-semibold"

  attr :selected, :string, default: nil

  # Reserves a stable aside height slot so selecting or clearing a blueprint
  # never shifts the header or cards below (Video P2 #15).
  defp new_blueprint_picker(assigns) do
    assigns = assign(assigns, :blueprints, Blueprints.all())

    ~H"""
    <.card id="blueprint-picker" title="Start from a blueprint">
      <:aside>
        <div
          id="blueprint-clear-slot"
          class="flex min-h-(--o-control-xs) items-center max-desk:min-h-(--o-hit)"
        >
          <.button
            :if={@selected}
            id="blueprint-clear"
            type="button"
            intent={:tertiary}
            size="xs"
            phx-click="clear_blueprint"
          >
            Clear blueprint
          </.button>
        </div>
      </:aside>
      <div
        id="blueprint-grid"
        role="radiogroup"
        aria-label="Agent blueprint"
        class="grid gap-2 sm:grid-cols-2"
      >
        <button
          :for={bp <- @blueprints}
          id={"blueprint-" <> bp.key}
          type="button"
          role="radio"
          aria-checked={to_string(@selected == bp.key)}
          phx-click="pick_blueprint"
          phx-value-key={bp.key}
          class={[
            "flex cursor-pointer items-start gap-3 rounded-lg border px-3.5 py-3 text-left transition-colors duration-(--o-dur-fast)",
            if(@selected == bp.key,
              do: "border-ink bg-raised ring-1 ring-ink",
              else: "border-edge bg-raised hover:bg-hover"
            )
          ]}
        >
          <span class="grid size-8 shrink-0 place-items-center rounded-md bg-well" aria-hidden="true">
            <.icon name={blueprint_icon(bp)} class="size-4 text-ink" />
          </span>
          <span class="flex min-w-0 flex-1 flex-col gap-0.5">
            <b class="text-body-sm font-semibold text-ink">{bp.label}</b>
            <span class="text-meta text-graphite">{bp.summary}</span>
          </span>
        </button>
      </div>
    </.card>
    """
  end

  defp blueprint_icon(bp), do: Map.get(@blueprint_icons, bp.key, bp.icon)

  # Prose an agent reads, in the sans the page reads in, in a tall field
  # that grows with it.
  defp instructions_class,
    do:
      "block leading-text max-desk:not-data-full:max-h-half-screen max-desk:data-full:max-h-none"

  # Whether the instructions run past half a phone's screen: some 14 lines of 40 letters.
  defp long?(text) do
    lines = String.split(text || "", "\n")
    Enum.sum_by(lines, &(div(String.length(&1), 40) + 1)) > 14
  end

  # On /agents/new, keep Instructions height smooth and predictable when a
  # blueprint fills a multi-paragraph prompt (Video P2 #15).
  defp new_instructions_class,
    do: "block h-56 overflow-y-auto resize-y leading-text field-sizing-fixed"

  defp kind_label(:chat), do: "Chat agent"
  defp kind_label(:worker_template), do: "Worker template"
  defp kind_label(:system), do: "System agent"

  defp project_tag(%{project_id: nil}, _projects), do: "No project"

  defp project_tag(%{project_id: id}, projects) do
    case Map.get(projects, id) do
      nil -> "No project"
      project -> project.name
    end
  end

  defp about(agent, project) do
    kind =
      case agent.kind do
        :chat -> "Chat agent"
        :worker_template -> "Worker template"
        :system -> "System agent"
      end

    case project do
      nil -> "#{kind} with no project."
      project -> "#{kind} for #{project.name}, a #{project.domain} project."
    end
  end

  defp domain_note(domain),
    do: "Starts on a #{domain} profile by default. Any profile can run it."

  @external_autonomy_keys ~w(slack_reply slack_post slack_react_mark jira_comment jira_transition jira_edit)

  defp floor_note(autonomy, project) do
    eff = Autonomy.effective(project, Autonomy.normalize(autonomy))
    external_active? = Enum.any?(@external_autonomy_keys, &(eff[&1] == true))

    if external_active? do
      "With either setting, external writes without an Allow grant below still come to you as drafts."
    else
      "With either setting, Slack and Jira posts come to you as drafts unless granted under Autonomy below."
    end
  end

  # How an icon reads in a sentence: "navy dome".
  defp icon_words(pick) do
    [shape, hue] = String.split(pick_words(pick), ", ")
    "#{hue} #{shape}"
  end

  # The icon a new chat agent will get, from the slug its name gives, or nil.
  defp preview_pick(%{kind: :chat, name: name}, live_picks) do
    case slugify(name) do
      "" -> nil
      slug -> Agents.preview_icon(slug, live_picks)
    end
  end

  defp preview_pick(_draft, _live_picks), do: nil

  defp icon_preview(nil), do: "Type a name to see the agent's icon."

  defp icon_preview(pick),
    do: "The agent gets this icon, a #{icon_words(pick)}, when you create it."

  defp field_words(:project_id), do: "the project"
  defp field_words(field), do: "the " <> (field |> to_string() |> String.replace("_", " "))

  defp and_list([one]), do: one
  defp and_list(many), do: Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)

  defp project_options(projects) do
    [{"No project", ""}] ++
      for(p <- projects, do: {"#{p.name}, #{domain_word(p.domain)}", p.id}) ++
      [{"+ Create a new project…", @new_project}]
  end

  # The model the select shows: the definition's on its own harness, else the
  # one picked for the harness on show, else the model a move there keeps.
  defp shown_model(browse, %{harness: browse, model: model}, _picked), do: model

  defp shown_model(browse, definition, picked),
    do: picked || Grid.model_for(browse, definition.model)

  defp parse_allowlist(nil), do: []

  defp parse_allowlist(raw) when is_binary(raw) do
    raw
    |> String.split(~r/[\s,]+/, trim: true)
    |> Enum.uniq()
  end

  defp parse_allowlist(_other), do: []

  defp put_or_drop_allowlist(map, key, []), do: Map.delete(map, key)
  defp put_or_drop_allowlist(map, key, list), do: Map.put(map, key, list)

  defp blank_loop_sheet do
    build_loop_sheet(
      %{
        "name" => "",
        "cadence" => "weekdays",
        "weekday" => "1",
        "time" => "09:00",
        "delivery" => "own_thread",
        "prompt" => ""
      },
      nil
    )
  end

  defp build_loop_sheet(params, error, secret? \\ false) do
    %{
      params: params,
      form: to_form(params, as: :loop),
      error: error,
      secret?: secret?
    }
  end

  defp save_loop(socket, agent, params, opts) do
    attrs = %{
      "name" => params["name"],
      "prompt" => params["prompt"],
      "agent_id" => agent.id,
      "cron" => loop_cron(params),
      "delivery" => params["delivery"] || "own_thread"
    }

    case Schedules.create(attrs, DateTime.utc_now(), opts) do
      {:ok, schedule} ->
        socket
        |> assign(loop_sheet: nil, routines: agent_routines(agent))
        |> put_flash(:info, "Added routine #{schedule.name}.")

      {:error, {:secret, _field, text}} ->
        assign(socket, :loop_sheet, build_loop_sheet(params, text, true))

      {:error, {:refused, message}} ->
        assign(socket, :loop_sheet, build_loop_sheet(params, message))

      {:error, %Ecto.Changeset{} = changeset} ->
        message = Enum.map_join(changeset.errors, " ", fn {_field, {msg, _opts}} -> msg end)
        assign(socket, :loop_sheet, build_loop_sheet(params, message))
    end
  end

  defp loop_params_from_preset(preset) do
    {cadence, weekday, time} =
      case Cadence.preset(preset.cron) do
        {:weekdays, h, m} -> {"weekdays", "1", format_clock(h, m)}
        {:daily, h, m} -> {"daily", "1", format_clock(h, m)}
        {:weekly, d, h, m} -> {"weekly", Integer.to_string(d), format_clock(h, m)}
        {:hourly, _m} -> {"hourly", "1", "09:00"}
        :custom -> {"weekdays", "1", "09:00"}
      end

    %{
      "name" => preset.name,
      "cadence" => cadence,
      "weekday" => weekday,
      "time" => time,
      "delivery" => to_string(preset[:delivery] || :own_thread),
      "prompt" => preset.prompt
    }
  end

  defp format_clock(h, m) do
    "#{String.pad_leading(Integer.to_string(h), 2, "0")}:#{String.pad_leading(Integer.to_string(m), 2, "0")}"
  end

  defp loop_cron(params) do
    {hour, minute} = parse_clock(params["time"])

    case params["cadence"] do
      "daily" ->
        Cadence.cron({:daily, hour, minute})

      "weekly" ->
        day =
          case Integer.parse(to_string(params["weekday"] || "1")) do
            {d, ""} when d in 0..6 -> d
            _ -> 1
          end

        Cadence.cron({:weekly, day, hour, minute})

      "hourly" ->
        Cadence.cron({:hourly, 0})

      _weekdays ->
        Cadence.cron({:weekdays, hour, minute})
    end
  end

  defp parse_clock(value) when is_binary(value) do
    case String.split(String.trim(value), ":") do
      [h, m] ->
        with {hour, ""} when hour in 0..23 <- Integer.parse(h),
             {minute, ""} when minute in 0..59 <- Integer.parse(m) do
          {hour, minute}
        else
          _ -> {9, 0}
        end

      _ ->
        {9, 0}
    end
  end

  defp parse_clock(_other), do: {9, 0}

  @doc "The slug a new agent's name gives: lower case, other runs as one dash."
  @spec slugify(String.t()) :: String.t()
  def slugify(name),
    do: name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")
end
