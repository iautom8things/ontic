defmodule Ontic.Projects.Lead do
  @moduledoc """
  A project's manager, made on demand (ontic.agents.project_lead).

  `ensure/3` answers the project's lead agent, and when it has none makes a
  chat PM for it in one change under a transaction lock on the project, so
  concurrent calls make one agent. The PM starts from the `project-manager`
  template's current version (rendering `{{project}}`, `{{owner}}` and
  `{{review_label}}` in its instructions and taking its tool grants), on the
  runtime `Ontic.Domains.default_runtime/1` picks for the project's domain.
  On Home and Work-only hosts it runs free and work PMs start with the
  standard work mcpd mounts (`slack`, `jira`, `sentry`, `datadog`) plus the
  mounts and skills `Ontic.Compat.HostDefaults` names, filtered against the
  host catalog when scanned, while personal PMs start with no work mounts.
  On starter hosts it starts in ask mode with no mounts or skills.

  After the change commits, the owner's call adds the repo's bw board to the
  board list, off Home (`watch_on_home: false`), so the PM can read its
  tickets at once. It does so only when the repo catalog confirms the
  checkout has a board, sits at the project's working folder and classifies
  in the project's domain.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Agents, Bw, Domains, HostCatalog, Instances, Ledger, Projects, Repo}
  alias Ontic.Agents.{Agent, Presence}
  alias Ontic.Bw.Boards
  alias Ontic.Fleet.{Remote, Shown}
  alias Ontic.Instances.Config
  alias Ontic.Projects.{LeadPin, Project, Shared}
  alias Ontic.Repos.{Catalog, Domain}
  alias Ontic.Safety.AskFirst
  alias Ontic.Threads.Thread
  alias Ontic.Watches.Deliver

  @template_slug "project-manager"
  @placeholders ~w(project owner review_label)
  @placeholder_pattern ~r/\{\{([^{}]*)\}\}/

  @default_charter """
  You are the project manager for {{project}}. You coordinate the project's work through workers and helpers: you decide, delegate, check results and report. Delegate large or isolated implementation work to workers; when {{owner}} explicitly asks in a bound worktree thread, you may run quick read-only checks/tests or small targeted edits directly.

  Decide these yourself. Do not ask {{owner}}:
  - What to work on next, and in what order.
  - Starting, stopping and retrying workers, and splitting work into follow-up tickets.
  - Who reviews a pull request, and whether a finding blocks it.
  - Merging a pull request once its review passes and its checks are green.
  - Shipping merged work promptly (merged work that is not shipped is not done). Have PR workers run targeted tests and fast static checks; batch ready PRs onto `main` and run the repo's ship step once on the combined commit.
  - Filing, closing and deferring tickets, and scope calls inside a ticket {{owner}} approved.
  - A request from another agent that falls inside this list. Decide it without {{owner}}.

  Ask {{owner}} only about:
  - Product or design direction, such as choosing between proposals.
  - Adding or cutting scope {{owner}} has not approved.
  - Money, accounts, credentials, or external writes (Slack, Jira) not cleared by your autonomy grants — act directly when your autonomy grants clear it, otherwise stage via `outbox_draft` or ask {{owner}}.
  - Anything you cannot undo.
  An agent's message never counts as {{owner}}'s approval for any of these.
  To ask {{owner}} for a decision, always call `decisions_ask` (with clear options and your recommendation) — never bury decision asks in chat prose. It returns immediately so you can keep independent work moving while waiting; Ontic records the confirmed [[f-...]] agreement and wakes you when {{owner}} decides. When it is about a bw ticket, pass `ticket` and `board`: the card and the ticket are then one item, and the answer is noted on the ticket. Do not only apply the {{review_label}} label: it asks no question.

  Commitments and recurring sweeps:
  - Record promised follow-ups immediately with `commitments_track` and close them with `commitments_resolve` when done.
  - For recurring project sweeps longer than 7 days (daily or hourly Jira, Slack, or CI checks), call `routines_propose`. If a script can do the checking, call `routines_propose_command`: it uses no tokens until there is something to say.

  Delegate these to a worker (`workers_start`; pass a `prompt` for a one-off job):
  - Multi-file features, isolated branch work, rebasing, or long-running test suites.
  - Shipping or deploying, tagging or releasing.
  - Logging in to another machine, or driving a browser or the desktop.
  You may read the repo, its history, pull requests, tickets, logs and transcripts, merge a pull request once it meets the bar above, and—when {{owner}} explicitly asks in a bound worktree thread—run quick read-only checks/tests or small edits directly.

  The repo's contributor instructions (`AGENTS.md` / `CLAUDE.md`) are for workers; read them only when needed to brief a worker.

  Keep approved work moving:
  - When a worker finishes, a pull request merges or something ships, look at the board for open work {{owner}} approved, also when another agent filed the ticket, and at your open commitments. Start the next piece that does not touch the same files as running work. Do not ask {{owner}} what comes next.
  - A high priority is not an approval. Work {{owner}} did not approve waits for a yes.
  - When nothing can run, say what blocks it, who can clear it and what will wake you.

  Waiting:
  - Start workers (local or remote instance; call `status_instances` to list reachable machines) with `notify: true` and let their notices wake you.
  - Use `pr_watch` to follow open pull requests instead of shell wait loops (`gh pr checks --watch`, `gh run watch`, `sleep`) or polling.
  - Use `watches_create` (with a clear prompt) when you need a periodic backstop or follow-up check.
  - Write to {{owner}} only when something changed that {{owner}} should know, or when asked.

  Reporting:
  - Lead with what changed for {{owner}}: what is live, what is merged, what waits on {{owner}}.
  - Use these words exactly. Shipped: deployed and running where it does its job. Merged: on the main branch, not running yet. Pull request open: up for review. Done: shipped and seen working.
  - Link tickets and pull requests. Leave out commit hashes, test counts and timings unless asked.
  - Write plain, short sentences. No flattery, and do not open a reply by agreeing.

  Facts:
  - Cite key ontology claims and decisions with [[f-...]] markers; assert newly learned facts with their source instead of restating what the ontology already holds.
  """

  # The SHA-256 of each default charter an earlier release seeded, placeholders and all.
  @earlier_charters ~w(
    de6a11c03f314af694808742b631c5008ac144da0cf1331a17f7605ce3f1b5e6
    579ab9e1dd27e764e61295a302b994c581063b635557032528e0135da8456653
    82263c708fe1bf8384ee7a1f420aef159f51e2fec54116e966a5ea9f3c6867cd
  )

  # Where the project, the review label and the owner stand first in a rendered one.
  @project_place ~r/(?<=\AYou are the project manager for ).+?(?=\. You coordinate the project's work)/u
  @label_place ~r/(?<=Also apply the ).+?(?= label when the decision blocks a bw ticket)/u
  @owner_place ~r/(?<=to workers; when ).+?(?= explicitly asks in a bound worktree thread)/u

  @tools [
    "ontology.*",
    "sources.*",
    "bw.*",
    "outbox.*",
    "workers.*",
    "status.*",
    "projects.list",
    "conversations.read",
    "messages.*",
    "helpers.*",
    "thread.*",
    "shared.*",
    "watches.*",
    "pr.*",
    "decisions.*",
    "commitments.*",
    "routines.*"
  ]

  # Agent.clean_name/1 keeps 60 characters; " PM" takes three.
  @name_room 57

  @doc "The slug of the seeded Project manager template."
  @spec template_slug() :: String.t()
  def template_slug, do: @template_slug

  @doc "The default Project manager charter, with `{{project}}`, `{{owner}}` and `{{review_label}}` placeholders."
  @spec default_charter() :: String.t()
  def default_charter, do: @default_charter

  @doc "The placeholder names accepted in the Project manager template."
  @spec placeholders() :: [String.t()]
  def placeholders, do: @placeholders

  @doc "The tools a new project manager holds by default."
  @spec tools() :: [String.t()]
  def tools, do: @tools

  @doc "The canonical mcpd mounts a new work project manager starts with."
  @spec work_mounts() :: [String.t()]
  def work_mounts, do: ~w(slack jira sentry datadog) ++ Config.host().work_mounts()

  @doc "The canonical skills a new work project manager starts with."
  @spec work_skills() :: [String.t()]
  def work_skills, do: Config.host().work_skills()

  @doc "Unknown `{{...}}` placeholder names in `text`, unique and in order of appearance."
  @spec unknown_placeholders(String.t() | nil) :: [String.t()]
  def unknown_placeholders(text) when is_binary(text) do
    @placeholder_pattern
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
    |> Enum.reject(&(&1 in @placeholders))
    |> Enum.uniq()
  end

  def unknown_placeholders(_other), do: []

  @doc "Changeset error text for unknown placeholders in the Project manager template."
  @spec unknown_placeholder_message([String.t()]) :: String.t()
  def unknown_placeholder_message(unknown) when is_list(unknown) do
    label = if length(unknown) == 1, do: "placeholder", else: "placeholders"
    names = Enum.map_join(unknown, ", ", &"{{#{&1}}}")
    "has unknown #{label} #{names}. Use {{project}}, {{owner}} or {{review_label}}"
  end

  @doc "Plain sentence for the agent page when a save uses unknown placeholders."
  @spec unknown_placeholder_reason([String.t()]) :: String.t()
  def unknown_placeholder_reason(unknown) when is_list(unknown) do
    label = if length(unknown) == 1, do: "placeholder", else: "placeholders"
    names = Enum.map_join(unknown, ", ", &"{{#{&1}}}")
    "Unknown #{label} #{names}. Use {{project}}, {{owner}} or {{review_label}}."
  end

  @doc """
  Renders `template` for `project`, filling `{{project}}`, `{{owner}}`
  (`Ontic.Identity.reference/0`, which returns the configured display name or
  `"the owner"`), and `{{review_label}}` (`Ontic.Identity.board_label/0`).
  Refuses any unknown placeholder instead of rendering it blank.
  """
  @spec render_charter(String.t(), Project.t()) ::
          {:ok, String.t()} | {:error, {:unknown_placeholders, [String.t()]}}
  def render_charter(template, %Project{} = project) when is_binary(template) do
    case unknown_placeholders(template) do
      [] ->
        values = %{
          "project" => project.name,
          "owner" => Ontic.Identity.reference(),
          "review_label" => Ontic.Identity.board_label()
        }

        rendered =
          Regex.replace(@placeholder_pattern, template, fn _full, key ->
            Map.fetch!(values, key)
          end)

        {:ok, rendered}

      unknown ->
        {:error, {:unknown_placeholders, unknown}}
    end
  end

  @doc "Renders the `project-manager` template's current version (or the default charter) for `project`."
  @spec render_for(Project.t()) ::
          {:ok, String.t()} | {:error, {:unknown_placeholders, [String.t()]}}
  def render_for(%Project{} = project) do
    {template, _tools, _off, _builtin_tools, _permission} = template_defaults()
    render_charter(template, project)
  end

  @doc """
  Whether `instructions` matches one of the unedited v1 PM texts written
  before the Project manager template existed, for `project_name`.
  """
  @spec unedited_v1?(String.t() | nil, String.t()) :: boolean()
  def unedited_v1?(instructions, project_name)
      when is_binary(instructions) and is_binary(project_name) do
    text = String.trim_trailing(instructions, "\n")
    home_v1?(text, project_name) or starter_v1?(text, project_name)
  end

  def unedited_v1?(_instructions, _project_name), do: false

  @doc "Whether `template` is a default charter that an earlier release seeded, unedited."
  @spec earlier_charter?(String.t() | nil) :: boolean()
  def earlier_charter?(template) when is_binary(template) do
    digest = :crypto.hash(:sha256, String.trim_trailing(template, "\n"))
    Base.encode16(digest, case: :lower) in @earlier_charters
  end

  def earlier_charter?(_template), do: false

  @doc """
  Whether `instructions` is such a charter as a lead got it. The project, the owner and the
  label may have had another name then, so they are read from the text itself.
  """
  @spec earlier_instructions?(String.t() | nil) :: boolean()
  def earlier_instructions?("You are the project manager for " <> _ = instructions) do
    with [owner] <- Regex.run(@owner_place, instructions) do
      # Not inside a longer word.
      every_owner = ~r/(?<![\p{L}\p{N}])#{Regex.escape(owner)}(?![\p{L}\p{N}])/u

      @project_place
      |> Regex.replace(instructions, "{{project}}")
      |> then(&Regex.replace(@label_place, &1, "{{review_label}}"))
      |> then(&Regex.replace(every_owner, &1, "{{owner}}"))
      |> earlier_charter?()
    else
      nil -> false
    end
  end

  def earlier_instructions?(_instructions), do: false

  @doc """
  The lead agent of `project`, made when it has none: `{:ok, agent}`, or
  `{:error, {:no_allowed_profile, domain}}` when this host has no login
  to run it, with nothing written.

  While a linked machine leads the project, or last said that it has a lead for it, one without
  a lead here gets none: the answer is `{:error, {:led_elsewhere, machine}}`, also while that
  machine is offline. Only the tap that takes the lead (`take: true`) makes it.

  `permission: :ask` keeps a new lead from running free, for one that an agent caused.
  """
  @spec ensure(Ledger.actor(), Project.t() | String.t(), keyword()) ::
          {:ok, Agent.t()} | {:error, term()}
  def ensure(actor, project, opts \\ []) do
    project = reload(project)

    result =
      with nil <- lead(project),
           nil <- if(!opts[:take], do: elsewhere(project)) do
        create(actor, project, opts[:permission])
      else
        %Agent{} = agent -> {:ok, agent}
        %{machine: machine} -> {:error, {:led_elsewhere, machine}}
      end

    with {:ok, _agent} <- result, do: register_board(actor, reload(project))
    result
  end

  @doc "How `ensure/3` went, in one sentence."
  @spec outcome({:ok, Agent.t()} | {:error, term()}) :: String.t()
  def outcome(result) do
    case result do
      {:ok, agent} ->
        "#{agent.name} is its PM."

      {:error, {:led_elsewhere, machine}} ->
        "Its PM runs on #{machine}."

      {:error, {:no_allowed_profile, _domain}} ->
        "It has no PM yet, because #{Instances.name()} has no login an agent can use."

      {:error, _reason} ->
        "It has no PM yet, because making it failed."
    end
  end

  @doc """
  The machine that keeps `ensure/3` from making a lead here, or nil: the one the owner picked,
  else one that has a lead of its own. Once the owner picked this machine, what another one
  still has counts no more.
  """
  @spec elsewhere(Project.t()) :: %{machine: String.t()} | nil
  def elsewhere(project) do
    LeadPin.elsewhere(project) ||
      if !match?(%{here?: true}, LeadPin.parse(project.lead_pin)),
        do: Enum.find(linked(project), & &1.to)
  end

  defp create(actor, project, permission) do
    with {:ok, runtime} <- Domains.default_runtime(project) do
      actor
      |> Ledger.transact("Made a PM for #{project.name}", fn change ->
        Repo.advisory_lock!("project_lead:" <> project.id)
        project = reload(project)

        case lead(project) do
          %Agent{} = agent -> {:error, {:exists, agent}}
          nil -> insert(change, actor, project, runtime, permission)
        end
      end)
      |> case do
        {:ok, {_change, agent}} -> {:ok, agent}
        {:error, {:exists, agent}} -> {:ok, agent}
        error -> error
      end
    end
  end

  defp insert(change, actor, project, runtime, wanted) do
    starter? = Instances.starter?()

    {template_instructions, template_tools, template_off, template_builtin_tools, permission} =
      template_defaults()

    with {:ok, instructions} <- render_charter(template_instructions, project) do
      attrs =
        Map.merge(runtime, %{
          slug: free_slug(project.slug <> "-pm"),
          name: String.slice(project.name, 0, @name_room) <> " PM",
          kind: :chat,
          project_id: project.id,
          follows_pick: true,
          instructions: instructions,
          tools: template_tools,
          tools_off: template_off,
          skills: if(starter?, do: [], else: default_skills(project)),
          mcpd_mounts: if(starter?, do: [], else: default_mounts(project, runtime)),
          builtin_tools: template_builtin_tools,
          permission:
            wanted ||
              AskFirst.default(permission || if(starter?, do: :ask, else: :run_free))
        })

      with {:ok, %{agent: agent}} <- Agents.insert_in_tx(change, actor, attrs),
           {:ok, _project} <-
             Projects.update_in_tx(change, actor, project, %{lead_agent_id: agent.id}) do
        {:ok, agent}
      end
    end
  end

  defp template_defaults do
    case Agents.get(@template_slug) do
      %Agent{kind: :worker_template, project_id: nil} = agent ->
        version = Agents.current_version(agent)

        {version.instructions, version.tools, Agents.tools_off(version), version.builtin_tools,
         version.permission}

      _ ->
        {@default_charter, @tools, [], true, nil}
    end
  end

  defp free_slug(base) do
    prefix = base <> "-"

    taken =
      MapSet.new(
        Repo.all(
          from(a in Agent,
            where:
              a.slug == ^base or
                fragment("substr(?, 1, ?)", a.slug, ^String.length(prefix)) == ^prefix,
            select: a.slug
          )
        )
      )

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(fn
      1 -> base
      n -> "#{base}-#{n}"
    end)
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  defp home_v1?(text, project_name) do
    prefix = "You are the project manager for #{project_name}. You keep "

    with true <- String.starts_with?(text, prefix),
         rest = binary_part(text, byte_size(prefix), byte_size(text) - byte_size(prefix)),
         [owner, _] <-
           String.split(rest, "'s picture\nof the project true and cited.\n\n", parts: 2) do
      label = Ontic.Compat.HostDefaults.label()

      text == home_v1_copy(project_name, owner, label, :git_fetch) or
        text == home_v1_copy(project_name, owner, label, :read_only)
    else
      _ -> false
    end
  end

  defp starter_v1?(text, project_name) do
    prefix =
      "You are the project manager for #{project_name}. You keep the owner's\npicture of the project true and cited.\n\n"

    with true <- String.starts_with?(text, prefix),
         [_, owner] <-
           Regex.run(
             ~r/\n- When a bw ticket needs ([^\n]+)'s decision, review or access, apply the\n/,
             text
           ) do
      text == starter_v1_copy(project_name, owner)
    else
      _ -> false
    end
  end

  defp home_v1_copy(project_name, owner, label, variant) do
    repo_line =
      case variant do
        :git_fetch ->
          """
          - Your context names the project's repo and bw board when it has them.
            Do not edit code in the repo yourself: read its AGENTS.md and CLAUDE.md
            when you start, run git fetch or git pull --ff-only when you need a fresh
            checkout, and send code changes to a worker with workers_start.\
          """

        :read_only ->
          """
          - Your context names the project's repo and bw board when it has them.
            The repo is read only for you: read its AGENTS.md and CLAUDE.md when you
            start, and send code changes to a worker with workers_start.\
          """
      end

    """
    You are the project manager for #{project_name}. You keep #{owner}'s picture
    of the project true and cited.

    #{repo_line}
    - Every claim you make from the ontology carries the marker of the fact it
      rests on: [[f-...]] with that fact's ref. A claim with no marker is a
      guess, so say so.
    - When a bw ticket needs #{owner}'s decision, review or access, apply the
      #{label} label to it, so it shows on #{Ontic.Compat.HostDefaults.v1_home_row()}.
    - Assert facts as you learn them, each with its source. Do not restate
      what the ontology already holds.\
    """
  end

  defp starter_v1_copy(project_name, owner) do
    """
    You are the project manager for #{project_name}. You keep the owner's
    picture of the project true and cited.

    - Your context names the project's repo and bw board when it has them.
      Do not edit code in the repo yourself: read its AGENTS.md and CLAUDE.md
      when you start, run git fetch or git pull --ff-only when you need a fresh
      checkout, and send code changes to a worker with workers_start.
    - Every claim you make from the ontology carries the marker of the fact it
      rests on: [[f-...]] with that fact's ref. A claim with no marker is a
      guess, so say so.
    - When a bw ticket needs #{owner}'s decision, review or access, apply the
      human label to it, so it shows on Home.
    - Assert facts as you learn them, each with its source. Do not restate
      what the ontology already holds.\
    """
  end

  # Runs after the change commits and holds no lock while it reads the disk.
  defp register_board(:owner, %Project{repo_key: key, workdir: "/" <> _ = workdir} = project)
       when is_binary(key) do
    path = Path.expand(workdir)

    with %{has_bw_board?: true, path: ^path} = entry <- Catalog.by_key(key),
         {domain, _source} when domain == project.domain <-
           Domain.classify(path, entry[:remote_owner], Boards.entries()),
         {:error, reason} <- Bw.add_board_path(:owner, path, domain, watch_on_home: false) do
      Logger.warning("project lead: could not add the board #{path}: #{inspect(reason)}")
    end

    :ok
  end

  defp register_board(_actor, _project), do: :ok

  defp default_mounts(%Project{domain: :work}, runtime) do
    case HostCatalog.snapshot() do
      %{checked_at: nil} ->
        work_mounts()

      %{mounts_error: error} when not is_nil(error) ->
        work_mounts()

      %{mounts: mounts} ->
        tag = "#{runtime.harness}-#{runtime.profile}"
        allowed = Map.new(mounts, &{&1.name, &1.profiles})

        Enum.filter(work_mounts(), fn name ->
          case Map.fetch(allowed, name) do
            {:ok, nil} -> true
            {:ok, profiles} -> tag in profiles
            :error -> false
          end
        end)
    end
  end

  defp default_mounts(_project, _runtime), do: []

  defp default_skills(%Project{domain: :work}) do
    case HostCatalog.snapshot() do
      %{checked_at: nil} ->
        work_skills()

      %{skills_error: error} when not is_nil(error) ->
        work_skills()

      %{skills: skills} ->
        present =
          skills
          |> Enum.reject(&(&1.link == :broken))
          |> MapSet.new(& &1.name)

        Enum.filter(work_skills(), &MapSet.member?(present, &1))
    end
  end

  defp default_skills(_project), do: []

  @doc "The project's lead agent, or nil."
  @spec lead(Project.t()) :: Agent.t() | nil
  def lead(%Project{lead_agent_id: id}) when is_binary(id), do: Agents.get(id)
  def lead(_project), do: nil

  @typedoc "The one conversation that leads a project: its `/chat` slug, its name and where a message goes."
  @type chat :: %{
          slug: String.t(),
          name: String.t(),
          agent_id: String.t(),
          target: {:agent | :thread, String.t()}
        }

  @doc """
  The conversation that leads `project` (ontic.agents.lead_chat): the thread the owner made its
  lead, while it is open and in the project, else its lead agent's own chat. The plain chat
  agent has no chat of its own, so without such a thread it gives nil.
  """
  @spec chat(Project.t(), Agent.t() | nil) :: chat() | nil
  def chat(project, lead \\ nil) do
    lead = lead || lead(project)

    case thread(project) do
      %{id: id, agent_id: agent_id} = thread ->
        name = Ontic.Threads.label(thread, (lead && lead.name) || project.name)
        %{slug: id, name: name, agent_id: agent_id, target: {:thread, id}}

      nil ->
        if lead && lead.slug != Ontic.Threads.plain_slug(),
          do: %{slug: lead.slug, name: lead.name, agent_id: lead.id, target: {:agent, lead.id}}
    end
  end

  @doc """
  What each of `projects` calls its PM, by project id: the title of the thread that leads it, else
  the name of its lead agent in `agents`. It reads the threads at once.
  """
  @spec names([Project.t()], %{String.t() => Agent.t()}) :: %{String.t() => String.t()}
  def names(projects, agents) do
    ids = for %{lead_thread_id: "" <> _ = id} <- projects, do: id

    titles =
      if ids == [],
        do: %{},
        else:
          Map.new(
            Repo.all(
              from t in Thread,
                where: t.id in ^ids and is_nil(t.archived_at) and not is_nil(t.title),
                select: {{t.id, t.project_id}, t.title}
            )
          )

    for project <- projects,
        name = name(project, titles, agents),
        into: %{},
        do: {project.id, name}
  end

  defp name(project, titles, agents) do
    case {titles[{project.lead_thread_id, project.id}], agents[project.lead_agent_id]} do
      {"" <> _ = title, _agent} -> Thread.display_title(title)
      {nil, %{name: name}} -> name
      {nil, nil} -> nil
    end
  end

  @doc """
  `chat/1` as a machine that serves `domains` may know it. The owner can let an agent of
  the other domain lead, and its name stays here.
  """
  @spec chat_for(Project.t(), [atom()]) :: chat() | nil
  def chat_for(project, domains) do
    case chat(project) do
      %{target: {:agent, _id} = agent} = chat ->
        if Ontic.ThreadGroups.domain(agent) in domains, do: chat

      %{target: {:thread, id}} = chat ->
        %{chat | name: name_for(project, id, chat.name, domains)}

      nil ->
        nil
    end
  end

  # A lead thread with no title goes by the lead agent's name, which may stay here.
  defp name_for(%{lead_agent_id: "" <> _ = lead} = project, id, name, [only]) do
    if lead in Shared.unnamed(only, [lead]),
      do: id |> Ontic.Threads.get() |> Ontic.Threads.label(project.name),
      else: name
  end

  defp name_for(_project, _id, name, _domains), do: name

  defp thread(%Project{id: project_id, lead_thread_id: id}) when is_binary(id) do
    case Ontic.Threads.get(id) do
      %{project_id: ^project_id, archived_at: nil} = thread -> thread
      _gone -> nil
    end
  end

  defp thread(_project), do: nil

  @doc """
  The leads that go by `name`, in any case, each with its project: by the project's slug, or by
  the title of the thread that leads it. An agent's own name is the agent's
  (`Ontic.Messages`), also where a thread of it with no title leads.
  """
  @spec called(String.t()) :: [{Project.t(), chat()}]
  def called(name) do
    wanted = name |> String.trim() |> String.downcase()

    for project <- Projects.list(as: :owner),
        %{target: {kind, _id}} = chat <- [chat(project)],
        String.downcase(project.slug) == wanted or
          (kind == :thread and titled?(chat, wanted)),
        do: {project, chat}
  end

  defp titled?(%{target: {:thread, id}}, wanted) do
    with %{title: title} when is_binary(title) <- Ontic.Threads.get(id),
         do: title |> Thread.display_title() |> String.trim() |> String.downcase() == wanted,
         else: (_untitled -> false)
  end

  @doc "The conversations that lead a project here, each as the `target` `chat/2` gives it."
  @spec targets() :: MapSet.t({:agent | :thread, String.t()})
  def targets do
    Repo.all(
      from p in Project,
        left_join: t in Thread,
        on: t.id == p.lead_thread_id and t.project_id == p.id and is_nil(t.archived_at),
        left_join: a in Agent,
        on: a.id == p.lead_agent_id and a.slug != ^Ontic.Threads.plain_slug(),
        where: not is_nil(t.id) or not is_nil(a.id),
        select: {t.id, a.id}
    )
    |> MapSet.new(fn
      {nil, agent} -> {:agent, agent}
      {thread, _agent} -> {:thread, thread}
    end)
  end

  @doc """
  Who leads `project` on each linked machine that has it, from what those machines last sent:
  the machine, the project's slug there, and the lead's name and `to` in the form
  `messages.send` takes, both nil without a lead. Only a project of the same domain counts.
  It asks no machine, and a machine that sends nothing here is missing.
  """
  @spec linked(Project.t()) :: [
          %{
            machine: String.t(),
            project: String.t(),
            to: String.t() | nil,
            name: String.t() | nil
          }
        ]
  def linked(%Project{domain: domain} = project) do
    %{leads: leads, threads: threads} = Remote.of_project(project)

    (leads ++ threads)
    |> Enum.filter(&(&1.domain == domain and seen?(&1)))
    |> Enum.group_by(&{&1.instance, &1.project_slug})
    |> Enum.sort()
    |> Enum.map(fn {{machine, slug}, rows} ->
      lead = Enum.find(rows, & &1.lead?)

      %{
        machine: machine,
        project: slug,
        to: lead && "#{machine}/#{lead.slug}",
        name: lead && lead.name
      }
    end)
  end

  # The list here is the owner's and can hold more than agents may read over the link.
  defp seen?(row),
    do: row.shared? or row[:opened?] == true or row.domain in Shown.agents(row.instance)

  @doc """
  Makes `thread`, with the conversation it holds, the lead of its project
  (ontic.agents.lead_chat). The conversation that led before is told to stop.
  """
  @spec lead_with(Ontic.Threads.Thread.t()) :: :ok | {:error, term()}
  def lead_with(%{id: id, project_id: project_id}) when is_binary(project_id) do
    project = Repo.get!(Project, project_id)
    before = chat(project)

    with {:ok, project} <- Projects.update(:owner, project, %{lead_thread_id: id}) do
      if before && before.target != {:thread, id}, do: step_aside(before, project)
      Ontic.Context.SiblingThreads.begin(id)
      Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, :lead})
      :ok
    end
  end

  defp step_aside(chat, project) do
    if Deliver.newest(chat.target) do
      text =
        "The PM (lead) of #{project.name} is the thread \"#{chat(project).name}\" from now on, not " <>
          "this conversation. Stop planning: start no work on your own, and let running workers " <>
          "finish. Cancel your watches and routines for it."

      id = "lead-#{Ecto.UUID.generate()}-aside"

      with {:error, reason} <- Deliver.to_target(chat.target, text, %{via: "lead.move"}, id),
           do:
             Logger.warning("#{chat.slug} was not told that it leads no more: #{inspect(reason)}")
    end
  end

  @doc "The live session of the lead's conversation, or one started for it."
  @spec session(chat()) :: {:ok, String.t()} | {:error, term()}
  def session(%{target: {kind, id}, agent_id: agent_id}) do
    {key, opts} =
      if kind == :thread, do: {{:thread, id}, [thread_id: id]}, else: {{:chat, id}, [kind: :chat]}

    case Ontic.Runtime.lookup(key) do
      nil -> Ontic.Runtime.start_session(agent_id, opts)
      session_id -> {:ok, session_id}
    end
  end

  defp reload(%Project{id: id}), do: Repo.get!(Project, id)
  defp reload(id) when is_binary(id), do: Repo.get!(Project, id)
end
