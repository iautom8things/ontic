defmodule OnticWeb.ThreadLive.RemoteAgent do
  @moduledoc """
  Edit agent on a thread of another of the owner's machines, both ends of it
  (ontic.web.threads.req.linked_agent).

  The machine that has the agent answers what a thread's owner changes most with `read_json/2`:
  the instructions, the login with its models and efforts, Run free, and the tools, skills and
  MCP servers, each by its name alone. `save_json/4` writes
  the next version there, takes the last one back or restores an earlier one, and only while the
  agent is still at the version the other machine read. It also archives the agent and brings it back. It refuses what
  its own agent page refuses.

  The machine the owner looks from reads and sends with `load/2` and `save/3`, for
  `OnticWeb.Components.LinkedAgentSheet`. The agent is that of a thread, or `{:agent, slug}`
  itself, which needs no thread (ontic.agents.linked_pages).
  """

  alias Ontic.{Agents, Autonomy, Domains, HostCatalog, OwnServers, Runtime}
  alias Ontic.Agents.{Agent, Blueprints, Presence, Version}
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Harness.Models
  alias Ontic.HostCatalog.Mcp
  alias Ontic.Mcp.Mounts
  alias Ontic.Projects.Project
  alias Ontic.Safety.AskFirst
  alias Ontic.Tools.ForLink
  alias OnticWeb.{AgentComponents, AgentHosts, AgentLive, LinkedAgents}
  alias OnticWeb.AgentLive.NewProject
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{Remote, Thread}

  @harnesses [:claude, :codex, :antigravity, :grok]
  @permissions [:run_free, :ask]
  # The agent's login while the link may not hear its name.
  @kept "kept"
  @unreadable "Ontic could not read what it sent."
  # What /agents/new starts with.
  @start %Version{tools: ["ontology.*", "status.*"], tools_off: [], skills: [], mcpd_mounts: []}
  @gone_project "That project is not offered there any more. Pick another."

  @type login :: %{
          value: String.t(),
          harness: atom(),
          label: String.t(),
          models: [%{id: String.t(), label: String.t()}],
          efforts: [String.t()],
          domain: :work | :personal | nil,
          reads: [%{server: String.t(), tool: String.t(), grant: String.t()}]
        }
  @typedoc "What an agent may hold there: the tool switches, and its machine as a `HostCatalog` snapshot."
  @type offers :: %{groups: [{String.t(), [{String.t(), String.t(), String.t()}]}], host: map()}
  @typedoc "The machines that can be its Host, and the name that its own machine has there."
  @type hosts :: %{options: [{String.t(), String.t()}], here: String.t()}
  @type agent :: %{
          name: String.t(),
          slug: String.t() | nil,
          version: pos_integer(),
          instructions: String.t(),
          login: String.t(),
          model: String.t(),
          effort: String.t(),
          permission: :run_free | :ask,
          logins: [login()],
          # nil from an Ontic that does not change the tools from here.
          offers: offers() | nil,
          tools: [String.t()],
          tools_off: [String.t()],
          builtin_tools: boolean(),
          skills: [String.t()],
          mounts: [String.t()],
          # nil from an Ontic that does not send them, as `own_servers` is.
          autonomy: map() | nil,
          inherits: map(),
          own_servers: map() | nil,
          host: String.t(),
          hosts: hosts() | nil,
          kind: :chat | :worker_template | :system | nil,
          archived?: boolean() | nil,
          threads_left: non_neg_integer()
        }

  ## The machine that has the agent

  @doc """
  The agent that Edit agent on `thread` opens for a link that serves `only` one domain, or nil:
  the one a thread of this machine links to, unless the other domain has a share in it.
  """
  @spec agent(Thread.t(), Scope.domain() | nil) :: Agent.t() | nil
  def agent(%Thread{kind: :chat, agent: %Agent{} = agent} = thread, only) do
    if (thread.record == nil or agent.slug != "plain") and Scope.edits?(only, agent), do: agent
  end

  def agent(_thread, _only), do: nil

  @doc """
  What the sheet on the machine `asker` shows of `agent`, with the logins of this machine that a
  link for `only` may name.
  """
  @spec read_json(Agent.t(), Scope.domain() | nil, String.t() | nil) :: map()
  def read_json(agent, only, asker \\ nil) do
    version = Agents.current_version(agent)
    logins = logins(agent, version, only)
    [current | _others] = Enum.filter(logins, &(&1.pair == pair(version)))

    %{
      "slug" => agent.slug,
      "name" => agent.name,
      "kind" => agent.kind,
      "version" => version.n,
      "instructions" => version.instructions,
      "login" => current.value,
      "model" => version.model,
      "effort" => version.effort,
      "permission" => version.permission,
      # nil for one that is never archived, as from an Ontic that does not archive from there.
      "archived" => if(not Agents.protected?(agent), do: agent.archived_at != nil),
      "logins" => Enum.map(logins, &Map.delete(&1, :pair))
    }
    |> Map.merge(holds_json(version, only))
    |> Map.merge(AgentHosts.json(version.default_instance, only, asker))
    |> Map.merge(%{
      "inherits" => Autonomy.effective(project(agent), nil),
      "own_servers" => own_servers(agent)
    })
  end

  defp project(%{project_id: nil}), do: nil
  defp project(%{project_id: id}), do: Ontic.Projects.get(id, as: :owner)

  defp own_servers(agent) do
    %{pick: pick, default: default, on?: on?} = OwnServers.state([{:agent, agent.id}, :all])
    %{"pick" => pick, "default" => default, "on" => on?}
  end

  # The tools, skills and MCP servers of `version`, and what else it could have. A link for one
  # domain hears of none that only the other one reaches, and no link how a server is reached.
  defp holds_json(version, only) do
    shown = shown(version, only)

    %{
      "tools" => shown.tools,
      "tools_off" => Agents.tools_off(version),
      "builtin_tools" => version.builtin_tools,
      "skills" => shown.skills,
      "mounts" => shown.mcpd_mounts,
      "offers" => offers(only),
      "autonomy" => version.autonomy || %{}
    }
  end

  defp shown(version, only), do: ForLink.fenced(version, ForLink.view(only))

  defp offers(only) do
    HostCatalog.look()
    host = HostCatalog.snapshot()
    marks = only && Domains.snapshot(nil)
    serves? = &Mcp.serves?(&1, only, marks)

    %{
      "groups" =>
        for(
          {title, rows} <- AgentComponents.tool_groups(),
          do: [title, Enum.map(rows, &Tuple.to_list/1)]
        ),
      "skills" => skills(host, only),
      "mounts" =>
        for %{name: name, profiles: profiles} <- host.mounts, serves?.(profiles) do
          %{"name" => name, "profiles" => profiles && Enum.filter(profiles, &serves?.([&1]))}
        end,
      "looked" => host.checked_at != nil,
      "mcpd_off" => host.mcpd_off?,
      "profileless" => host.profileless?
    }
  end

  defp skills(host, nil),
    do:
      for(
        s <- host.skills,
        do: %{"name" => s.name, "description" => s.description, "link" => s.link}
      )

  # A skill has no domain, so such a link is offered those that the agents it sees have.
  defp skills(_host, only) do
    {own, _opened} = only |> ForLink.view() |> ForLink.agents()
    names = for {_agent, version, _project} <- own, name <- version.skills, do: name
    for name <- names |> Enum.uniq() |> Enum.sort(), do: %{"name" => name}
  end

  @doc """
  Saves what `params` change as the next version, or with `undo` the version before again and with
  `restore` that one, when the agent is still at their `version`. Answers `read_json/2` with
  the new version as `saved`, or the version somebody else saved as `stale`. With `archive` it
  archives the agent, and says as `threads_left` how many threads left the sidebar with it, or
  brings it back on false, at whatever version it is. `own_servers` (on, off or default) is the
  switch of its page for "Your MCP servers", which no version holds.
  """
  @spec save_json(Agent.t(), map(), Scope.domain() | nil, Ontic.Ledger.actor()) ::
          {:ok, map()} | {:error, String.t()}
  def save_json(agent, %{"archive" => archive?}, only, actor) when is_boolean(archive?) do
    done = if archive?, do: Agents.archive(actor, agent), else: Agents.unarchive(actor, agent)

    case done do
      {:ok, agent} -> {:ok, agent |> read_json(only, asker(actor)) |> put_left(agent, archive?)}
      {:error, :protected} -> {:error, "Core system agents cannot be archived."}
      {:error, _reason} -> {:error, "Ontic could not save that. Try again."}
    end
  end

  def save_json(agent, %{"own_servers" => pick}, only, actor) when pick in ~w(on off default) do
    value = %{"on" => true, "off" => false, "default" => nil}[pick]

    case OwnServers.set(actor, {:agent, agent.id}, value) do
      :ok -> {:ok, read_json(agent, only, asker(actor))}
      {:error, _reason} -> {:error, "Ontic could not save the switch. Pick again."}
    end
  end

  def save_json(agent, %{"version" => n} = params, only, actor) when is_integer(n) and n > 0 do
    before = Agents.current_version(agent)

    case write(agent, before, params, only, actor) do
      {:ok, %{agent: agent, version: version}} ->
        live_permission(agent, before, version)
        {:ok, agent |> read_json(only, asker(actor)) |> Map.put("saved", version.n)}

      {:error, :no_change} ->
        {:ok, read_json(agent, only, asker(actor))}

      {:error, {:stale, n}} ->
        {:ok, %{"stale" => n}}

      {:error, {kind, words}} when kind in [:refused, :domain_rule] ->
        {:error, words}

      {:error, words} when is_binary(words) ->
        {:error, words}

      {:error, _reason} ->
        {:error, "Nothing saved. Check the instructions, the login, the model and the effort."}
    end
  end

  def save_json(_agent, _params, _only, _actor), do: {:error, "Name the version you changed."}

  defp asker({:owner, "peer:" <> name}), do: name
  defp asker(_here), do: nil

  defp put_left(json, agent, true),
    do: Map.put(json, "threads_left", Presence.thread_count(agent))

  defp put_left(json, _agent, false), do: json

  defp write(agent, %{n: n}, %{"undo" => true, "version" => n}, only, actor) when n > 1 do
    if restores?(agent, n - 1, only),
      do: Agents.restore_version(actor, agent, n - 1, n),
      else: {:error, "Undo that on #{Ontic.Instances.name()}."}
  end

  defp write(agent, %{n: n}, %{"restore" => k, "version" => n}, only, actor) when k in 1..n//1 do
    if restores?(agent, k, only),
      do: Agents.restore_version(actor, agent, k, n),
      else: {:error, "Restore that on #{Ontic.Instances.name()}."}
  end

  defp write(_agent, %{n: n}, %{"version" => n, "restore" => _none}, _only, _actor),
    do: {:error, "There is no such version."}

  defp write(_agent, %{n: n}, params, _only, _actor)
       when is_map_key(params, "undo") or is_map_key(params, "restore"),
       do: {:error, {:stale, n}}

  defp write(agent, before, %{"version" => n} = params, only, actor) do
    with :ok <- Agents.check_version(%{agent | version: before.n}, n, nil),
         {:ok, attrs} <- attrs(agent, before, params, only),
         {:ok, host} <- AgentHosts.picked(params, before.default_instance, only, asker(actor)),
         attrs = Map.merge(attrs, host),
         do: Agents.update(actor, agent, attrs, n)
  end

  # A link brings back only what its history shows, on a login it may name.
  defp restores?(agent, k, only) do
    k >= LinkedAgents.first_version(agent, only) and
      Enum.any?(Agents.versions(agent), &(&1.n == k and Domains.shown?(only, pair(&1))))
  end

  @doc """
  What New agent there offers a link that serves `only` one domain: the projects and logins of
  that domain, and the login, model and permission it starts with, as /agents/new here does.
  """
  @spec new_json(Scope.domain() | nil, String.t() | nil) :: map()
  def new_json(only, asker \\ nil) do
    logins = new_logins(only)
    agent = Ontic.Threads.default_agent()
    version = agent && Agents.current_version(agent)
    login = Enum.find(logins, List.first(logins), &(version != nil and &1.pair == pair(version)))
    models = if login, do: Enum.map(login.models, & &1.id), else: []
    native? = login != nil and Runtime.Profiles.native_policy?(login.harness)

    %{
      "projects" =>
        for p <- projects(only) do
          %{id: p.id, name: p.name, domain: p.domain, inherits: Autonomy.effective(p, nil)}
        end,
      "inherits" => Autonomy.effective(nil, nil),
      "logins" => Enum.map(logins, &Map.delete(&1, :pair)),
      "login" => login && login.value,
      "model" => Enum.find(models, List.first(models), &(version != nil and &1 == version.model)),
      "permission" => AskFirst.default(if(native?, do: :ask, else: :run_free)),
      "blueprints" => blueprints(only),
      # The domains that a new project can have, from an Ontic that makes one with the agent.
      "new_project" => if(only, do: [only], else: [:work, :personal])
    }
    |> Map.merge(holds_json(@start, only))
    |> Map.merge(AgentHosts.json(nil, only, asker))
  end

  # A link for one domain gets a blueprint without the servers that it may not hear of.
  defp blueprints(only) do
    served = for %{"name" => name} <- offers(only)["mounts"], do: name

    for bp <- Blueprints.all() do
      %{
        "key" => bp.key,
        "label" => bp.label,
        "summary" => bp.summary,
        "kind" => bp.kind,
        "instructions" => String.trim(bp.instructions),
        "tools" => bp.tools,
        "skills" => bp.skills,
        "mounts" =>
          if(only, do: Enum.filter(bp.mcpd_mounts, &(&1 in served)), else: bp.mcpd_mounts),
        "builtin_tools" => bp.builtin_tools,
        "permission" => AskFirst.default(bp.permission),
        "autonomy" => Autonomy.normalize(bp.autonomy),
        # For a page that does not show the autonomy.
        "allows" =>
          for(
            {key, true} <- Autonomy.normalize(bp.autonomy),
            do: AgentComponents.autonomy_label(key)
          )
      }
    end
  end

  @doc """
  Makes the agent that `params` name at v1, and answers its slug. Without `tools`, as from an
  older Ontic, it has those that /agents/new starts with. A link that serves `only` one domain makes one that it then sees, and never
  hears whose a name that is taken is.
  """
  @spec create_json(map(), Scope.domain() | nil, Ontic.Ledger.actor()) ::
          {:ok, map()} | {:error, String.t()}
  def create_json(params, only, actor) do
    name = if is_binary(params["name"]), do: String.trim(params["name"]), else: ""
    kind = atom(params["kind"], [:chat, :worker_template])
    project = Enum.find(projects(only), &(&1.id == params["project"]))

    cond do
      name == "" -> {:error, "Give the agent a name."}
      kind == nil -> {:error, "Pick Chat agent or Worker template."}
      project == nil and params["project"] not in ["", nil] -> {:error, @gone_project}
      true -> create(%{name: name, kind: kind}, project, params, only, actor)
    end
  end

  defp create(basics, project, params, only, actor) do
    with {:ok, wanted} <- wanted(params["new_project"], only),
         {:ok, login, picked} <- picks(new_logins(only), params),
         true <- project != nil or wanted != nil or marked?(only, pair(picked)),
         {:ok, role} <- role(params["blueprint"]),
         {:ok, holds} <- holds(@start, params, login, true, only),
         {:ok, autonomy} <- autonomy(params),
         {:ok, host} <- AgentHosts.picked(params, nil, only, asker(actor)),
         attrs =
           [
             picked,
             role,
             Map.take(@start, ~w(tools tools_off skills mcpd_mounts builtin_tools)a),
             holds,
             autonomy,
             host
           ]
           |> Enum.reduce(basics, &Map.merge(&2, &1))
           |> Map.merge(%{
             slug: AgentLive.slugify(basics.name),
             project_id: project && project.id
           }),
         {:ok, json} <- make(actor, attrs, wanted) do
      {:ok, json}
    else
      false -> {:error, "Pick a project, or a login that is marked #{only}."}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, not_made(changeset, only)}
      {:error, {:no_project, words}} -> {:error, no_project(params["new_project"], words, only)}
      {:error, {why, words}} when why in [:refused, :domain_rule] -> {:error, words}
      {:error, words} when is_binary(words) -> {:error, words}
      {:error, _reason} -> {:error, "Ontic could not make that agent. Try again."}
    end
  end

  defp make(actor, attrs, nil) do
    with {:ok, %{agent: agent}} <- Agents.create(actor, attrs),
         do: {:ok, %{"slug" => agent.slug, "name" => agent.name}}
  end

  # Of a project that was made without all of its agent, the page here says so and goes on there.
  defp make(actor, attrs, wanted) do
    case NewProject.create(actor, attrs, wanted) do
      {:ok, _project, agent, words} ->
        {:ok, %{"slug" => agent.slug, "name" => agent.name, "said" => words}}

      {:partly, project, words} ->
        {:ok, %{"project" => project.slug, "partly" => words}}

      {:refused, of, words} when of in [:name, :project] ->
        {:error, {:no_project, words}}

      {:refused, _agent_or_login, reason} ->
        {:error, reason}
    end
  end

  defp wanted(nil, _only), do: {:ok, nil}

  defp wanted(%{"name" => "" <> _ = name} = project, only) do
    case atom(project["domain"], [:work, :personal]) do
      nil ->
        {:error, "Pick Work or Personal for the new project."}

      domain when only not in [nil, domain] ->
        {:error, "This machine takes a new project for #{only} alone from yours."}

      domain ->
        lead? = project["lead"] == true
        {:ok, %{name: name, domain: domain, lead?: lead?, closed?: only != nil}}
    end
  end

  defp wanted(_unreadable, _only), do: {:error, "Name the new project."}

  # Whoever has the name may be of the other domain.
  defp no_project(%{"name" => name}, words, only) do
    if only == nil or Project.slugify(name) in [nil, ""],
      do: words,
      else: "A project on #{Ontic.Instances.name()} cannot take that name. Pick another one."
  end

  # What only a blueprint says of an agent. The rest of it stands in the form.
  defp role(none) when none in [nil, ""], do: {:ok, %{autonomy: %{}}}

  defp role(key) do
    case Blueprints.get(key) do
      nil -> {:error, "#{Ontic.Instances.name()} does not have that blueprint. Pick another."}
      bp -> {:ok, %{blueprint_role: bp.key, autonomy: Autonomy.normalize(bp.autonomy)}}
    end
  end

  # An agent without a project is of the domain that its login is marked with.
  defp marked?(nil, _login), do: true
  defp marked?(only, login), do: Domains.mapped_domain(Domains.snapshot(nil), login) == only

  # Whoever has the name may be of the other domain, or Ontic's own.
  defp not_made(%{errors: [{:slug, {"has already been taken", _}} | _]}, only) when only != nil,
    do: "An agent on #{Ontic.Instances.name()} cannot take that name. Pick another one."

  defp not_made(changeset, _only), do: AgentLive.changeset_words(changeset)

  defp projects(only),
    do: for(p <- Ontic.Projects.list(as: :owner), only in [nil, p.domain], do: p)

  # No login is the agent's own yet, so each stands as it is.
  defp new_logins(only) do
    {pairs, _refused, _domains} = Thread.choices(%Thread{kind: :chat})
    none = %{harness: nil, profile: nil, model: nil}

    for %{label: label} = login <- pairs,
        Domains.shown?(only, pair(login)),
        do: login(pair(login), value(pair(login)), label, none)
  end

  defp attrs(agent, before, params, only) do
    with {:ok, login, picked} <- picks(logins(agent, before, only), params),
         {:ok, holds} <- holds(before, params, login, login.pair != pair(before), only),
         {:ok, autonomy} <- autonomy(params),
         do: {:ok, picked |> Map.merge(holds) |> Map.merge(autonomy)}
  end

  # An older page sends no autonomy, so it stays as it is, or as the blueprint has it.
  defp autonomy(%{"autonomy" => map}) do
    with {:ok, map} <- Autonomy.validate(map), do: {:ok, %{autonomy: map}}
  end

  defp autonomy(_older), do: {:ok, %{}}

  # The tools, skills and MCP servers that `params` name, as attributes of the next version after
  # `before`. What the link does not hear of stays. A name that it was not offered reads as one
  # that is not here. An older Ontic sends none, and a new login still takes its own local reads.
  defp holds(before, params, login, moved?, _only) when not is_map_key(params, "tools"),
    do: {:ok, if(moved?, do: %{tools: Mounts.keep(before.tools, login.reads)}, else: %{})}

  defp holds(before, params, login, moved?, only) do
    shown = shown(before, only)
    keep = &if(moved?, do: Mounts.keep(&1, login.reads), else: &1)
    [tools, off, skills] = for key <- ~w(tools tools_off skills), do: names(params[key])
    mounts = if names(params["mounts"]), do: Version.normalize_mounts(params["mounts"])
    offers = if only, do: offers(only)
    offered = fn kind -> for %{"name" => name} <- offers[kind], do: name end

    cond do
      nil in [tools, off, skills, mounts] or not is_boolean(params["builtin_tools"]) ->
        {:error, "Nothing saved. The tools, skills and MCP servers did not arrive."}

      name = Enum.find(keep.(tools) -- shown.tools, &(not tool?(&1, login))) ->
        {:error, not_here("tool", name)}

      name = only && List.first((skills -- shown.skills) -- offered.("skills")) ->
        {:error, not_here("skill", name)}

      name = only && List.first((mounts -- shown.mcpd_mounts) -- offered.("mounts")) ->
        {:error, not_here("MCP server", name)}

      true ->
        tools = before.tools |> chosen(shown.tools, tools) |> keep.()
        off = Enum.filter(off, &(&1 in Ontic.Tools.starts())) -- Ontic.Tools.starts(tools)

        {:ok,
         Map.merge(switched(before, tools, off), %{
           builtin_tools: params["builtin_tools"],
           skills: chosen(before.skills, shown.skills, skills),
           mcpd_mounts: chosen(before.mcpd_mounts, shown.mcpd_mounts, mounts)
         })}
    end
  end

  defp tool?(grant, login),
    do: AgentComponents.known_tool?(grant) or Enum.any?(login.reads, &(&1.grant == grant))

  defp not_here(what, name),
    do: "Nothing saved. #{Ontic.Instances.name()} offers no #{what} named #{name}."

  # A save that changes nothing is none, also when a switch went off and on again.
  defp chosen(before, shown, picked) do
    if Enum.sort(picked) == Enum.sort(shown), do: before, else: (before -- shown) ++ picked
  end

  # A version from before a tool could be switched off keeps saying so until one is.
  defp switched(before, tools, off) do
    if tools == before.tools and Enum.sort(off) == Enum.sort(Agents.tools_off(before)),
      do: %{},
      else: %{tools: tools, tools_off: off}
  end

  defp names(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: list |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()
  end

  defp names(_none), do: nil

  defp picks(logins, params) do
    login = Enum.find(logins, &(&1.value == params["login"]))
    permission = atom(params["permission"], @permissions)

    cond do
      not is_binary(params["instructions"]) ->
        {:error, "Nothing saved. The instructions did not arrive."}

      login == nil ->
        {:error, "That login is not offered there any more. Pick another."}

      not Enum.any?(login.models, &(&1.id == params["model"])) ->
        {:error, "Pick a model that login offers."}

      params["effort"] not in ["", nil | login.efforts] ->
        {:error, "Pick an effort that model takes."}

      permission == nil ->
        {:error, "Pick Run free or Ask me."}

      true ->
        {harness, profile} = login.pair

        {:ok, login,
         %{
           instructions: params["instructions"],
           harness: harness,
           profile: profile,
           model: params["model"],
           effort: if(params["effort"] != "", do: params["effort"]),
           permission: permission
         }}
    end
  end

  # The logins that work there now, and the agent's own also when it does not or has no name here.
  defp logins(agent, version, only) do
    {pairs, _refused, _domains} = Thread.choices(thread(agent, version))
    own = pair(version)

    offered =
      for %{label: label} = login <- pairs,
          Domains.shown?(only, pair(login)),
          do: login(pair(login), value(pair(login)), label, version)

    cond do
      Enum.any?(offered, &(&1.pair == own)) ->
        offered

      Domains.shown?(only, own) ->
        [login(own, value(own), Thread.pair_label(version.harness, version.profile), version)] ++
          offered

      true ->
        [
          %{login(own, @kept, Models.name(version.harness), version) | reads: [], domain: nil}
          | offered
        ]
    end
  end

  # A template runs no chat of its own, and may run on the logins that a chat of it could.
  defp thread(agent, version) do
    with nil <- Thread.load(agent.slug) do
      project = agent.project_id && Ontic.Projects.get(agent.project_id, as: :owner)
      %Thread{kind: :chat, agent: agent, version: version, project: project}
    end
  end

  defp login({harness, profile} = pair, value, label, version) do
    entries = Models.entries(harness, profile)
    own? = pair == pair(version) and not Enum.any?(entries, &(&1.id == version.model))
    own = if own?, do: [%{id: version.model, label: Models.label(version.model)}], else: []

    %{
      pair: pair,
      value: value,
      harness: harness,
      label: label,
      domain: Domains.domain_of(pair),
      models: for(entry <- own ++ entries, do: %{id: entry.id, label: entry.label}),
      efforts: Models.efforts(harness),
      # The approved reads of the domain it is of, by server and tool alone.
      reads:
        for(read <- Mounts.choices(Domains.domain_of(pair)), do: Map.delete(read, :transport))
    }
  end

  defp pair(%{harness: harness, profile: profile}), do: {harness, profile}
  defp value({harness, profile}), do: "#{harness}:#{profile}"

  # The agent's own chat takes a new permission at once, as from its page there. A project
  # thread keeps its own.
  defp live_permission(_agent, %{permission: same}, %{permission: same}), do: :ok

  defp live_permission(%{kind: :chat, id: id}, _before, %Version{permission: permission}) do
    with session when is_binary(session) <- Runtime.lookup({:chat, id}),
         do: Runtime.Session.set_permission(session, permission)

    :ok
  end

  defp live_permission(_agent, _before, _version), do: :ok

  ## The machine the owner looks from

  @typedoc "The slug of the agent's thread, or the agent itself."
  @type address :: String.t() | {:agent, String.t()}

  @doc """
  The agent of the thread `slug` on `instance`, or why it cannot be read. An agent by its own slug
  is `:gone` when that machine lets this one change it no more.
  """
  @spec load(String.t(), address()) :: {:ok, agent()} | :gone | {:error, String.t()}
  def load(instance, {:agent, slug}) do
    answer = Fleet.get_agent_edit(instance, slug)
    if gone?(answer), do: :gone, else: read(answer, instance)
  end

  def load(instance, slug), do: instance |> Fleet.read_thread(slug, ["agent"]) |> read(instance)

  @doc """
  Sends `body` (`save_json/4`) there: saved as a version, changed there since, or the agent as it
  is now, after an archive or when there was nothing to save.
  """
  @spec save(String.t(), address(), map()) ::
          {:ok, agent()}
          | {:saved, pos_integer(), agent()}
          | {:stale, pos_integer()}
          | :gone
          | {:error, String.t()}
  def save(instance, {:agent, slug}, body) do
    answer = Fleet.save_agent(instance, slug, body)
    if gone?(answer), do: :gone, else: saved(answer, instance)
  end

  def save(instance, slug, body),
    do: instance |> Fleet.thread_action(slug, :agent, body) |> saved(instance)

  @doc "What a new agent on `instance` can be made from, or why it cannot be read."
  @spec load_new(String.t()) :: {:ok, map()} | :gone | {:error, String.t()}
  def load_new(instance) do
    case Fleet.get_new_agent(instance) do
      {:ok, %{"projects" => projects, "logins" => logins} = json}
      when is_list(projects) and is_list(logins) ->
        read_new(json, Enum.flat_map(logins, &read_login/1), instance)

      {:ok, _unreadable} ->
        {:error, @unreadable}

      {:error, reason} = answer ->
        if gone?(answer), do: :gone, else: {:error, Remote.act_words(reason, instance)}
    end
  end

  defp read_new(_json, [], instance),
    do: {:error, "#{instance} has no login that a new agent can run on from here."}

  defp read_new(json, [first | _] = logins, instance) do
    login = Enum.find(logins, first, &(&1.value == json["login"]))
    models = Enum.map(login.models, & &1.id)

    {:ok,
     %{
       logins: logins,
       login: login.value,
       model: Enum.find(models, List.first(models) || "", &(&1 == json["model"])),
       permission: atom(json["permission"], @permissions) || :ask,
       new_project: for(d <- texts(json["new_project"]), d = atom(d, [:work, :personal]), do: d),
       blueprints: json["blueprints"] |> List.wrap() |> Enum.flat_map(&read_blueprint/1),
       projects:
         for(
           %{"id" => "" <> _ = id, "name" => "" <> _ = name} = project <- json["projects"],
           do: %{
             id: id,
             name: name,
             domain: atom(project["domain"], [:work, :personal]),
             inherits: Autonomy.normalize(project["inherits"])
           }
         )
     }
     |> Map.merge(read_holds(json, instance))}
  end

  defp read_blueprint(%{"key" => "" <> _ = key, "label" => "" <> _ = label} = json) do
    [
      %{
        key: key,
        label: label,
        summary: json["summary"],
        allows: texts(json["allows"]),
        form: %{
          "kind" => json["kind"],
          "instructions" => json["instructions"],
          "tools" => texts(json["tools"]),
          "skills" => texts(json["skills"]),
          "mounts" => texts(json["mounts"]),
          "builtin_tools" => json["builtin_tools"] != false,
          "permission" => json["permission"],
          "autonomy" => Autonomy.normalize(json["autonomy"])
        }
      }
    ]
  end

  defp read_blueprint(_unreadable), do: []

  @doc """
  Makes an agent on `instance` (`create_json/3`), and answers its slug there with what that
  machine said of a new project, or the slug of a project that was made without all of the agent.
  """
  @spec create(String.t(), map()) ::
          {:ok, String.t(), String.t() | nil}
          | {:partly, String.t(), String.t()}
          | :gone
          | {:error, String.t()}
  def create(instance, body) do
    case Fleet.create_agent(instance, body) do
      {:ok, %{"slug" => "" <> _ = slug} = json} ->
        {:ok, slug, json["said"]}

      {:ok, %{"project" => "" <> _ = project, "partly" => "" <> _ = words}} ->
        {:partly, project, words}

      {:ok, _unreadable} ->
        {:error, @unreadable}

      {:error, reason} = answer ->
        if gone?(answer), do: :gone, else: {:error, Remote.act_words(reason, instance)}
    end
  end

  defp gone?({:error, why}), do: LinkedAgents.gone?(why)
  defp gone?(_answer), do: false

  defp saved(answer, instance) do
    case {answer, read(answer, instance)} do
      {{:ok, %{"stale" => n}}, _unread} when is_integer(n) -> {:stale, n}
      {{:ok, %{"saved" => n}}, {:ok, agent}} when is_integer(n) -> {:saved, n, agent}
      {_answer, read} -> read
    end
  end

  defp read({:error, reason}, instance), do: {:error, Remote.act_words(reason, instance)}

  defp read(
         {:ok,
          %{
            "name" => "" <> _ = name,
            "version" => version,
            "instructions" => "" <> _ = instructions,
            "login" => login,
            "model" => model,
            "logins" => logins
          } = json},
         instance
       )
       when is_integer(version) and is_list(logins) do
    logins = Enum.flat_map(logins, &read_login/1)

    if Enum.any?(logins, &(&1.value == login)),
      do:
        {:ok,
         %{
           name: name,
           # nil from an older Ontic, and then nothing leads to the agent's own page.
           slug: if(is_binary(json["slug"]), do: json["slug"]),
           kind: atom(json["kind"], [:chat, :worker_template, :system]),
           version: version,
           instructions: instructions,
           login: login,
           model: model,
           effort: json["effort"] || "",
           permission: atom(json["permission"], @permissions) || :ask,
           logins: logins,
           archived?: if(is_boolean(json["archived"]), do: json["archived"]),
           # An older Ontic does not say.
           threads_left: count(json["threads_left"])
         }
         |> Map.merge(read_holds(json, instance))},
      else: {:error, @unreadable}
  end

  defp read(_other, _instance), do: {:error, @unreadable}

  defp read_holds(json, instance) do
    %{
      offers: read_offers(json["offers"], instance),
      tools: texts(json["tools"]),
      tools_off: texts(json["tools_off"]),
      builtin_tools: json["builtin_tools"] != false,
      skills: texts(json["skills"]),
      mounts: texts(json["mounts"]),
      autonomy: if(is_map(json["inherits"]), do: Autonomy.normalize(json["autonomy"])),
      inherits: Autonomy.normalize(json["inherits"]),
      own_servers: if(is_map(json["own_servers"]), do: json["own_servers"]),
      host: if(is_binary(json["host"]), do: json["host"], else: ""),
      hosts: read_hosts(json["hosts"])
    }
  end

  # nil from an Ontic that does not change the Host from here.
  defp read_hosts(%{"options" => [_ | _] = options, "here" => "" <> _ = here}) do
    %{
      options:
        for(
          %{"value" => "" <> _ = value, "label" => "" <> _ = label} <- options,
          do: {label, value}
        ),
      here: here
    }
  end

  defp read_hosts(_older), do: nil

  defp read_offers(%{"groups" => groups, "skills" => skills, "mounts" => mounts} = json, instance)
       when is_list(groups) and is_list(skills) and is_list(mounts) do
    %{
      groups:
        for(
          [title, rows] <- groups,
          do: {title, for([grant, label, about] <- rows, do: {grant, label, about})}
        ),
      host: %{
        on: instance,
        checked_at: if(json["looked"] == true, do: DateTime.utc_now()),
        skills:
          for %{"name" => name} = skill <- skills do
            %{
              name: name,
              description: skill["description"],
              link: atom(skill["link"], [:broken, :worktree])
            }
          end,
        mounts:
          for(
            %{"name" => name} = mount <- mounts,
            do: %{name: name, profiles: mount["profiles"] && texts(mount["profiles"])}
          ),
        mcpd_off?: json["mcpd_off"] == true,
        profileless?: json["profileless"] == true
      }
    }
  end

  defp read_offers(_older, _instance), do: nil

  defp texts(list), do: for("" <> _ = text <- List.wrap(list), do: text)

  defp read_login(
         %{"value" => "" <> _ = value, "label" => "" <> _ = label, "models" => models} = json
       )
       when is_list(models) do
    [
      %{
        value: value,
        harness: atom(json["harness"], @harnesses),
        label: label,
        domain: atom(json["domain"], [:work, :personal]),
        models: for(%{"id" => id, "label" => label} <- models, do: %{id: id, label: label}),
        efforts: for("" <> _ = level <- List.wrap(json["efforts"]), do: level),
        reads:
          for(
            %{"server" => server, "tool" => tool, "grant" => grant} <- List.wrap(json["reads"]),
            do: %{server: server, tool: tool, grant: grant}
          )
      }
    ]
  end

  defp read_login(_unreadable), do: []

  defp count(n) when is_integer(n) and n > 0, do: n
  defp count(_none), do: 0

  defp atom(value, allowed), do: Enum.find(allowed, &(to_string(&1) == value))
end
