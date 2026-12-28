defmodule Ontic.ToolsHelpers do
  @moduledoc """
  Helpers for the agent tool tests: seeded definitions, session records with
  turns, bearers issued the way C1 will issue them, and calls over `/mcp` on
  the agent endpoint. It also stands in for secret-scan with a clean verdict,
  so a tool test's writes carry no screening flag unless it asks for one.
  """
  @behaviour Ontic.Secrets

  import Phoenix.ConnTest, except: [build_conn: 0]
  import OnticWeb.ConnCase, only: [build_conn: 0]
  import Plug.Conn

  alias Ontic.{Agents, Ontology, Projects, Repo}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Tools.{Context, Tokens}

  @endpoint OnticWeb.AgentEndpoint

  @impl Ontic.Secrets
  def screen(_text, _opts), do: :clean

  @doc "Setup: ensures Ontic.Secrets answers clean for the calling test."
  def clean_secrets(_context) do
    if Ontic.Env.get(Ontic.Secrets, [])[:impl] != Ontic.Secrets.Clean do
      use_secrets(impl: __MODULE__)
    end

    :ok
  end

  @doc "Every secret screen is cut short twice (`Ontic.UnfinishedSecrets`) until the test ends."
  def unfinished_secrets, do: use_secrets(impl: Ontic.UnfinishedSecrets)

  @doc "Puts an `Ontic.Secrets` config for the calling test until it ends."
  def use_secrets(config, cli \\ nil) do
    Ontic.TestEnv.put(Ontic.Secrets, config)
    if cli, do: Ontic.TestEnv.put(Ontic.Secrets.CLI, cli)
    :ok
  end

  @doc "Puts a process-scoped `:ontic` config override until the test ends."
  def put_env(key, value) do
    Ontic.TestEnv.put(key, value)
  end

  @doc "Runs the seeds and returns the seeded agents and the triage project."
  def seed! do
    Ontology.Seeds.run!()

    %{
      chief: Agents.get("chief-of-staff"),
      pm: Agents.get("triage-pm"),
      worker: Agents.get("worker"),
      extractor: Agents.get("backfill-extractor"),
      triage: Projects.get_by_slug("triage", as: :owner)
    }
  end

  @doc """
  A personal project beside the seeded work project, with a slug and a name of its own:
  a test keeps both until it ends, and two that wait for each other's deadlock.
  """
  def env_project! do
    n = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Agent environment #{n}",
        slug: "agent-env-#{n}",
        domain: :personal
      })

    project
  end

  @doc """
  A session record of `agent` at its current version, on the version's
  harness and profile unless `attrs` says otherwise, with turns 1 to
  `:turn` (default 1).
  """
  def session!(agent, attrs \\ %{}) do
    agent = Agents.get(agent.id)
    version = Agents.current_version(agent)
    {turn, attrs} = Map.pop(Map.new(attrs), :turn, 1)

    session =
      Repo.insert!(
        struct!(
          Session,
          Map.merge(
            %{
              agent_id: agent.id,
              agent_version_id: version.id,
              kind: :chat,
              harness: version.harness,
              model: version.model,
              profile: version.profile,
              domain: Ontic.Domains.domain_of({version.harness, version.profile}),
              project_id: agent.project_id,
              status: :running,
              started_at: DateTime.utc_now()
            },
            attrs
          )
        )
      )

    for seq <- 1..turn//1, do: turn!(session, seq)
    session
  end

  @doc "Turn `seq` of `session`."
  def turn!(session, seq) do
    Repo.insert!(%Turn{
      session_id: session.id,
      seq: seq,
      by: :owner,
      started_at: DateTime.utc_now(),
      project_id: session.project_id
    })
  end

  @doc "A bearer for `session`, issued as C1 will issue it."
  def bearer!(session) do
    {:ok, token} = Tokens.issue(session.id)
    token
  end

  @doc "The call context of `session` at `now`."
  def ctx(session, now \\ DateTime.utc_now()), do: Context.for_session(Repo.reload!(session), now)

  @doc """
  A message from `session` that waits for the owner because it crosses domains, as
  a build from before Ontic.Domains.Crossing left it. `to` is its address.
  """
  def held_message!(session, to, text, opts \\ []) do
    from = Ontic.Messages.session_domain(session)
    target = opts[:target]

    info = %{
      to: to,
      message_id: opts[:message_id],
      sender: opts[:sender] || Agents.get(session.agent_id).name,
      sender_domain: from,
      target: opts[:name] || to,
      owner_target: opts[:owner_name] || opts[:name] || to,
      target_domain: if(from == :work, do: :personal, else: :work),
      digest: opts[:digest],
      target_session_id: target && target.id,
      target_agent_id: target && target.agent_id
    }

    {:ok, hold} =
      Ontic.Holds.open_cross_domain(session, info, text, opts[:via] || "messages.send")

    hold
  end

  @doc "POSTs one JSON-RPC message to /mcp on the agent endpoint and returns the conn."
  def mcp(bearer, method, params \\ %{}, id \\ 1) do
    body = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
    post_mcp(build_conn(), bearer, body)
  end

  @doc "POSTs a raw body to /mcp with `bearer`, or none when nil."
  def post_mcp(conn, bearer, body) do
    conn = if bearer, do: put_req_header(conn, "authorization", "Bearer " <> bearer), else: conn

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> dispatch(@endpoint, :post, "/mcp", Jason.encode!(body))
  end

  @doc """
  Calls a tool over /mcp. Returns `{:ok, result}` with the decoded result,
  `{:tool_error, text}` for a result with isError, or `{:rpc_error, error}`.
  """
  def call_tool(bearer, name, args \\ %{}) do
    conn = mcp(bearer, "tools/call", %{"name" => name, "arguments" => args})

    case json_response(conn, 200) do
      %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} ->
        {:ok, Jason.decode!(text)}

      %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} ->
        {:tool_error, text}

      %{"error" => error} ->
        {:rpc_error, error}
    end
  end

  @doc """
  The tools `tools/list` answers for `bearer`, by their dotted names: the
  listed `ontology_search` reads `ontology.search`, as grants name it.
  """
  def tool_names(bearer) do
    dotted = Map.new(Ontic.Tools.all(), &{Ontic.Tools.wire_name(&1.name), &1.name})
    %{"result" => %{"tools" => tools}} = bearer |> mcp("tools/list") |> json_response(200)
    Enum.map(tools, &Map.get(dotted, &1["name"], &1["name"]))
  end

  @doc "Counts the rows of a table."
  def count(table), do: Repo.aggregate(table, :count)
end
