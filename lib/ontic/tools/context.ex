defmodule Ontic.Tools.Context do
  @moduledoc """
  Who is calling a tool: the session, its agent and the version it runs
  (narrowed to the read tools for an eval session, `Ontic.Evals.ToolSet`,
  and for a `/btw` side chat, `side_chat/1`),
  the session's current turn, the ledger actor for its writes, the domain
  its reads are scoped to and the time the call is answered for.

  The current turn is the session's newest turn record. A session's first
  tool call can arrive before C1 has written turn 1, so a session with no
  turn record calls from turn 1.

  The read scope is `Ontic.Domains.reads/1`: a work profile reads work and the
  personal project its session runs for, and a personal profile or an agent
  with no project reads both. An unmarked profile counts as work.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Domains, Repo, ThreadGroups}
  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Evals.StandIns
  alias Ontic.Sessions.{Session, Turn}

  @enforce_keys [:session, :agent, :version, :turn, :actor, :scope, :now]
  defstruct [:shared_project_id, :session, :agent, :version, :turn, :actor, :scope, :now]

  @type t :: %__MODULE__{
          shared_project_id: String.t() | nil,
          session: Session.t(),
          agent: Agent.t(),
          version: Version.t(),
          turn: pos_integer(),
          actor: Ontic.Ledger.actor(),
          scope: {:agent, :work | :personal},
          now: DateTime.t()
        }

  @doc "The context of a call from `session`, answered as of `now`."
  @spec for_session(Session.t(), DateTime.t()) :: t()
  def for_session(%Session{} = session, now \\ DateTime.utc_now()) do
    agent = Repo.get!(Agent, session.agent_id)

    version =
      (session.agent_version_id && Repo.get(Version, session.agent_version_id)) ||
        Agents.current_version(agent)

    # An eval session runs the PM's definition with reads only
    # (ontic.visibility.eval_tools_read_only), and a /btw side chat with
    # the reads that write nothing at all.
    # A trial keeps every tool, since a stand-in answers for each
    # (ontic.evals.stand_ins).
    version =
      cond do
        StandIns.trial?(session) -> StandIns.narrow(version, session)
        session.kind == :eval -> Ontic.Evals.ToolSet.narrow(version)
        session.kind == :side_chat -> side_chat(version)
        true -> version
      end

    turn =
      Repo.one(from t in Turn, where: t.session_id == ^session.id, select: max(t.seq)) || 1

    domain = Domains.reads(session)

    %__MODULE__{
      shared_project_id: Domains.shared_project_id(domain, session.project_id),
      session: session,
      agent: agent,
      version: version,
      turn: turn,
      actor: {:agent, agent.id, session.id, turn},
      scope: {:agent, domain},
      now: now
    }
  end

  @doc """
  `version` as a `/btw` side chat runs it (ontic.runtime.session.req.side_chat):
  the eval read tools it grants (`Ontic.Evals.ToolSet.reads/0`) but
  `sources.read`, which marks a source gone when its file is missing, run
  free with no mcpd mount and none of the harness's own tools. A side chat
  reads and writes nothing. Only Claude can turn its own tools off, so on any
  other harness they ask the owner before they change something.
  """
  @spec side_chat(Version.t()) :: Version.t()
  def side_chat(%Version{} = version) do
    narrowed = Ontic.Evals.ToolSet.narrow(version)
    narrowed = %{narrowed | tools: narrowed.tools -- ["sources.read"]}

    if version.harness == :claude,
      do: %{narrowed | builtin_tools: false},
      else: %{narrowed | builtin_tools: true, permission: :ask}
  end

  @doc "The calling session as `Ontic.Workers` takes who asks, with its project for a ticket whose board no project holds."
  @spec caller(t()) :: Ontic.Workers.caller()
  def caller(%__MODULE__{} = ctx) do
    %{
      actor: ctx.actor,
      agent_id: ctx.agent.id,
      session_id: ctx.session.id,
      project: ctx.session.project_id && Repo.get(Ontic.Projects.Project, ctx.session.project_id)
    }
  end

  @doc """
  Project-aware reads only, of a call or of a session. Remote calls and unrelated tools keep the
  profile scope.
  """
  def read_scope(%Session{} = session) do
    domain = Domains.reads(session)

    case Domains.shared_project_id(domain, session.project_id) do
      nil -> {:agent, domain}
      id -> {:agent, domain, id}
    end
  end

  def read_scope(%__MODULE__{scope: {:agent, :work}, shared_project_id: id}) when is_binary(id),
    do: {:agent, :work, id}

  def read_scope(ctx), do: ctx.scope

  def session_project(ctx) do
    case Ontic.Projects.get(ctx.session.project_id, as: read_scope(ctx)) do
      nil -> {:error, "This session cannot access that project."}
      project -> {:ok, project}
    end
  end

  @doc """
  `params` of a start on the linked machine `peer`, with the account the calling session
  runs on, unless they name a profile there or `peer` may not see that login.
  """
  @spec with_account(map(), t(), map()) :: map()
  def with_account(%{"profile" => _named} = params, _ctx, _peer), do: params

  def with_account(params, %__MODULE__{session: session}, peer) do
    case Ontic.Logins.key_for({session.harness, session.profile}, peer) do
      nil -> params
      key -> Map.put(params, "account", key)
    end
  end

  @doc """
  Whether the call may read a thing of `domain` in the project `project_id`. A call from work reads
  nothing personal, but for the personal project that its session works in.
  """
  @spec sees?(t(), :work | :personal | nil, String.t() | nil) :: boolean()
  def sees?(%__MODULE__{} = ctx, domain, project_id) do
    not work?(ctx) or domain != :personal or
      (project_id != nil and project_id == ctx.shared_project_id)
  end

  @doc """
  Those of `agents` that the call may read. A call from work leaves out each agent that is personal
  by its project, the project it leads or its login (`Ontic.ThreadGroups.agent_domains/1`). Ontic's
  own agents with no project, the chief of staff and the Operator, serve both domains and stay.
  """
  @spec visible_agents(t(), [Agent.t()]) :: [Agent.t()]
  def visible_agents(ctx, agents) do
    if work?(ctx) do
      domains = ThreadGroups.agent_domains(for agent <- agents, do: agent.id)

      for agent <- agents,
          own_agent?(agent) or sees?(ctx, domains[agent.id], agent.project_id),
          do: agent
    else
      agents
    end
  end

  defp own_agent?(agent),
    do: agent.project_id == nil and agent.slug in OnticWeb.DomainFocus.own_agents()

  @doc "Whether the call reads the work domain only."
  @spec work?(t()) :: boolean()
  def work?(%__MODULE__{scope: scope}), do: scope == {:agent, :work}
end
