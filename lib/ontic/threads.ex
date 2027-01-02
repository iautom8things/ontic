defmodule Ontic.Threads do
  @moduledoc """
  Threads: more chats with an agent beside its canonical one. A project
  thread talks to a project's PM (ontic.runtime.session.req.project_threads).
  A standalone thread (ontic.runtime.session.req.standalone_threads) starts
  with no project, on the host's general chat agent, so the owner can just
  start talking; `attach_project/3` moves any thread to a project, or
  takes it out again. Each thread keeps its own harness, profile, model,
  effort and permission picks, and its sessions run under the runtime key
  `{:thread, id}`, in their own workdir (`Ontic.Paths.thread_workdir/2`),
  with their own resume chain.

  The PM's definition stays shared: a thread's picks override the
  definition's for its sessions only, and nothing here writes the agent.
  Threads are unaudited records, like sessions. A title an agent writes is
  screened for secrets first; the owner's (`by: :owner`) skips screening. Only display labels shorten a title.

  A thread made with `create_in_worktree/3` is bound to one git worktree of
  its project's repo for life (ontic.worktrees.thread_binding): its
  sessions run there, also after it moved to another project.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Agents, Domains, House, Projects, Repo, Runtime, Secrets, StartModels, Worktrees}
  alias Ontic.Agents.Agent
  alias Ontic.Fleet.Copies.Archive
  alias Ontic.Harness.Models
  alias Ontic.Ops.LocalZone
  alias Ontic.OwnServers.Allowances
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Worktrees.Inventory

  @picks ~w(title description harness profile model effort service_tier access_program permission)a
  @unscreened "Ontic could not check the title for secrets, so nothing changed. Try again."

  # The plain chat agent's slug: a New thread with no project talks to it.
  @plain "plain"

  # How long a title taken from a first message runs before it is cut.
  @snippet 60

  @doc """
  Opens a thread on `project` (a project or its id) with its PM, the
  project's lead agent. `attrs` may pick `:title`, `:harness`, `:profile`,
  `:model`, `:effort` and `:permission`; each one left out takes the PM's
  current definition's, and a model left out on another harness takes that
  harness's default. Starter Codex threads always start in Ask.
  The picks must pass `Ontic.Harness.Models.check/4`, and nothing is written
  on a profile the owner turned off (`Ontic.Domains.refusal/1`).

  Option `:by`: `:owner` skips secret screening; anyone else's title is
  screened for secrets and stored with any secret redacted. `:agent` may not
  send a personal project to a work login the owner did not pick for it
  (`Ontic.Domains.agent_refusal/3`). `:account` is the account another machine asks for
  (`Ontic.Logins.key/1`): with no `:profile`, the thread takes the login of that account
  here when the harness has one and its mark fits, else the default as always. `:link` is the one
  domain of a link to which the owner opened all of the project (ontic.access.req.shared_project).
  The thread then takes a login of that domain (`Ontic.Domains.for_link/2`), and nobody is asked
  about it again.
  """
  @spec create(Project.t() | String.t(), map(), keyword()) ::
          {:ok, Thread.t()} | {:error, term()}
  def create(project, attrs, opts \\ []) do
    with %Project{} = project <- project(project) do
      lead = project.lead_agent_id && Agents.get(project.lead_agent_id)

      cond do
        lead -> create_with(lead, project, attrs, opts)
        opts[:by] != :owner -> {:error, :no_pm}
        agent = default_agent() -> create_with(agent, project, attrs, opts)
        true -> with_first_agent(&create_with(&1, project, attrs, opts))
      end
    else
      nil -> {:error, :no_project}
    end
  end

  defp create_with(agent, project, attrs, opts) do
    domain = opts[:link] || project.domain
    version = agent |> Agents.current_version() |> StartModels.on(agent, domain)
    attrs = normalize(attrs)
    harness = harness(attrs[:harness]) || version.harness

    {attrs, harness} =
      attrs
      |> on_account(harness, opts[:link] || project, opts[:account])
      |> on_link(harness, version, opts[:link])

    defaults = %{
      harness: version.harness,
      profile: version.profile,
      model: version.model,
      effort: version.effort,
      permission: version.permission
    }

    base = %Thread{project_id: project.id, domain: project.domain, agent_id: agent.id}
    base = born(base, opts[:bind])
    save(base, project, picks(defaults, attrs, harness), opts)
  end

  # The owner's own thread stands in their list from the moment they start it.
  defp born(thread, bind) do
    case struct(thread, bind || %{}) do
      %{started_by: :owner, owner_last_wrote_at: nil} = thread ->
        %{thread | owner_last_wrote_at: DateTime.utc_now()}

      thread ->
        thread
    end
  end

  @doc """
  Opens a project thread bound to a git worktree of `project`'s repo
  (ontic.worktrees.thread_binding), with `attrs` and `opts` as in
  `create/3`. `worktree` is either the path of one of the repo's worktrees
  (`Ontic.Worktrees.Inventory.list/1`), the main checkout included, bound
  ready at once, or `{:new, branch}`. A branch checked out in one of them
  binds to that one. For any other the thread is bound pending and
  `Ontic.Jobs.WorktreeCreate` makes the worktree in the same transaction,
  on the branch as it is when it exists, so the page never waits on git.
  The branch must pass `Ontic.Worktrees.valid_branch?/1` and must not be
  set up for another of the project's threads. A thread given no title takes the
  branch's name (the folder's for a detached worktree), so it reads apart
  from the PM's other threads. Errors in words come back as
  `{:error, text}`.
  """
  @spec create_in_worktree(
          Project.t(),
          Path.t() | {:new, String.t()},
          map(),
          keyword()
        ) ::
          {:ok, Thread.t()} | {:error, term()}
  def create_in_worktree(%Project{} = project, worktree, attrs \\ %{}, opts \\ []) do
    case Inventory.repo(project) do
      nil -> {:error, "This project has no git repo in its domain."}
      repo -> bind(project, repo, worktree, attrs, opts)
    end
  end

  defp bind(project, repo, {:new, branch}, attrs, opts) do
    cond do
      not Worktrees.valid_branch?(branch) ->
        {:error, Worktrees.bad_branch()}

      entry = Enum.find(Inventory.list(repo), &(&1.branch == branch)) ->
        bind_ready(project, entry, attrs, opts)

      setting_up?(project, branch) ->
        {:error, "A worktree for #{branch} is already being set up."}

      true ->
        bind = %{worktree_branch: branch, worktree_state: :pending}
        job = %{repo: repo, branch: branch}
        attrs = titled(attrs, branch)

        Repo.transact(fn ->
          with {:ok, thread} <- create(project, attrs, bound(opts, bind)),
               {:ok, %Oban.Job{conflict?: false}} <-
                 Oban.insert(Ontic.Jobs.WorktreeCreate.new(Map.put(job, :thread_id, thread.id))) do
            {:ok, thread}
          else
            {:ok, %Oban.Job{conflict?: true}} ->
              {:error, "A worktree for #{branch} is already being set up."}

            {:error, _} = error ->
              error
          end
        end)
    end
  end

  defp bind(project, repo, "/" <> _ = path, attrs, opts) do
    case Enum.find(Inventory.list(repo), &(&1.path == Path.expand(path))) do
      nil ->
        {:error, "That worktree is not in this project's repo any more."}

      entry ->
        bind_ready(project, entry, attrs, opts)
    end
  end

  defp bind_ready(project, entry, attrs, opts) do
    bind = %{worktree: entry.path, worktree_branch: entry.branch, worktree_state: :ready}
    create(project, titled(attrs, entry.branch || entry.name), bound(opts, bind))
  end

  # Beside who started it, which the caller may have put there.
  defp bound(opts, bind), do: Keyword.update(opts, :bind, bind, &Map.merge(&1, bind))

  defp titled(attrs, name) do
    attrs = Map.new(attrs)
    if attrs[:title] || attrs["title"], do: attrs, else: Map.put(attrs, :title, name)
  end

  defp setting_up?(project, branch) do
    Repo.exists?(
      from t in Thread,
        where: t.project_id == ^project.id and t.worktree_branch == ^branch,
        where: t.worktree_state == :pending and is_nil(t.archived_at)
    )
  end

  @doc """
  Records how `Ontic.Jobs.WorktreeCreate` ended for `thread`: ready with the
  worktree's path and what its setup said went wrong, if anything, or failed
  with the setup's words, and broadcasts `{:thread_worktree, id, state}` on
  `worktree_topic/1` of its project.
  """
  @spec worktree_made(
          Thread.t(),
          {:ok, Path.t()} | {:ok, Path.t(), String.t() | nil} | {:error, String.t()}
        ) ::
          {:ok, Thread.t()} | {:error, term()}
  def worktree_made(%Thread{} = thread, result) do
    changes =
      case result do
        {:ok, path} -> [worktree: path, worktree_state: :ready, worktree_error: nil]
        {:ok, path, note} -> [worktree: path, worktree_state: :ready, worktree_error: note]
        {:error, text} -> [worktree_state: :failed, worktree_error: text]
      end

    with {:ok, thread} <- thread |> Ecto.Changeset.change(changes) |> Repo.update() do
      # An open page of the thread follows its setup (a moved plain thread's card).
      Phoenix.PubSub.broadcast(Ontic.PubSub, topic(thread.id), {:thread_tucked, thread.id})

      if thread.project_id do
        Phoenix.PubSub.broadcast(
          Ontic.PubSub,
          worktree_topic(thread.project_id),
          {:thread_worktree, thread.id, thread.worktree_state}
        )
      end

      # A moved thread went on in its old folder until now.
      if thread.worktree_state == :ready and thread.carry_from_id,
        do: Ontic.Threads.Place.settle(thread)

      {:ok, thread}
    end
  end

  @doc "The checkout of the repo `thread`'s worktree belongs to, or nil."
  @spec repo(Thread.t()) :: Path.t() | nil
  def repo(%Thread{worktree_repo: "/" <> _ = repo}), do: repo

  def repo(%Thread{project_id: id}),
    do: with(%Project{} = project <- id && project(id), do: Inventory.repo(project))

  @doc "The topic a project's thread worktree changes go out on."
  @spec worktree_topic(String.t()) :: String.t()
  def worktree_topic(project_id), do: Ontic.Env.test_topic("worktrees:" <> project_id)

  @doc """
  Opens a standalone thread (ontic.runtime.session.req.standalone_threads):
  a chat with no project, on `attrs[:agent]` (an agent, its slug or its id)
  or else `default_agent/0`. It starts no session: the first message
  starts one. The picks default to the agent's current definition's and
  are checked as `create/3` checks them.
  """
  @spec create_standalone(map(), keyword()) :: {:ok, Thread.t()} | {:error, term()}
  def create_standalone(attrs \\ %{}, opts \\ []) do
    {agent, attrs} = Map.pop(Map.new(attrs), :agent)

    case chat_agent(agent) do
      %Agent{} = agent ->
        version = Agents.current_version(agent)
        version = StartModels.on(version, agent, StartModels.standalone(version))
        attrs = normalize(attrs)
        harness = harness(attrs[:harness]) || version.harness
        attrs = on_account(attrs, harness, nil, opts[:account])

        defaults = %{
          harness: version.harness,
          profile: version.profile,
          model: version.model,
          effort: Map.get(version, :effort),
          permission: default_permission(harness, version.permission)
        }

        base = born(%Thread{agent_id: agent.id}, opts[:bind])
        save(base, nil, picks(defaults, attrs, harness), opts)

      nil ->
        if is_nil(agent) and opts[:by] == :owner and map_size(attrs) == 0 do
          with_first_agent(&create_standalone(%{agent: &1}, opts))
        else
          {:error, :no_agent}
        end
    end
  end

  @doc "The domain offered for New thread, without activating a starter account."
  def standalone_domain do
    case default_agent() do
      nil ->
        if pair = starter_profile(),
          do: if(Domains.mapped?(pair), do: Domains.domain_of(pair), else: starter_domain())

      agent ->
        version = Agents.current_version(agent)
        Domains.domain_of({version.harness, version.profile})
    end
  end

  # What the first agents' login is marked when it has no mark yet.
  defp starter_domain,
    do: if(Ontic.Instances.work_default?(), do: :work, else: :personal)

  @doc """
  Runs `open` with the plain chat agent on a machine that has no chat agent
  yet. The first agents are made on a login that is ready, in one transaction
  with what `open` writes. `{:error, :no_agent}` with no such login.
  """
  @spec with_first_agent((Agent.t() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def with_first_agent(open) do
    case starter_profile() do
      nil ->
        {:error, :no_agent}

      {harness, profile} ->
        Repo.transact(fn ->
          Repo.advisory_lock!("ontic_seeds")

          with nil <- default_agent(),
               {:ok, _} <-
                 Agents.Seeds.activate_starter(:owner, harness: harness, profile: profile) do
            open.(Agents.get(@plain))
          else
            %Agent{} = agent -> open.(agent)
            {:error, _} = error -> error
          end
        end)
    end
  end

  # The login the first agents start on: one that is ready and signed in, marked
  # with this machine's own domain before an unmarked one before any other.
  defp starter_profile do
    if Ontic.Instances.starter?() do
      Ontic.HostCatalog.ensure_fresh()
      catalog = Ontic.HostCatalog.snapshot()
      report = catalog.readiness || Map.get(catalog, :registry_readiness)
      domains = Domains.snapshot(nil)
      ranks = %{starter_domain() => 0, nil => 1}

      for harness <- Ontic.Instances.enabled_harnesses(),
          %{ready: true, modes: modes} <- [get_in(report, [:harnesses, harness])],
          :ask in modes,
          name <- Map.get(catalog.profiles, harness, []),
          pair = {harness, name},
          not Domains.disabled?(domains, pair),
          not Ontic.HostCatalog.signed_out?(catalog, harness, name),
          Ontic.Runtime.Profiles.installed?(harness, name),
          Domains.automatic?(domains, pair) do
        found? = Ontic.Instances.Harnesses.found?(harness)
        {{found?, Map.get(ranks, Domains.mapped_domain(domains, pair), 2)}, pair}
      end
      # On a CLI's default account Codex goes first when it is ready.
      |> Enum.min_by(
        fn {rank, {harness, _}} ->
          {rank, Runtime.Profiles.native?() and harness != :codex}
        end,
        fn -> {nil, nil} end
      )
      |> elem(1)
    end
  end

  @doc "The id of a project `agent_id` leads, the oldest when it leads several, or nil."
  @spec lead_project_id(String.t()) :: String.t() | nil
  def lead_project_id(agent_id) do
    Repo.one(
      from p in Project,
        where: p.lead_agent_id == ^agent_id,
        order_by: [asc: p.inserted_at],
        limit: 1,
        select: p.id
    )
  end

  @doc """
  The chat agent a standalone thread talks to when none is named: the plain
  chat agent (ontic.runtime.session.req.plain_thread), which belongs to no
  project and offers to move the thread into one; else the chief of staff
  where the home seed set made one, else the oldest chat agent with no
  project, else the Operator, which every seed set makes. An archived agent is
  passed over, unless all of them are: then the plain one answers, so New
  thread always works. Nil with no chat agent at all.
  """
  @spec default_agent() :: Agent.t() | nil
  def default_agent do
    active(@plain) || active("chief-of-staff") ||
      Repo.one(
        from a in Agent,
          where: a.kind == :chat and is_nil(a.project_id) and is_nil(a.archived_at),
          where: a.slug not in ^[@plain | Ontic.Operator.slugs()],
          order_by: [asc: a.inserted_at],
          limit: 1
      ) || active(Ontic.Operator.slug()) || Agents.get(@plain)
  end

  defp active(slug) do
    case Agents.get(slug) do
      %Agent{archived_at: nil} = agent -> agent
      _archived_or_nil -> nil
    end
  end

  @doc """
  Moves a thread with no project into `project` (ontic.runtime.session.req.move_into_project):
  `pair` (`{harness, profile}` or nil) is saved first when given, the
  thread is filed under the project
  and handed to its PM, and a project with a repo binds it to a new Ontic
  worktree on `thread/<short id>`. The live session ends, so the next
  message starts there. Option `:item` settles the proposal it answers.
  See `Ontic.Threads.Move`.
  """
  @spec accept_project(Thread.t(), Project.t(), {atom(), String.t()} | nil, keyword()) ::
          {:ok, Thread.t()} | {:error, String.t()}
  def accept_project(thread, project, pair, opts \\ []),
    do: Ontic.Threads.Move.move(thread, project, pair, opts)

  @doc """
  Binds an existing thread to a new git worktree of `repo` on `branch`,
  pending while `Ontic.Jobs.WorktreeCreate` makes it, in the caller's
  transaction. The branch is checked as `create_in_worktree/4` checks it.
  """
  @spec bind_worktree(Thread.t(), String.t(), String.t(), map()) ::
          {:ok, Thread.t()} | {:error, term()}
  def bind_worktree(thread, repo, branch, args \\ %{})

  def bind_worktree(%Thread{worktree_state: nil} = thread, repo, branch, args) do
    if Worktrees.valid_branch?(branch) do
      Repo.transact(fn ->
        with {:ok, thread} <-
               thread
               |> Ecto.Changeset.change(worktree_branch: branch, worktree_state: :pending)
               |> Repo.update(),
             {:ok, %Oban.Job{conflict?: false}} <-
               Oban.insert(
                 Ontic.Jobs.WorktreeCreate.new(
                   Map.merge(args, %{repo: repo, branch: branch, thread_id: thread.id})
                 )
               ) do
          {:ok, thread}
        else
          {:ok, %Oban.Job{conflict?: true}} ->
            {:error, "A worktree for #{branch} is already being set up."}

          {:error, _} = error ->
            error
        end
      end)
    else
      {:error, Worktrees.bad_branch()}
    end
  end

  def bind_worktree(_thread, _repo, _branch, _args), do: {:error, :worktree_bound}

  @doc "The plain chat agent's slug."
  @spec plain_slug() :: String.t()
  def plain_slug, do: @plain

  @doc """
  The domain `thread` sits in now: its project's, or for a thread with no
  project its profile's, a profile with no `profile_domains` row counting
  as work. One that was personal stays so when its login turns to work, since
  what was said in it does (ontic.domains.req.thread_domain_now). Attaching a
  thread to a project moves it into that project's domain, so its title and its
  old sessions follow it there.
  """
  @spec domain(Thread.t()) :: :work | :personal | nil
  def domain(%Thread{project_id: nil} = thread),
    do: domain(thread, nil, Domains.domain_of({thread.harness, thread.profile}))

  def domain(%Thread{project_id: id} = thread),
    do: domain(thread, Repo.get(Project, id), nil)

  @doc """
  `domain/1` for a thread whose project and profile domain the caller has
  already read, so a list reads them in one query: the project's domain,
  else the profile's (`nil` for an unmapped profile, which counts as work).
  """
  @spec domain(Thread.t(), Project.t() | nil, :work | :personal | nil) ::
          :work | :personal | nil
  def domain(%Thread{project_id: nil, domain: :personal}, _project, _profile), do: :personal
  def domain(%Thread{project_id: nil}, _project, profile_domain), do: profile_domain || :work
  def domain(_thread, project, _profile_domain), do: project && project.domain

  @doc """
  What a page says when the chat of `before` stays personal although it just went to a work
  login (ontic.domains.req.thread_domain_now), or nil. A link for work does not show it.
  """
  @spec stays_personal(Thread.t() | nil) :: String.t() | nil
  def stays_personal(%Thread{project_id: nil, id: id} = before) do
    work? = &(Domains.domain_of({&1.harness, &1.profile}) == :work)

    with false <- work?.(before),
         %Thread{project_id: nil} = now <- get(id),
         true <- work?.(now) and domain(now) == :personal do
      "This chat stays personal. Move it into a work project to open it for work."
    else
      _follows_its_login -> nil
    end
  end

  def stays_personal(_in_a_project), do: nil

  @doc "Whether `agent_id` is the plain chat agent's."
  @spec plain_agent?(String.t() | nil) :: boolean()
  def plain_agent?(agent_id) when is_binary(agent_id),
    do: Repo.exists?(from a in Agent, where: a.id == ^agent_id and a.slug == @plain)

  def plain_agent?(_agent_id), do: false

  @doc """
  Files a thread under `project` (a project, its id, or nil to take it out
  of any). It keeps its picks, history and worktree. An agent of no project
  stays with the thread, and the live session keeps running as it started. A
  project's PM hands it to the new project's PM, or to `default_agent/0` when
  there is none, and the live session ends after its turn.
  """
  @spec attach_project(Thread.t(), Project.t() | String.t() | nil, keyword()) ::
          {:ok, Thread.t()} | {:error, term()}
  def attach_project(%Thread{} = thread, project, _opts \\ []) do
    with {:ok, project} <- target(project),
         %Agent{id: agent_id} <- agent_in(Agents.get(thread.agent_id), project),
         {:ok, moved} <-
           thread
           |> Ecto.Changeset.change(
             project_id: project && project.id,
             domain: if(project, do: project.domain, else: domain(thread)),
             agent_id: agent_id,
             worktree_repo: worktree_repo(thread)
           )
           |> Repo.update() do
      if agent_id != thread.agent_id, do: restart_live(moved)
      moved(moved)
      {:ok, moved}
    else
      {:error, _} = error -> error
      :no_agent -> {:error, :no_agent}
    end
  end

  @doc "Who a thread that talks to `agent` talks to in `project`, or `:no_agent`."
  @spec agent_in(Agent.t() | nil, Project.t() | nil) :: Agent.t() | :no_agent
  def agent_in(%Agent{project_id: nil} = agent, _project), do: agent
  def agent_in(%Agent{project_id: id} = agent, %Project{id: id}), do: agent

  def agent_in(_pm, project),
    do: Agents.get(project && project.lead_agent_id) || default_agent() || :no_agent

  # The new project can have another repo, so the thread names its own from here on.
  defp worktree_repo(%Thread{worktree_state: nil}), do: nil
  defp worktree_repo(thread), do: repo(thread)

  defp restart_live(%Thread{id: id}) do
    from(s in Session, where: s.thread_id == ^id and s.kind == :chat and s.status != :ended)
    |> Repo.all()
    |> Enum.each(&Runtime.restart_session(&1.id))
  end

  @doc """
  Names an untitled thread, in a project or not, after the owner's first
  message: its first line without a leading command, cut at a word to #{@snippet} characters, screened
  for secrets like an agent's title. A thread with a title keeps it, but one
  named after a mere greeting ("hi", `Ontic.House.greeting?/1`) takes the next
  message that says more (ontic.house.req.first_name). If another send or
  rename won the race, returns the saved thread without changing it.
  """
  @spec name_from_message(Thread.t(), String.t(), keyword()) ::
          {:ok, Thread.t()} | {:error, term()}
  def name_from_message(thread, text, opts \\ [])

  def name_from_message(%Thread{} = thread, text, _opts) do
    with true <- names?(thread, text),
         title when title != "" <- snippet(text) do
      update(thread, %{title: title}, by: :first_message)
    else
      _ -> {:ok, thread}
    end
  end

  defp names?(%Thread{title: nil}, text), do: is_binary(text)

  defp names?(%Thread{title: title, title_source: :first_message}, text),
    do: is_binary(text) and House.greeting?(title) and not House.greeting?(text)

  defp names?(_named, _text), do: false

  @doc """
  `name_from_message/3` for the thread of chat session `session_id`, whichever
  page or machine sent the message, and tells the lists and the linked machines
  when the name is new.
  """
  @spec name_from_session(String.t(), String.t()) :: :ok
  def name_from_session(session_id, text) do
    thread =
      Repo.one(
        from t in Thread,
          join: s in Session,
          on: s.thread_id == t.id,
          where:
            s.id == ^session_id and s.kind == :chat and
              (is_nil(t.title) or t.title_source == :first_message),
          select: t
      )

    with %Thread{} <- thread,
         {:ok, %{title: title}} when title != thread.title <- name_from_message(thread, text),
         do: changed(thread.id)

    :ok
  end

  @doc """
  What a list calls a thread: its title, else "New thread" for a standalone
  thread, else its agent's name.
  """
  @spec label(Thread.t(), String.t()) :: String.t()
  def label(%Thread{title: title}, _agent_name) when is_binary(title),
    do: Thread.display_title(title)

  def label(%Thread{project_id: nil}, _agent_name), do: "New thread"
  def label(%Thread{}, agent_name), do: agent_name

  @doc """
  Changes a thread's title or picks, checked as `create/3` checks them. It
  never moves a thread to another project (`attach_project/3`). A
  harness change without a model takes the new harness's default model,
  and without an effort keeps the current one when the new harness takes
  it. An effort given as nil or "" picks the harness's default. The live
  session, if any, keeps running as it started; the next one runs on the
  new picks.

  A title or description records who wrote it, from option `:by`
  (ontic.house.req.sources): `:owner`, `:first_message`, `:house` for
  Ontic's own model, anyone else as an agent.
  """
  @spec update(Thread.t(), map(), keyword()) :: {:ok, Thread.t()} | {:error, term()}
  def update(%Thread{} = thread, attrs, opts \\ []) do
    attrs = normalize(attrs)
    harness = harness(attrs[:harness]) || thread.harness
    current = Map.take(thread, @picks)

    case thread.project_id && project(thread.project_id) do
      nil when is_binary(thread.project_id) -> {:error, :no_project}
      project -> save(thread, project, picks(current, attrs, harness), opts)
    end
  end

  @doc """
  Puts back a title and who wrote it, as Undo on Suggest a name does
  (ontic.house.req.suggest_name). A blank title clears it.
  """
  @spec restore_title(Thread.t(), String.t() | nil, String.t() | atom() | nil) ::
          {:ok, Thread.t()} | {:error, term()}
  def restore_title(%Thread{} = thread, title, source) do
    title = if is_binary(title) and String.trim(title) != "", do: title
    source = if title, do: title_source(source)

    thread
    |> Ecto.Changeset.change(title: title, title_source: source)
    |> Repo.update()
  end

  @title_sources ~w(manual agent first_message ontic)a

  defp title_source(source) when source in @title_sources, do: source

  defp title_source(source) when is_binary(source),
    do: Enum.find(@title_sources, :manual, &(Atom.to_string(&1) == source))

  defp title_source(_source), do: :manual

  @doc "The thread with `id`, or nil."
  @spec get(String.t() | nil) :: Thread.t() | nil
  def get(id) when is_binary(id) do
    case Ontic.UUID.cast_text(id) do
      {:ok, id} -> Repo.get(Thread, id)
      :error -> nil
    end
  end

  def get(_id), do: nil

  @doc """
  A project's threads, newest first: the open ones, or with `archived:
  true` the archived ones, or with `archived: :all` both.
  """
  @spec list_for_project(Project.t() | String.t(), keyword()) :: [Thread.t()]
  def list_for_project(project, opts \\ [])
  def list_for_project(%Project{id: id}, opts), do: list_for_project(id, opts)

  def list_for_project(project_id, opts) when is_binary(project_id) do
    query = from t in Thread, where: t.project_id == ^project_id, order_by: [desc: t.inserted_at]

    query =
      case Keyword.get(opts, :archived, false) do
        false -> from t in query, where: is_nil(t.archived_at)
        true -> from t in Archive.shown(query), where: not is_nil(t.archived_at)
        :all -> Archive.shown(query)
      end

    Repo.all(query)
  end

  @doc """
  The standalone threads, newest first: the open ones, or with `archived:
  true` the archived ones, or with `archived: :all` both.
  """
  @spec list_standalone(keyword()) :: [Thread.t()]
  def list_standalone(opts \\ []) do
    query = from t in Thread, where: is_nil(t.project_id), order_by: [desc: t.inserted_at]

    query =
      case Keyword.get(opts, :archived, false) do
        false -> from t in query, where: is_nil(t.archived_at)
        true -> from t in Archive.shown(query), where: not is_nil(t.archived_at)
        :all -> Archive.shown(query)
      end

    Repo.all(query)
  end

  @doc """
  Archives a thread under its launch lock, so no start can race it: its
  live session ends as ended_by_owner, a row Recovery left live with no
  process ends the same way, its active watches end as thread_archived
  (`Ontic.Watches.cancel_for_target/3`), its `/btw` side chat ends
  (`Ontic.Runtime.SideChat.close/1`), and `archived_at` is set. From then on
  `Ontic.Runtime.start_session/2` refuses the thread with
  `{:error, :archived}` until `unarchive/1`.
  """
  @spec archive(Thread.t()) :: {:ok, Thread.t()}
  def archive(%Thread{id: id}) do
    key = {:thread, id}

    Runtime.with_launch_lock(key, fn ->
      :ok = Ontic.Runtime.SideChat.close(id)
      end_live(key, id)
      # Ending the session waits for any watch insertion holding FOR SHARE.
      _ = Ontic.Watches.cancel_for_target(key, :thread_archived)
      :ok = Allowances.forget(key)

      case Repo.get!(Thread, id) do
        %Thread{archived_at: nil} = thread -> set_archived(thread, DateTime.utc_now())
        thread -> {:ok, thread}
      end
    end)
  end

  @doc """
  Serializes chat turn effects with the archive commit. This lock must be
  released before waiting for the session to stop under the launch lock.
  """
  def with_turn_lock(id, fun), do: Runtime.with_launch_lock({:thread_turn, id}, fun)

  @doc """
  Finishes an agent archive under the launch lock after the ledger commits.
  A side chat can start independently after authorization. Leave it alone.
  """
  def finish_agent_archive(%Thread{id: id, archived_at: at}, wait_ms \\ to_timeout(second: 15))
      when not is_nil(at) do
    key = {:thread, id}
    _ = Ontic.Watches.cancel_for_target(key, :thread_archived)
    ended? = end_live(key, id, :finished, wait_ms)
    :ok = Allowances.forget(key)
    # Only the processless fallback announces presence on our behalf.
    if ended?, do: tucked(id), else: changed(id)
  end

  @doc "Brings an archived thread back. Its next message starts a session again."
  @spec unarchive(Thread.t()) :: {:ok, Thread.t()}
  def unarchive(%Thread{} = thread), do: set_archived(thread, nil)

  ## Settle and Snooze (ontic.web.threads.req.settle_snooze)

  @doc """
  Settles a thread: the owner is done with it for now, and a snooze on it
  ends, since settled outlasts it. `settled_at` tucks its
  row out of the thread lists (`Ontic.Agents.Presence.threads/1`) until a
  hold or a stuck end needs them, or a message comes in
  (`message_in/1`). It never archives the thread, ends its session or
  cancels its watches, and it tells every rail.
  """
  @spec settle(Thread.t()) :: {:ok, Thread.t()}
  def settle(%Thread{} = thread) do
    :ok = Ontic.Attention.LeftWaiting.over("thread:" <> thread.id, :away)
    put_tuck(thread, settled_at: DateTime.utc_now(), snoozed_until: nil)
  end

  @doc """
  Settles a thread for Ontic or an agent, not the owner, as a merged PR does.
  Only the owner's own settle says they saw a stuck end
  (`Ontic.Agents.Presence.threads/1`), so this one never hides a crash.
  """
  @spec settle_quietly(Thread.t()) :: {:ok, Thread.t()}
  def settle_quietly(%Thread{} = thread),
    do: put_tuck(thread, settled_at: quiet_settle_at(thread.id), snoozed_until: nil)

  @doc """
  The `settled_at` of a settle that is not the owner's, which never dates after
  a stuck end, since only a later settle puts a stuck thread away. That is the
  end of thread `id`'s newest session when it got stuck, and the start of one
  still live: it may have crashed already with its end not yet written. Else it
  is now, read before the session, so one that starts meanwhile ends after it.
  An agent stands for its canonical chat.
  """
  @spec quiet_settle_at(String.t() | Agent.t()) :: DateTime.t()
  def quiet_settle_at(%Agent{id: id}),
    do: quiet_time(from s in Session, where: s.agent_id == ^id and is_nil(s.thread_id))

  def quiet_settle_at(id), do: quiet_time(from s in Session, where: s.thread_id == ^id)

  defp quiet_time(sessions) do
    now = DateTime.utc_now()

    newest =
      Repo.one(
        from s in sessions, where: s.kind == :chat, order_by: [desc: s.inserted_at], limit: 1
      )

    cond do
      newest == nil -> now
      newest.status != :ended -> newest.inserted_at
      Agents.Presence.of(newest) == :stuck -> newest.ended_at || newest.inserted_at
      true -> now
    end
  end

  @doc "Brings a settled thread back into the lists."
  @spec unsettle(Thread.t()) :: {:ok, Thread.t()}
  def unsettle(%Thread{} = thread), do: put_tuck(thread, settled_at: nil)

  @doc """
  Snoozes a thread until `until`, a time still ahead: its row leaves the
  lists until then, unless a hold or a stuck end needs the owner sooner, and
  `Ontic.Jobs.SnoozeWake` brings it back at `until`. A settled thread
  snoozed this way is no longer settled, so it wakes at `until`. A time already past
  answers `{:error, :past}` and writes nothing.
  """
  @spec snooze(Thread.t(), DateTime.t()) :: {:ok, Thread.t()} | {:error, :past}
  def snooze(%Thread{} = thread, %DateTime{} = until) do
    # A pick at 9 AM carries whole seconds; the column keeps microseconds.
    until = %{until | microsecond: {elem(until.microsecond, 0), 6}}

    if DateTime.compare(until, DateTime.utc_now()) == :gt do
      {:ok, thread} =
        Repo.transaction(fn ->
          {:ok, _job} =
            Oban.insert(Ontic.Jobs.SnoozeWake.new(%{thread_id: thread.id}, scheduled_at: until))

          {:ok, thread} =
            thread
            |> Ecto.Changeset.change(snoozed_until: until, settled_at: nil)
            |> Repo.update()

          thread
        end)

      changed(thread.id)
      {:ok, thread}
    else
      {:error, :past}
    end
  end

  @doc "Wakes a snoozed thread now."
  @spec wake(Thread.t()) :: {:ok, Thread.t()}
  def wake(%Thread{} = thread), do: put_tuck(thread, snoozed_until: nil)

  @doc """
  Pins a thread (ontic.web.shell.req.thread_pins): its row leads its rail
  section, Needs you, Quiet or Working, and never leaves it. Tells every rail. One already
  pinned keeps its first time. `at` is the time an unpin took away, for its Undo.
  """
  @spec pin(Thread.t(), DateTime.t() | nil) :: {:ok, Thread.t()}
  def pin(%Thread{} = thread, at \\ nil),
    do: put_tuck(thread, pinned_at: thread.pinned_at || at || DateTime.utc_now())

  @doc "Unpins a thread, so its row takes its place by attention again."
  @spec unpin(Thread.t()) :: {:ok, Thread.t()}
  def unpin(%Thread{} = thread), do: put_tuck(thread, pinned_at: nil)

  @doc """
  Wakes thread `id` when its snooze has run out by `now`, as
  `Ontic.Jobs.SnoozeWake` does at its time, and tells every rail. A thread
  snoozed again to a later time stays snoozed.
  """
  @spec wake_due(String.t(), DateTime.t()) :: :ok
  def wake_due(id, now \\ DateTime.utc_now()) do
    {n, _} =
      Repo.update_all(
        from(t in Thread, where: t.id == ^id and t.snoozed_until <= ^now),
        set: [snoozed_until: nil, updated_at: now]
      )

    if n > 0, do: changed(id)
    :ok
  end

  @doc """
  A message came into thread `id` (`Ontic.Messages`, the owner's send,
  `Ontic.Watches.Deliver`), so it is not settled any more. One update that
  touches nothing when the thread was not settled.
  """
  @spec message_in(String.t() | nil) :: :ok
  def message_in(id) when is_binary(id) do
    {n, _} =
      Repo.update_all(
        from(t in Thread, where: t.id == ^id and not is_nil(t.settled_at)),
        set: [settled_at: nil, updated_at: DateTime.utc_now()]
      )

    if n > 0, do: changed(id)
    :ok
  end

  def message_in(_id), do: :ok

  @doc """
  Whether a thread's row is tucked out of the lists at `now`: settled, or
  snoozed until a time still ahead, while its presence is neither waiting
  nor stuck. Holds and stuck ends always win.
  """
  @spec tucked?(Thread.t(), atom(), DateTime.t()) :: boolean()
  def tucked?(%Thread{} = thread, presence, now) do
    presence not in [:waiting, :stuck] and
      (thread.settled_at != nil or
         (thread.snoozed_until != nil and DateTime.compare(thread.snoozed_until, now) == :gt))
  end

  @snoozes ~w(half_hour hour tomorrow monday)

  @doc """
  When a snooze pick ends, from `now`: "half_hour" 30 minutes on, "hour" one hour on, "tomorrow" 9 AM
  tomorrow and "monday" 9 AM next Monday, both in this machine's zone
  (`Ontic.Ops.LocalZone`), or a custom local time as a datetime-local
  input sends it ("2026-12-11T14:30"). Anything else answers `:error`.
  """
  @spec snooze_until(String.t(), DateTime.t()) :: {:ok, DateTime.t()} | :error
  def snooze_until(pick, now \\ DateTime.utc_now())
  def snooze_until("half_hour", now), do: {:ok, DateTime.add(now, 30, :minute)}
  def snooze_until("hour", now), do: {:ok, DateTime.add(now, 1, :hour)}
  def snooze_until("tomorrow", now), do: {:ok, at_nine(Date.add(local_date(now), 1))}

  def snooze_until("monday", now) do
    today = local_date(now)
    {:ok, at_nine(Date.add(today, 8 - Date.day_of_week(today)))}
  end

  def snooze_until(pick, _now) when pick in @snoozes, do: :error

  def snooze_until(custom, _now) when is_binary(custom) do
    case NaiveDateTime.from_iso8601(String.pad_trailing(custom, 19, ":00")) do
      {:ok, naive} -> {:ok, from_local(naive)}
      {:error, _} -> :error
    end
  end

  def snooze_until(_pick, _now), do: :error

  defp local_date(now) do
    case DateTime.shift_zone(now, LocalZone.name(), LocalZone) do
      {:ok, local} -> DateTime.to_date(local)
      {:error, _} -> DateTime.to_date(now)
    end
  end

  defp at_nine(date), do: from_local(NaiveDateTime.new!(date, ~T[09:00:00]))

  defp from_local(naive) do
    case DateTime.from_naive(naive, LocalZone.name(), LocalZone) do
      {:ok, at} -> utc(at)
      {:ambiguous, first, _second} -> utc(first)
      {:gap, _before, just_after} -> utc(just_after)
      {:error, _} -> DateTime.from_naive!(naive, "Etc/UTC")
    end
  end

  defp utc(at), do: DateTime.shift_zone!(at, "Etc/UTC", LocalZone)

  defp put_tuck(thread, changes) do
    {:ok, thread} = thread |> Ecto.Changeset.change(changes) |> Repo.update()
    changed(thread.id)
    {:ok, thread}
  end

  @doc """
  The topic where thread `id`'s settle and snooze changes go out as
  `{:thread_tucked, id}`, so an open page of the thread reads it again.
  """
  @spec topic(String.t()) :: String.t()
  def topic(id), do: Ontic.Env.test_topic("threads:tuck:" <> id)

  @doc """
  Tells every rail and list to read thread `id`'s rows again, and its open
  pages to read the thread, after a write they did not make, such as Ontic's
  model naming it. Inside a transaction the word waits for the commit: who read
  before it would see the old row and hear nothing more.
  """
  @spec changed(String.t()) :: :ok
  def changed(id) do
    rows = Ontic.Agents.Presence.topic()
    page = topic(id)

    Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ontic.PubSub, rows, {:thread_changed, {:thread, id}})
      Phoenix.PubSub.broadcast(Ontic.PubSub, page, {:thread_tucked, id})
    end)
  end

  @doc "The topic where a thread that got another project goes out as `{:thread_moved, id}`."
  @spec moves_topic() :: String.t()
  def moves_topic, do: Ontic.Env.test_topic("threads:moves")

  @doc """
  Tells every open thread page that `thread` has another project now, and every list, since a list
  can be for one domain alone.
  """
  @spec moved(Thread.t()) :: :ok | {:error, term()}
  def moved(%Thread{id: id}) do
    changed(id)
    Phoenix.PubSub.broadcast(Ontic.PubSub, moves_topic(), {:thread_moved, id})
  end

  defp tucked(id) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(id), {:thread_tucked, id})
  end

  @typedoc "Where a session ran, as a switch divider names it, with `at` its start."
  @type switch :: %{
          id: String.t(),
          harness: atom(),
          profile: String.t() | nil,
          model: String.t() | nil,
          effort: atom() | nil,
          service_tier: String.t() | nil,
          access_program: String.t() | nil,
          at: DateTime.t()
        }

  @doc """
  The switches a thread's history shows (ontic.web.threads.req.switch_dividers),
  oldest first: each session that runs on another harness, profile, model,
  effort, service tier or access program than the one before it. `session` is the newest session the
  thread reads and `chain` its resume chain, newest first. With `top?`,
  the page that reaches the thread's start, the session a chat or worker
  thread ran just before the oldest of them joins in, so a move to a fresh
  session on another harness shows too. A chain of one reads no session row, so an
  ordinary first page costs one query and a later page none.
  """
  @spec switches(Session.t() | nil, [String.t()], boolean()) :: [switch()]
  def switches(session, chain, top?)
  def switches(nil, _chain, _top?), do: []

  def switches(%Session{} = session, chain, top?),
    do: session |> run_rows(chain, top?) |> changes()

  defp run_rows(%Session{id: id} = session, chain, top?) do
    rows =
      if chain in [[], [id]],
        do: [session],
        else:
          Repo.all(
            from s in Session, where: s.id in ^chain, order_by: [asc_nulls_last: s.started_at]
          )

    case rows do
      [oldest | _] when top? -> List.wrap(before(oldest)) ++ rows
      rows -> rows
    end
  end

  @doc "The `switches/3` and the `moves/1` of a thread's history, from one read."
  @spec dividers(Session.t() | nil, [String.t()], boolean()) :: [map()]
  def dividers(nil, _chain, _top?), do: []

  def dividers(session, chain, top?) do
    rows = run_rows(session, chain, top?)
    changes(rows) ++ moves(rows)
  end

  @doc """
  The moves among `sessions`, oldest first: each
  session that runs in another folder or project than the one before it
  (ontic.web.threads.req.place_button), with its folder, its project's name
  and what of the conversation came along.
  """
  @spec moves([Session.t()]) :: [map()]
  def moves(sessions) do
    pairs =
      for [a, b] <- Enum.chunk_every(sessions, 2, 1, :discard),
          is_binary(a.thread_id) and is_binary(a.cwd) and is_binary(b.cwd),
          a.cwd != b.cwd or a.project_id != b.project_id,
          do: {a, b}

    names = project_names(for {_a, b} <- pairs, b.project_id, uniq: true, do: b.project_id)

    for {a, b} <- pairs do
      came =
        cond do
          b.parent_session_id == a.id -> :all
          b.handoff_from_id == a.id -> :summary
          true -> :none
        end

      %{
        id: b.id,
        at: b.started_at,
        project: names[b.project_id][:name],
        domain: names[b.project_id][:domain],
        folder: Ontic.Threads.Place.words(b.cwd),
        from: Ontic.Threads.Away.from(a),
        came: came
      }
    end
  end

  defp project_names([]), do: %{}

  defp project_names(ids),
    do:
      Map.new(
        Repo.all(
          from p in Project,
            where: p.id in ^ids,
            select: {p.id, %{name: p.name, domain: p.domain}}
        )
      )

  @doc """
  The switches among `sessions`, oldest first: each one whose harness,
  profile, model, effort or service tier differs from the one before it,
  as `t:switch/0`.
  """
  @spec changes([Session.t() | map()]) :: [switch()]
  def changes(sessions) do
    for [previous, next] <- Enum.chunk_every(sessions, 2, 1, :discard),
        switched?(previous, next),
        do: switch(next)
  end

  @doc "Whether two runs differ in harness, profile, model, effort, service tier or access program."
  @spec switched?(map(), map()) :: boolean()
  def switched?(a, b), do: runs(a) != runs(b)

  defp runs(run) do
    {run.harness, Map.get(run, :profile), run.model, effort(run.effort),
     Map.get(run, :service_tier), Map.get(run, :access_program)}
  end

  defp switch(session) do
    %{
      id: session.id,
      harness: session.harness,
      profile: session.profile,
      model: session.model,
      effort: effort(session.effort),
      service_tier: session.service_tier,
      access_program: session.access_program,
      at: session.started_at
    }
  end

  defp effort(nil), do: nil
  defp effort(effort) when is_atom(effort), do: effort
  defp effort(effort) when is_binary(effort), do: String.to_existing_atom(effort)

  # The session the thread ran just before `session`: the same agent, kind,
  # thread and ticket. Only chat and worker threads run one session after
  # another; helpers, extractors and evals share one agent and no thread,
  # so the row before one of them belongs to someone else.
  defp before(%Session{kind: kind}) when kind not in [:chat, :worker], do: nil

  # A thread's chain follows the thread, whoever speaks in it.
  defp before(%Session{thread_id: thread_id} = session) when is_binary(thread_id) do
    Repo.one(
      from s in Session,
        where: s.thread_id == ^thread_id and s.kind == ^session.kind,
        where: s.started_at < ^session.started_at,
        order_by: [desc: s.started_at],
        limit: 1
    )
  end

  defp before(%Session{} = session) do
    Repo.one(
      from s in Session,
        where: s.agent_id == ^session.agent_id and s.kind == ^session.kind,
        where: s.started_at < ^session.started_at,
        where: ^same(:thread_id, session.thread_id),
        where: ^same(:ticket_ref, session.ticket_ref),
        order_by: [desc: s.started_at],
        limit: 1
    )
  end

  defp same(field, nil), do: Ecto.Query.dynamic([s], is_nil(field(s, ^field)))
  defp same(field, value), do: Ecto.Query.dynamic([s], field(s, ^field) == ^value)

  ## Internals

  defp project(%Project{} = project), do: project
  defp project(id) when is_binary(id), do: Projects.get(id, as: :owner)
  defp project(_), do: nil

  # The project a thread moves to: nil takes it out of any.
  defp target(nil), do: {:ok, nil}

  defp target(project) do
    case project(project) do
      %Project{} = project -> {:ok, project}
      nil -> {:error, :no_project}
    end
  end

  defp chat_agent(nil), do: default_agent()
  defp chat_agent(%Agent{kind: :chat} = agent), do: agent

  defp chat_agent(ref) when is_binary(ref) do
    case Agents.get(ref) do
      %Agent{kind: :chat} = agent -> agent
      _ -> nil
    end
  end

  defp chat_agent(_ref), do: nil

  # A leading command says how the agent works, and what follows it says on what:
  # "/implement Fix the invoices" is about the invoices. One that stands alone
  # reads as words, "/dev:code-review" as Code review. A path is no command.
  @command ~r/\A\s*[\/$](?:[a-z][\w-]*:)?([a-z][\w-]*)(?=\s|\z)/

  defp without_command(text) do
    case Regex.run(@command, text) do
      [command, name] ->
        rest = String.replace_prefix(text, command, "")
        if String.trim(rest) == "", do: spoken(name), else: rest

      nil ->
        text
    end
  end

  defp spoken(name), do: name |> String.replace(~r/[-_]+/, " ") |> String.capitalize()

  # The first line with words, its whitespace folded, cut at a word.
  defp snippet(text) do
    line =
      text
      |> without_command()
      |> String.split("\n")
      |> Enum.map(&(&1 |> String.split() |> Enum.join(" ")))
      |> Enum.find("", &(&1 != ""))

    if String.length(line) <= @snippet do
      line
    else
      cut = String.slice(line, 0, @snippet)
      words = cut |> String.split(" ") |> Enum.drop(-1) |> Enum.join(" ")
      String.trim_trailing(if(words == "", do: cut, else: words), ".,;:") <> "…"
    end
  end

  defp normalize(attrs) do
    Map.new(attrs, fn {key, value} -> {to_key(key), blank(value)} end)
    |> Map.take(@picks)
  end

  defp to_key(key) when is_atom(key), do: key
  defp to_key(key) when is_binary(key), do: Enum.find(@picks, &(Atom.to_string(&1) == key))

  defp blank(""), do: nil
  defp blank(value), do: value

  defp harness(nil), do: nil
  defp harness(harness) when is_atom(harness), do: harness

  defp harness(harness) when is_binary(harness),
    do: Enum.find(~w(claude codex antigravity grok)a, &(Atom.to_string(&1) == harness))

  # Another machine names an account, not a profile, which can be another account's here.
  defp on_account(attrs, harness, project, key) do
    with nil <- attrs[:profile],
         {_, profile} = login <- Ontic.Logins.of_account(key, harness),
         true <- keeps_domain?(project, login) do
      Map.put(attrs, :profile, profile)
    else
      _ -> attrs
    end
  end

  # A login or a program that the call names stays, and one that the link may not use is refused.
  defp on_link(attrs, harness, version, link) do
    with true <- link != nil and attrs[:profile] == nil,
         own = if(harness == version.harness, do: version.profile),
         {other, profile} <- Domains.for_link(link, {harness, own}),
         true <- other == harness or attrs[:harness] == nil do
      {Map.put(attrs, :profile, profile), other}
    else
      _named_or_none -> {attrs, harness}
    end
  end

  # A chat with no project sits in its login's domain, which stays the one offered.
  defp keeps_domain?(nil, login), do: Domains.domain_of(login) == standalone_domain()
  defp keeps_domain?(project, login), do: Domains.fits?(project, login)

  # Without a pick, a new standalone thread on starter Codex starts in Ask.
  defp default_permission(harness, saved) do
    if harness == :codex and Runtime.Profiles.native_policy?(:codex), do: :ask, else: saved
  end

  # The picks to save: each one given wins, an effort given as nil too; a
  # harness change resets the model to that harness's default and keeps
  # the effort only when that harness takes it.
  defp picks(current, attrs, harness) do
    switched? = harness != current.harness

    effort =
      case Map.fetch(attrs, :effort) do
        {:ok, effort} -> effort
        :error when switched? and harness != nil -> Models.keep_effort(harness, current.effort)
        :error -> current.effort
      end

    %{
      title: Map.get(attrs, :title, Map.get(current, :title)),
      description: Map.get(attrs, :description, Map.get(current, :description)),
      harness: harness,
      profile: attrs[:profile] || current.profile,
      model: attrs[:model] || if(switched?, do: nil, else: current.model),
      effort: string(effort),
      service_tier: Map.get(attrs, :service_tier, Map.get(current, :service_tier)),
      access_program: Map.get(attrs, :access_program, Map.get(current, :access_program)),
      permission: attrs[:permission] || current.permission
    }
  end

  # A thread in no project goes by its login. Once something was said in it, a personal one
  # stays personal.
  defp put_domain(%{data: %Thread{project_id: nil} = thread} = changeset) do
    login = {
      Ecto.Changeset.get_field(changeset, :harness),
      Ecto.Changeset.get_field(changeset, :profile)
    }

    if login == {thread.harness, thread.profile} or (thread.domain == :personal and said?(thread)),
      do: changeset,
      else: Ecto.Changeset.put_change(changeset, :domain, Domains.domain_of(login))
  end

  defp put_domain(changeset), do: changeset

  # One that came from another machine has its conversation before its first session.
  defp said?(%Thread{id: id} = thread) do
    Ecto.get_meta(thread, :state) == :built or
      Repo.exists?(from s in Session, where: s.thread_id == ^id)
  end

  # A tier the picked model does not offer drops to its default (nil).
  defp tier(picks, model) do
    tiers = Models.tiers(picks.harness, picks.profile, model)
    if Enum.any?(tiers, &(&1.id == picks.service_tier)), do: picks.service_tier
  end

  # Kept only where the login has that program for the picked model.
  defp access_program(%{access_program: nil}, _model), do: nil

  defp access_program(%{access_program: program} = picks, model),
    do: if(Models.daybreak(picks.harness, picks.profile, model) == program, do: program)

  defp string(nil), do: nil
  defp string(value), do: to_string(value)

  # `project` is nil for a standalone thread.
  defp save(thread, project, picks, opts) do
    profile = {picks.harness, picks.profile}

    with {:harness, harness} when harness != nil <- {:harness, picks.harness},
         {:ok, model, effort} <- check_picks(thread, harness, picks),
         nil <- if(!metadata_only?(thread, picks), do: login_refusal(project, profile, opts)),
         {:ok, title} <- screen_title(picks.title, thread.title, opts[:by]),
         {:ok, description} <- screen_title(picks.description, thread.description, opts[:by]) do
      picks = %{picks | model: model, effort: effort, title: title, description: description}

      thread
      |> Thread.changeset(%{
        picks
        | service_tier: tier(picks, model),
          access_program: access_program(picks, model)
      })
      |> put_domain()
      |> sources(opts[:by])
      |> persist(opts[:by])
      |> tap(&other_login(&1, thread))
    else
      {:harness, nil} ->
        {:error, "Pick Claude, Codex, Antigravity or Grok."}

      why when is_binary(why) ->
        {:error, {:refused, why}}

      {:error, _} = error ->
        error
    end
  end

  # A thread in no project can be of the other domain on another login, and then the lists here
  # and on linked machines have to read it again.
  defp other_login({:ok, %Thread{id: id} = saved}, %Thread{id: id} = before) do
    if {saved.harness, saved.profile} != {before.harness, before.profile}, do: changed(id)
  end

  defp other_login(_new_or_refused, _thread), do: :ok

  defp metadata_only?(thread, picks) do
    fields = @picks -- [:title, :description]
    current = Map.take(thread, fields)
    %{current | effort: string(thread.effort)} == Map.take(picks, fields)
  end

  # Session startup can outlast another send or a rename.
  defp persist(changeset, :first_message) do
    with {:ok, thread} <- Ecto.Changeset.apply_action(changeset, :update) do
      case Repo.update_all(from(t in still_titled(changeset.data), select: t),
             set: [
               title: thread.title,
               title_source: thread.title_source,
               updated_at: DateTime.utc_now()
             ]
           ) do
        {1, [named]} -> {:ok, named}
        {0, _} -> Repo.reload(changeset.data) |> current_thread()
      end
    end
  end

  # The owner can rename a thread while Ontic's model still thinks, and then theirs stays.
  # The first write holds the row until the title is in.
  defp persist(%{data: read, changes: %{title: _new}} = changeset, :house) do
    same = still_titled(read)

    Repo.transaction(fn ->
      case Repo.update_all(same, set: [updated_at: DateTime.utc_now()]) do
        {1, _} -> Repo.update(changeset)
        {0, _} -> read |> Repo.reload() |> current_thread()
      end
    end)
    |> then(fn {:ok, saved} -> saved end)
  end

  defp persist(changeset, _by), do: Repo.insert_or_update(changeset)

  defp still_titled(%Thread{id: id, title: nil}),
    do: from(t in Thread, where: t.id == ^id and is_nil(t.title))

  defp still_titled(%Thread{id: id, title: title}),
    do: from(t in Thread, where: t.id == ^id and t.title == ^title)

  defp current_thread(nil), do: {:error, :not_found}
  defp current_thread(thread), do: {:ok, thread}

  # Who wrote a title or description that changed (ontic.house.req.sources).
  defp sources(changeset, by) do
    source = source(by)

    Enum.reduce([title: :title_source, description: :description_source], changeset, fn
      {field, source_field}, changeset ->
        case Ecto.Changeset.fetch_change(changeset, field) do
          {:ok, nil} -> Ecto.Changeset.put_change(changeset, source_field, nil)
          {:ok, _text} -> Ecto.Changeset.put_change(changeset, source_field, source)
          :error -> changeset
        end
    end)
  end

  defp source(:owner), do: :manual
  defp source(:first_message), do: :first_message
  defp source(:house), do: :ontic
  defp source(_by), do: :agent

  # A save that keeps the thread's own model and effort never fails on
  # them, so a rename still saves while the catalog that listed the model
  # is not captured yet or the model has retired.
  defp check_picks(thread, harness, picks) do
    kept? =
      {thread.harness, thread.profile, thread.model, string(thread.effort)} ==
        {harness, picks.profile, picks.model, picks.effort}

    case Models.check(harness, picks.profile, picks.model, picks.effort) do
      {:error, _} when kept? and is_binary(picks.model) -> {:ok, picks.model, picks.effort}
      result -> result
    end
  end

  # The owner picks any login. An agent that opens a thread is cautioned when a
  # personal project would run on a work login (Ontic.Domains.Crossing).
  defp login_refusal(project, profile, opts) do
    if opts[:by] == :agent and opts[:link] == nil,
      do: Domains.Crossing.login(opts[:session], project, profile),
      else: Domains.refusal(profile)
  end

  # An unchanged title was screened when it was written.
  defp screen_title(nil, _previous, _by), do: {:ok, nil}
  defp screen_title(title, title, _by), do: {:ok, title}
  defp screen_title(title, _previous, :owner), do: {:ok, title}

  defp screen_title(title, _previous, _by) do
    case Secrets.screen(title) do
      :clean ->
        {:ok, title}

      {:found, findings} ->
        {:ok, Secrets.redact(title, findings)}

      {:error, reason} ->
        Logger.warning("thread title not screened: #{inspect(reason)}")
        {:error, @unscreened}
    end
  end

  defp set_archived(thread, at) do
    with {:ok, thread} <- thread |> Ecto.Changeset.change(archived_at: at) |> Repo.update() do
      if at, do: Ontic.Attention.LeftWaiting.over("thread:" <> thread.id, :away)
      # Without a live session nothing else says so.
      changed(thread.id)
      {:ok, thread}
    end
  end

  # Ends the thread's live session and waits for its process to go, then
  # ends any row still live in the record, as Recovery leaves an idle one.
  defp end_live(key, id, reason \\ :ended_by_owner, wait_ms \\ to_timeout(second: 15)) do
    stop_live(key, reason, wait_ms)
    rows = Repo.all(from s in Session, where: s.thread_id == ^id and s.status != :ended)
    now = DateTime.utc_now()
    for row <- rows, do: Records.end_row!(row, reason, now)
    rows != []
  end

  defp stop_live(key, reason, wait_ms) do
    with sid when is_binary(sid) <- Runtime.lookup(key),
         pid when is_pid(pid) <- Runtime.whereis(sid) do
      ref = Process.monitor(pid)

      if reason == :finished,
        do: GenServer.cast(pid, :archive),
        else: Runtime.end_session(sid, reason)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        wait_ms ->
          Process.demonitor(ref, [:flush])
          # The session may have committed its end but stalled before closing the gate.
          Runtime.Gate.Rows.close(sid)
      end
    end
  end
end
