defmodule Ontic.Backfill.Extractor do
  @moduledoc """
  How a chunk job drives an extractor session. Every extractor session
  starts through `Ontic.Runtime.start_session/2` from the Backfill extractor
  definition (its built-in tools off) with kind extractor, the one launch
  path (ontic.decision.one_launch_path). The session runs for the chunk's
  project, not the definition's, on the runtime
  `Ontic.Backfill.extractor_runtime/1` picks for that project: the
  definition's the work profile for a work project, the project's default
  runtime, a personal profile, for a personal one. The launch still asks
  the domain rule (ontic.domains.req.allowed), so a personal project's
  chunk never reaches Claude work, and the archive tools read that
  project's archive. The job links the session to its chunk before the first prompt,
  so the session's candidate writes land in that chunk.

  `run/3` sends one prompt as a system message and waits for the turn to
  end: `:ok` when it ends, `{:quota, reset_at}` when the turn ends on a
  quota, `{:error, reason}` for any other end, and `{:error, :timeout}`
  past `turn_timeout/0`, when the session is ended. `close/1` ends the
  session as finished once the job is done with it.

  This module is the default implementation of its own behaviour; a test
  swaps it through `config :ontic, Ontic.Backfill, extractor: module`.
  """
  alias Ontic.{Repo, Runtime}
  alias Ontic.Agents.Agent
  alias Ontic.Backfill.Chunk
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session

  @callback start(Agent.t() | nil, Chunk.t()) :: {:ok, String.t()} | {:error, term()}
  @callback run(String.t(), String.t(), keyword()) ::
              :ok | {:quota, DateTime.t() | nil} | {:error, term()}
  @callback close(String.t()) :: :ok

  @behaviour __MODULE__

  @turn_timeout to_timeout(minute: 60)

  @doc """
  The longest a chunk job waits for one extractor turn: 60 minutes, the
  session's own hang limit while a tool call is open. Oban's Lifeline, the
  backstop behind Recovery's requeue at boot, rescues a chunk job only
  after a longer time (ontic.backfill.interrupted_chunk_runs_once).
  """
  @spec turn_timeout() :: pos_integer()
  def turn_timeout, do: @turn_timeout

  @doc "The configured implementation."
  @spec impl() :: module()
  def impl,
    do: Keyword.get(Ontic.Env.get(Ontic.Backfill, []), :extractor, __MODULE__)

  @impl Ontic.Backfill.Extractor
  def start(nil, _chunk), do: {:error, :no_extractor}

  def start(%Agent{} = agent, %Chunk{project_id: project_id}) do
    case Ontic.Backfill.extractor_runtime(Repo.get!(Project, project_id)) do
      nil ->
        {:error, :no_extractor}

      runtime ->
        Runtime.start_session(%{agent | project_id: project_id},
          kind: :extractor,
          harness: runtime.harness,
          model: runtime.model,
          profile: runtime.profile
        )
    end
  end

  @impl Ontic.Backfill.Extractor
  def run(session_id, prompt, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @turn_timeout)
    topic = Runtime.topic(session_id)
    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

    try do
      case Runtime.send_system(session_id, prompt, "backfill extractor") do
        :ok -> await(session_id, System.monotonic_time(:millisecond) + timeout, false)
        {:error, :not_live} -> ended(session_id)
      end
    after
      Phoenix.PubSub.unsubscribe(Ontic.PubSub, topic)
    end
  end

  @impl Ontic.Backfill.Extractor
  def close(session_id) do
    _ = Runtime.close(session_id)
    :ok
  end

  # The turn starts (running), then ends (idle) or ends the session.
  defp await(id, deadline, started?) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:session, ^id, {:status, status}} when status in [:running, :waiting] ->
        await(id, deadline, true)

      {:session, ^id, {:status, :idle}} when started? ->
        :ok

      {:session, ^id, {:status, :ended}} ->
        ended(id)
    after
      left ->
        _ = Runtime.end_session(id)
        {:error, :timeout}
    end
  end

  defp ended(id) do
    case Repo.get(Session, id) do
      %Session{end_reason: :quota, reset_at: reset_at} -> {:quota, reset_at}
      %Session{end_reason: :finished} -> :ok
      %Session{end_reason: reason} -> {:error, reason}
      nil -> {:error, :gone}
    end
  end
end
