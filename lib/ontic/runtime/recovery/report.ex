defmodule Ontic.Runtime.Recovery.Report do
  @moduledoc """
  Whether the agents that worked before a restart work again
  (ontic.runtime.session.req.recovery_report).

  `Ontic.Runtime.Recovery` names the chat and worker sessions a restart cut
  (`begin/1`) and why one could not go on (`stopped/2`). `status/0` follows
  each to the session that carries it on, in place or in a new row, and
  GET /ops/recovery gives the counts to the updater, which waits for them.

  `watch/0` runs once per boot. A session whose harness ended again before it
  finished a turn gets one fresh session with the handoff. Then the owner hears
  once how many agents stopped. Before that they hear once of a restart storm
  (`tell_storm/1`). A second restart in between keeps what the owner was not told yet.

  The record is a file in Ontic's state folder, so it needs no migration and an
  older build runs beside it.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Ledger, Pending, Repo, Runtime, Stamp, Threads}
  alias Ontic.Agents.Presence
  alias Ontic.Ops.Health
  alias Ontic.Runtime.Recovery
  alias Ontic.Sessions.{Session, Turn}

  @file_name "recovery.json"
  @settle_ms 15_000
  @limit_ms 120_000
  @poll_ms 1_000

  @type status :: %{
          worked: non_neg_integer(),
          going: non_neg_integer(),
          waiting: non_neg_integer(),
          stopped: non_neg_integer()
        }

  @doc false
  def child_spec(_arg),
    do: %{id: __MODULE__, start: {Task, :start_link, [&watch/0]}, restart: :temporary}

  @doc "Starts this boot's record with the sessions the restart cut."
  @spec begin([Session.t()]) :: :ok
  def begin(rows) do
    old = read()
    untold = if old["told"] == false, do: Map.keys(old["stopped"]), else: []

    write(%{
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "worked" => Enum.uniq(Enum.map(rows, & &1.id) ++ untold),
      "stopped" => Map.take(old["stopped"], untold),
      "told" => false
    })
  end

  @doc "Keeps why session `id` could not go on."
  @spec stopped(String.t(), term()) :: :ok
  def stopped(id, reason) do
    record = read()
    write(put_in(record, ["stopped", id], words(reason)))
  end

  @doc "Why session `id` did not go on after the last restart, in words, or nil."
  @spec why(String.t()) :: String.t() | nil
  def why(id), do: read()["stopped"][id]

  @doc "How many of the agents that worked before the restart work again."
  @spec status() :: status()
  def status do
    states = Enum.map(states(read()), &elem(&1, 1))
    count = fn state -> Enum.count(states, &(&1 == state)) end

    %{
      worked: length(states),
      going: count.(:going),
      waiting: count.(:waiting),
      stopped: count.(:stopped)
    }
  end

  @doc "Follows the agents until each works or stopped, then tells the owner about the stopped ones."
  @spec watch(keyword()) :: :ok
  def watch(opts \\ []) do
    settle = Keyword.get(opts, :settle_ms, @settle_ms)
    wait_ready()
    tell_storm()
    started = now_ms()
    follow(started + settle, started + Keyword.get(opts, :limit_ms, @limit_ms), MapSet.new())
    tell()
  end

  defp wait_ready do
    unless Recovery.ready?() do
      Process.sleep(@poll_ms)
      wait_ready()
    end
  end

  # One fresh start per thread and boot, so a harness that always fails is not
  # started in a loop.
  defp follow(settled, limit, retried) do
    states = states(read())

    again =
      for {row, :stopped, %Session{} = last} <- states,
          last.end_reason in [:crashed, :error],
          last.id != row.id or is_nil(why(row.id)),
          not MapSet.member?(retried, row.id),
          do: {row, last}

    Enum.each(again, fn {row, last} -> start_fresh(row, last) end)

    if again != [] or now_ms() < settled or
         (now_ms() < limit and Enum.any?(states, &(elem(&1, 1) == :waiting))) do
      Process.sleep(min(@poll_ms, max(settled - now_ms(), 50)))
      follow(settled, limit, MapSet.union(retried, MapSet.new(again, &elem(&1, 0).id)))
    end
  end

  defp start_fresh(row, last) do
    opts =
      [kind: last.kind, thread_id: last.thread_id, fresh: true] ++
        if(last.mode == :ask, do: [permission: :ask], else: []) ++
        if(last.kind == :worker,
          do: [
            ticket_ref: last.ticket_ref,
            worktree: last.worktree,
            harness: last.harness,
            profile: last.profile,
            model: last.model,
            effort: last.effort,
            domain: last.domain
          ],
          else: []
        )

    case Runtime.start_session(last.agent_id, opts) do
      {:ok, id} ->
        Runtime.send_system(id, Recovery.with_restarts(Recovery.continue_line()), "recovery")

      {:error, reason} ->
        stopped(row.id, reason)
    end
  end

  @doc """
  Tells the owner once that Ontic starts again and again on one build. Another report
  follows only after an hour without such a storm.
  """
  @spec tell_storm(keyword()) :: :ok
  def tell_storm(opts \\ []) do
    if starts = Health.untold_storm(opts) do
      {:ok, _} =
        Ledger.transact({:system, :runtime}, "Ontic started again and again", fn _change ->
          {:ok,
           Pending.open!({:system, :runtime}, %{
             kind: :report,
             summary:
               "Ontic started #{length(starts)} times in 10 minutes, and no update did it: " <>
                 "#{Enum.map_join(starts, ", ", &Stamp.clock/1)}.",
             refs: %{
               "about" => "restart_storm",
               "starts" => Enum.map(starts, &DateTime.to_iso8601/1)
             }
           })}
        end)

      Health.storm_told(opts)
    end

    :ok
  end

  @doc "Tells the owner once which agents stopped. Says nothing when all went on."
  @spec tell() :: :ok
  def tell do
    record = read()
    states = states(record)
    stopped = for {row, :stopped, last} <- states, do: {row, last}

    if stopped != [] and record["told"] == false do
      {:ok, _} =
        Ledger.transact({:system, :runtime}, "Agents stopped at a restart", fn _change ->
          {:ok,
           Pending.open!({:system, :runtime}, %{
             kind: :report,
             summary: summary(length(stopped), length(states), Enum.map(stopped, &name/1)),
             refs: %{"stopped_sessions" => Enum.map(stopped, fn {row, _last} -> row.id end)}
           })}
        end)
    end

    write(%{read() | "told" => true})
  end

  defp summary(stopped, worked, names) do
    more = length(names) - 3
    named = names |> Enum.take(3) |> Enum.join(", ")
    named = if more > 0, do: "#{named} and #{more} more", else: named

    "#{stopped} of #{worked} agents did not go on after Ontic restarted: #{named}."
  end

  defp name({%Session{kind: :worker, ticket_ref: ref}, _last}) when is_binary(ref), do: ref

  defp name({row, _last}) do
    thread = row.thread_id && Threads.get(row.thread_id)
    agent = Ontic.Agents.get(row.agent_id)
    (thread && thread.title) || (agent && agent.name) || "a chat"
  end

  # Each session the restart cut, what became of it, and the session that
  # carries it on.
  defp states(%{"worked" => ids} = record) do
    since = since(record)

    for row <- Repo.all(from s in Session, where: s.id in ^ids, order_by: s.inserted_at) do
      last = newest(row)
      {row, state(row, last, since, record["stopped"]), last}
    end
  end

  defp state(row, last, since, stopped) do
    cond do
      last.id == row.id and is_map_key(stopped, row.id) -> :stopped
      last.status == :ended and last.end_reason in [:error | Presence.stuck_ends()] -> :stopped
      last.status == :ended -> :going
      turn_since?(last.id, since) -> :going
      true -> :waiting
    end
  end

  defp newest(%Session{kind: :worker, ticket_ref: ref} = row) when is_binary(ref),
    do: newest(row, from(s in Session, where: s.kind == :worker and s.ticket_ref == ^ref))

  defp newest(%Session{kind: :chat, thread_id: id} = row) when is_binary(id),
    do: newest(row, from(s in Session, where: s.kind == :chat and s.thread_id == ^id))

  defp newest(%Session{kind: :chat, agent_id: id} = row) do
    query = from s in Session, where: s.kind == :chat and s.agent_id == ^id
    newest(row, from(s in query, where: is_nil(s.thread_id)))
  end

  defp newest(row), do: row

  defp newest(row, query) do
    Repo.one(from s in query, order_by: [desc: s.inserted_at], limit: 1) || row
  end

  defp turn_since?(id, since),
    do: Repo.exists?(from t in Turn, where: t.session_id == ^id and t.started_at >= ^since)

  defp since(%{"at" => at}) do
    case DateTime.from_iso8601(at || "") do
      {:ok, at, _offset} -> %{at | microsecond: {elem(at.microsecond, 0), 6}}
      _none -> DateTime.utc_now()
    end
  end

  defp words({:refused, text}) when is_binary(text), do: text
  defp words(:archived), do: "The thread is archived."
  defp words(:worktree_gone), do: "Its worktree is gone and could not be brought back."
  defp words(:folder_gone), do: "Its folder is not there any more."
  defp words(:worktree_busy), do: "Another session works in its worktree."
  defp words(:worktree_pending), do: "Its worktree is still being made."
  defp words(:worktree_failed), do: "Its worktree could not be made."

  defp words(reason),
    do: "Its harness did not start. " <> Ontic.Reason.words(reason, "The start after a restart")

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp path, do: Path.join(Ontic.Paths.state_dir(), @file_name)

  defp read do
    empty = %{"at" => nil, "worked" => [], "stopped" => %{}, "told" => true}

    with {:ok, bytes} <- File.read(path()),
         {:ok, %{"worked" => worked, "stopped" => %{}} = record} when is_list(worked) <-
           Jason.decode(bytes) do
      Map.merge(empty, record)
    else
      _none -> empty
    end
  end

  defp write(record) do
    part = path() <> ".part"

    with :ok <- File.mkdir_p(Path.dirname(part)),
         :ok <- File.write(part, Jason.encode!(record)),
         :ok <- File.chmod(part, 0o600),
         :ok <- File.rename(part, path()) do
      :ok
    else
      {:error, reason} ->
        Logger.error("Could not write the recovery record: #{inspect(reason)}")
        :ok
    end
  end
end
