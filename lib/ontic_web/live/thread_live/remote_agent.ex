defmodule OnticWeb.ThreadLive.RemoteAgent do
  @moduledoc """
  Edit agent on a thread of another of the owner's machines, both ends of it
  (ontic.web.threads.req.linked_agent).

  The machine that has the agent answers what a thread's owner changes most with `read_json/2`:
  the instructions, the login with its models and efforts, and Run free. `save_json/4` writes
  the next version there, takes the last one back or restores an earlier one, and only while the
  agent is still at the version the other machine read. It also archives the agent and brings it back. It refuses what
  its own agent page refuses.

  The machine the owner looks from reads and sends with `load/2` and `save/3`, for
  `OnticWeb.Components.LinkedAgentSheet`. The agent is that of a thread, or `{:agent, slug}`
  itself, which needs no thread (ontic.agents.linked_pages).
  """

  alias Ontic.{Agents, Domains, Runtime}
  alias Ontic.Agents.{Agent, Presence, Version}
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Harness.Models
  alias Ontic.Mcp.Mounts
  alias OnticWeb.{AgentLive, LinkedAgents}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{Remote, Thread}

  @harnesses [:claude, :codex, :antigravity, :grok]
  @permissions [:run_free, :ask]
  # The agent's login while the link may not hear its name.
  @kept "kept"
  @unreadable "Ontic could not read what it sent."
  @gone_project "That project is not offered there any more. Pick another."

  @type login :: %{
          value: String.t(),
          harness: atom(),
          label: String.t(),
          models: [%{id: String.t(), label: String.t()}],
          efforts: [String.t()]
        }
  @type agent :: %{
          name: String.t(),
          version: pos_integer(),
          instructions: String.t(),
          login: String.t(),
          model: String.t(),
          effort: String.t(),
          permission: :run_free | :ask,
          logins: [login()],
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

  @doc "What the sheet shows of `agent`, with the logins of this machine a link for `only` may name."
  @spec read_json(Agent.t(), Scope.domain() | nil) :: map()
  def read_json(agent, only) do
    version = Agents.current_version(agent)
    logins = logins(agent, version, only)
    [current | _others] = Enum.filter(logins, &(&1.pair == pair(version)))

    %{
      "name" => agent.name,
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
  end

  @doc """
  Saves what `params` change as the next version, or with `undo` the version before again and with
  `restore` that one, when the agent is still at their `version`. Answers `read_json/2` with
  the new version as `saved`, or the version somebody else saved as `stale`. With `archive` it
  archives the agent, and says as `threads_left` how many threads left the sidebar with it, or
  brings it back on false, at whatever version it is.
  """
  @spec save_json(Agent.t(), map(), Scope.domain() | nil, Ontic.Ledger.actor()) ::
          {:ok, map()} | {:error, String.t()}
  def save_json(agent, %{"archive" => archive?}, only, actor) when is_boolean(archive?) do
    done = if archive?, do: Agents.archive(actor, agent), else: Agents.unarchive(actor, agent)

    case done do
      {:ok, agent} -> {:ok, agent |> read_json(only) |> put_left(agent, archive?)}
      {:error, :protected} -> {:error, "Core system agents cannot be archived."}
      {:error, _reason} -> {:error, "Ontic could not save that. Try again."}
    end
  end

  def save_json(agent, %{"version" => n} = params, only, actor) when is_integer(n) and n > 0 do
    before = Agents.current_version(agent)

    case write(agent, before, params, only, actor) do
      {:ok, %{agent: agent, version: version}} ->
        live_permission(agent, before, version)
        {:ok, agent |> read_json(only) |> Map.put("saved", version.n)}

      {:error, :no_change} ->
        {:ok, read_json(agent, only)}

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
  @spec new_json(Scope.domain() | nil) :: map()
  def new_json(only) do
    logins = new_logins(only)
    agent = Ontic.Threads.default_agent()
    version = agent && Agents.current_version(agent)
    login = Enum.find(logins, List.first(logins), &(version != nil and &1.pair == pair(version)))
    models = if login, do: Enum.map(login.models, & &1.id), else: []
    native? = login != nil and Runtime.Profiles.native_policy?(login.harness)

    %{
      "projects" => for(p <- projects(only), do: %{id: p.id, name: p.name, domain: p.domain}),
      "logins" => Enum.map(logins, &Map.delete(&1, :pair)),
      "login" => login && login.value,
      "model" => Enum.find(models, List.first(models), &(version != nil and &1 == version.model)),
      "permission" => if(native?, do: :ask, else: :run_free)
    }
  end

  @doc """
  Makes the agent that `params` name at v1, with the tools that /agents/new starts with, and
  answers its slug. A link that serves `only` one domain makes one that it then sees, and never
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
    with {:ok, _login, picked} <- picks(new_logins(only), params),
         true <- project != nil or marked?(only, pair(picked)),
         attrs =
           basics
           |> Map.merge(picked)
           |> Map.merge(%{
             slug: AgentLive.slugify(basics.name),
             project_id: project && project.id,
             tools: ["ontology.*", "status.*"],
             tools_off: [],
             skills: [],
             mcpd_mounts: [],
             builtin_tools: true,
             autonomy: %{}
           }),
         {:ok, %{agent: agent}} <- Agents.create(actor, attrs) do
      {:ok, %{"slug" => agent.slug, "name" => agent.name}}
    else
      false -> {:error, "Pick a project, or a login that is marked #{only}."}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, not_made(changeset, only)}
      {:error, {why, words}} when why in [:refused, :domain_rule] -> {:error, words}
      {:error, words} when is_binary(words) -> {:error, words}
      {:error, _reason} -> {:error, "Ontic could not make that agent. Try again."}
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
         do: {:ok, Map.merge(picked, tools(before, login.pair))}
  end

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

  # A login of the other domain has other local reads, as on the agent's own page.
  defp tools(before, login) do
    if login == pair(before),
      do: %{},
      else: %{tools: Mounts.keep(before.tools, Mounts.choices(Domains.domain_of(login)))}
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
        [login(own, @kept, Models.name(version.harness), version) | offered]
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
      models: for(entry <- own ++ entries, do: %{id: entry.id, label: entry.label}),
      efforts: Models.efforts(harness)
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

  defp read_new(json, [first | _] = logins, _instance) do
    login = Enum.find(logins, first, &(&1.value == json["login"]))
    models = Enum.map(login.models, & &1.id)

    {:ok,
     %{
       logins: logins,
       login: login.value,
       model: Enum.find(models, List.first(models) || "", &(&1 == json["model"])),
       permission: atom(json["permission"], @permissions) || :ask,
       projects:
         for(
           %{"id" => "" <> _ = id, "name" => "" <> _ = name} = project <- json["projects"],
           do: %{id: id, name: name, domain: atom(project["domain"], [:work, :personal])}
         )
     }}
  end

  @doc "Makes an agent on `instance` (`create_json/3`), and answers its slug there."
  @spec create(String.t(), map()) :: {:ok, String.t()} | :gone | {:error, String.t()}
  def create(instance, body) do
    case Fleet.create_agent(instance, body) do
      {:ok, %{"slug" => "" <> _ = slug}} ->
        {:ok, slug}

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
         _instance
       )
       when is_integer(version) and is_list(logins) do
    logins = Enum.flat_map(logins, &read_login/1)

    if Enum.any?(logins, &(&1.value == login)),
      do:
        {:ok,
         %{
           name: name,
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
         }},
      else: {:error, @unreadable}
  end

  defp read(_other, _instance), do: {:error, @unreadable}

  defp read_login(
         %{"value" => "" <> _ = value, "label" => "" <> _ = label, "models" => models} = json
       )
       when is_list(models) do
    [
      %{
        value: value,
        harness: atom(json["harness"], @harnesses),
        label: label,
        models: for(%{"id" => id, "label" => label} <- models, do: %{id: id, label: label}),
        efforts: for("" <> _ = level <- List.wrap(json["efforts"]), do: level)
      }
    ]
  end

  defp read_login(_unreadable), do: []

  defp count(n) when is_integer(n) and n > 0, do: n
  defp count(_none), do: 0

  defp atom(value, allowed), do: Enum.find(allowed, &(to_string(&1) == value))
end
