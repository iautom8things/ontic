defmodule Ontic.Runtime.Recovery.Report do
  @moduledoc """
  Whether the agents that worked before a restart work again
  (ontic.runtime.session.req.recovery_report).

  `Ontic.Runtime.Recovery` names the chat and worker sessions a restart cut
  (`begin/1`) and why one could not go on (`stopped/2`). `status/0` follows
  each to the session that carries it on, in place or in a new row, and
  GET /ops/recovery gives the counts to the updater, which waits for them.

  `watch/0` runs once per boot. A session whose harness ended again before it
  finished a turn gets one fresh session with the handoff. Then the record keeps
  the sessions that stand still (`left/0`), and Home draws a row for each one that has not
  gone on since (`Ontic.Attention`). Before that the owner hears once of a restart storm
  (`tell_storm/1`). A second restart in between keeps what was not looked at yet.

  The record is a file in Ontic's state folder, so it needs no migration and an
  older build runs beside it.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Attention, Ledger, Pending, Repo, Runtime, Stamp}
  alias Ontic.Agents.Presence
  alias Ontic.Holds.Notify
  alias Ontic.Ops.Health
  alias Ontic.Runtime.{Inbox, Recovery}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.Starter

  @file_name "recovery.json"
  @settle_ms 15_000
  @limit_ms 120_000
  @poll_ms 1_000
  @most_left 50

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
      "stopped" => Map.take(old["stopped"], untold ++ old["left"]),
      "left" => old["left"],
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

  @doc """
  The sessions that stood still after a restart. One can have gone on since, in its own row or
  in a newer one, so who shows them looks at the sessions as they are now.
  """
  @spec left() :: [String.t()]
  def left, do: read()["left"]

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

  @doc "Follows the agents until each works or stopped, then keeps the stopped ones for Home."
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

  @doc "Keeps which agents stand still, so that Home shows them until they go on."
  @spec tell() :: :ok
  def tell do
    record = read()
    stopped = for {_row, :stopped, last} <- states(record), do: last
    left = Enum.take(Enum.uniq(Enum.map(stopped, & &1.id) ++ record["left"]), @most_left)
    write(%{read() | "told" => true, "left" => left})
    settle_reports()

    for %{end_reason: :error} = session <- Enum.take(stopped, @most_left),
        do: tell_starter(session)

    Attention.broadcast()
  end

  # Ontic could not start it, and the agent that started it can. Home shows the owner's own ones.
  defp tell_starter(session) do
    with false <- MapSet.member?(told([session]), session.id),
         "" <> starter <- Starter.session_of(session),
         do:
           Notify.deliver_or_enqueue(
             starter,
             stands_still(session),
             "recovery",
             told_id(session)
           )
  end

  # copy: agent
  defp stands_still(%Session{kind: :worker, ticket_ref: ref} = session) do
    "The worker #{ref}, which you started, did not go on after Ontic started again. " <>
      "#{why(session.id)} Start it again with `workers_start` if its work is still needed."
  end

  defp stands_still(session) do
    "The thread #{session.thread_id}, which you started, did not go on after Ontic started again. " <>
      "#{why(session.id)} Write in it with `messages_send` if its work is still needed."
  end

  # With its end, since one that goes on and stops again after a later restart is news.
  defp told_id(%Session{id: id, ended_at: nil}), do: "stands-still-" <> id

  defp told_id(%Session{id: id, ended_at: at}),
    do: "stands-still-#{id}-#{DateTime.to_unix(at, :microsecond)}"

  @doc "The ids of those `sessions` whose last end the agent that started them was told of."
  @spec told([Session.t()]) :: MapSet.t(String.t())
  def told([]), do: MapSet.new()

  def told(sessions) do
    asked = Map.new(sessions, &{told_id(&1), &1.id})

    from(r in Inbox.Row, where: r.message_id in ^Map.keys(asked), select: r.message_id)
    |> Repo.all()
    |> MapSet.new(&asked[&1])
  end

  # An older Ontic opened one report per restart, which nothing took away again.
  defp settle_reports do
    open = Repo.all(from i in Pending.Item, where: i.kind == :report and i.status == :open)

    for %{refs: %{"stopped_sessions" => _ids}} = item <- open,
        do: Pending.settle({:system, :runtime}, item.id, "Home shows each agent by itself.")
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
    empty = %{"at" => nil, "worked" => [], "stopped" => %{}, "left" => [], "told" => true}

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
