defmodule Ontic.Runtime.Records do
  @moduledoc """
  Writes the session records (ontic.runtime.session.req.session_records):
  the `sessions` row from launch, a write per status change, `ended_at`
  and the end reason at the end, a `turns` row per turn with its seq, who
  started it (another machine's agent by machine and name), its times, stop reason, usage and
  what each tool did in counts, and the session's usage as the sum of its turns'. How full the
  context is and its newest compactions are on the session's row (`Ontic.Sessions.Fill`). `turn_tools` keeps the names of the tools in
  flight for the handoff.

  Records hold ids, times, status, usage and the pointer to the harness
  session, never prompt, reply, thinking or tool text.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [json_sums: 4]

  require Logger

  alias Ontic.Agents.Presence
  alias Ontic.Compat.LegacyOwner
  alias Ontic.Harness.Claude
  alias Ontic.Repo
  alias Ontic.Repo.Dialect
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.{Asks, Launch, SessionTmp}
  alias Ontic.Runtime.Recovery.Background
  alias Ontic.Sessions.{Fill, Session, Turn}
  alias Ontic.Tools.Tokens
  alias Ontic.Usage.Entries

  # As many characters as a turn's error keeps.
  @stop_detail 500
  @plan_steps 100
  @plan_step 300

  @doc "Locks a live session and its open chat thread until the request or watch commits."
  def lock_live_session(id) do
    case Repo.one(from s in Session, where: s.id == ^id and s.status != :ended, lock: "FOR SHARE") do
      %Session{kind: :chat, thread_id: thread_id} = session when is_binary(thread_id) ->
        if Repo.one(
             from t in Ontic.Threads.Thread,
               where: t.id == ^thread_id and is_nil(t.archived_at),
               select: t.id,
               lock: "FOR SHARE"
           ),
           do: session

      session ->
        session
    end
  end

  @doc "Inserts a session row at launch, status starting."
  @spec create!(map()) :: Session.t()
  def create!(attrs) do
    {:ok, session} =
      Repo.transaction(fn ->
        struct!(Session, Map.merge(%{status: :starting, last_seq: 0}, attrs))
        |> Map.update!(:end_reason, &LegacyOwner.end_reason/1)
        |> Repo.insert!()
        |> Ontic.Settings.pin!()
      end)

    session
  end

  @doc """
  Applies one record effect of `Ontic.Runtime.Session.Core` to
  `session`'s rows. Only `{:last_seq, n}` writes `last_seq`: the core
  saves it ahead of the seqs it broadcasts.
  """
  @spec apply!(Session.t(), Ontic.Runtime.Session.Core.record()) :: :ok | :already_ended
  def apply!(%Session{kind: :chat} = session, {:status, :ended, %{end_reason: :finished} = attrs}) do
    finish_chat(session.id, fn -> write_status(session.id, :ended, attrs) end)
  end

  def apply!(session, {:status, status, attrs}) do
    write_status(session.id, status, attrs)
  end

  def apply!(session, {:turn_started, turn}) do
    Repo.insert!(
      %Turn{
        session_id: session.id,
        project_id: session.project_id,
        seq: turn.seq,
        by: LegacyOwner.sender(turn.by),
        sender_session_id: Map.get(turn, :sender_session_id),
        sender_instance: Map.get(turn, :sender_instance),
        sender_name: Map.get(turn, :sender_name),
        via: Map.get(turn, :via),
        started_at: turn.started_at
      },
      on_conflict: :nothing,
      conflict_target: [:session_id, :seq]
    )

    :ok
  end

  def apply!(session, {:turn_ended, turn}) do
    usage = if turn.usage == %{}, do: cut_usage(session.id, turn.seq), else: turn.usage

    ended = [
      ended_at: turn.ended_at,
      stop_reason: turn.stop_reason,
      stop_detail: stop_detail(turn),
      plan: plan(turn),
      usage: usage,
      usage_counted: "live",
      tools: Map.get(turn, :tools),
      updated_at: DateTime.utc_now()
    ]

    open =
      from t in Turn,
        where: t.session_id == ^session.id and t.seq == ^turn.seq and is_nil(t.ended_at)

    # The turn and its part of `usage_entries` are written together or not at all.
    {:ok, count} =
      Repo.transaction(fn ->
        {count, _} = Repo.update_all(open, set: ended)
        if count == 1, do: count_usage!(session.id, usage, turn.ended_at)
        count
      end)

    if count == 1 do
      :ok = Ontic.Agents.stir(session)
      :ok = Ontic.Fleet.Copies.changed()
      sum_usage!(session.id, turn[:fill])
    else
      :ok
    end
  end

  # A session that nobody used has no conversation to go on with.
  def apply!(session, {:pointer, nil}),
    do: update!(session.id, harness_session_id: nil, pointer: nil)

  def apply!(session, {:pointer, info}) do
    pointer =
      %{
        "harness" => to_string(session.harness),
        "home" => Map.get(info, :home),
        "id" => info.harness_session_id,
        "store" => Map.get(info, :store)
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    update!(
      session.id,
      [
        harness_session_id: info.harness_session_id,
        pointer: pointer
      ] ++
        if(v = Map.get(info, :version), do: [binary_version: v], else: []) ++
        if(is_boolean(info[:plan_tool]), do: [plan_tool: info.plan_tool], else: []) ++
        case Map.get(info, :mcp) do
          %{foreign: foreign} when is_list(foreign) -> [foreign_servers: foreign]
          _ -> []
        end
    )
  end

  def apply!(session, {:tools, %{turn_seq: seq, tools: tools}}) do
    now = DateTime.utc_now()
    tools = Dialect.stored_list(tools)

    Repo.insert_all(
      "turn_tools",
      [
        %{
          id: Dialect.stored_id(Ecto.UUID.generate(version: 7)),
          session_id: Dialect.stored_id(session.id),
          turn_seq: seq,
          tools: tools,
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: [set: [turn_seq: seq, tools: tools, updated_at: now]],
      conflict_target: [:session_id]
    )

    :ok
  end

  def apply!(session, {:last_seq, last_seq}), do: update!(session.id, last_seq: last_seq)
  def apply!(session, {:mode, mode}), do: update!(session.id, mode: mode)
  def apply!(session, {:fill, fill}), do: update!(session.id, fill: fill)

  # Its transcript names the compaction, so the next read of that one finds it.
  def apply!(session, {:compacted, %{fill: fill, row: nil}}),
    do: update!(session.id, fill: fill, compactions_backfilled_at: nil)

  def apply!(session, {:compacted, %{fill: fill, row: row}}) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        {rows, total} =
          Repo.one!(
            from s in Session,
              where: s.id == ^session.id,
              select: {s.compactions, s.compactions_total},
              lock: "FOR UPDATE"
          )

        {rows, total} = Fill.add(rows, total, row)
        update!(session.id, fill: fill, compactions: rows, compactions_total: total)
      end)

    :ok
  end

  # A helper keeps one row, so each turn before the switch keeps what the row said of it.
  def apply!(session, {:runs, runs}) do
    {:ok, result} =
      Repo.transaction(fn ->
        row = Repo.one!(from s in Session, where: s.id == ^session.id, lock: "FOR UPDATE")
        ran = Map.take(row, [:model, :effort, :access_program])

        if ran != runs do
          Repo.update_all(
            from(t in Turn, where: t.session_id == ^row.id and is_nil(t.ran)),
            set: [ran: ran, updated_at: DateTime.utc_now()]
          )
        end

        update!(row.id, Map.to_list(runs))
      end)

    result
  end

  # What its transcript says, read after the session began. It waits for the lock as each live
  # compaction does, so none of them takes the place of another.
  def apply!(session, {:compactions_read, rows}) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        kept =
          Repo.one!(
            from s in Session,
              where: s.id == ^session.id,
              select: s.compactions,
              lock: "FOR UPDATE"
          )

        merge_compactions!(session, kept, rows)
      end)

    :ok
  end

  def apply!(session, {:foreign_servers, foreign}),
    do: update!(session.id, foreign_servers: foreign)

  @doc """
  The compactions `rows` of its whole transcript on the row of an ended session. `:live` for one
  that runs, whose own process writes them.
  """
  @spec compactions_read(String.t(), [map()]) :: :ok | :live
  def compactions_read(id, rows) do
    {:ok, result} =
      Repo.transaction(fn ->
        case Repo.one(from s in Session, where: s.id == ^id, lock: "FOR UPDATE") do
          %{status: :ended, compactions_backfilled_at: nil} = session ->
            merge_compactions!(session, session.compactions, rows)

          %{status: :ended} ->
            :ok

          _live ->
            :live
        end
      end)

    result
  end

  defp merge_compactions!(session, kept, rows) do
    {rows, total} = Fill.merge(kept, rows, twins: session.harness == :codex)

    update!(session.id,
      compactions: rows,
      compactions_total: total,
      compactions_backfilled_at: DateTime.utc_now()
    )
  end

  # Screened first, then cut, so no cut leaves half a secret the scan cannot see.
  defp stop_detail(%{stop_detail: text}) when is_binary(text) do
    if text = redacted(text), do: String.slice(text, 0, @stop_detail)
  end

  defp stop_detail(_turn), do: nil

  # One scan for the whole list, a line for each step, since a scan can start a program and
  # the session waits for it. When the lines come back as another number than the steps, as
  # after a secret that ran over two of them, no line is sure to be its step's.
  defp plan(%{plan: [_ | _] = steps}) do
    steps = Enum.take(steps, @plan_steps)
    text = Enum.map_join(steps, "\n", &String.replace(&1.content, ~r/[\r\n]+/, " "))

    with text when is_binary(text) <- redacted(text),
         lines = String.split(text, "\n"),
         true <- length(lines) == length(steps) do
      Enum.zip_with(steps, lines, fn step, line ->
        %{
          "content" => String.slice(line, 0, @plan_step),
          "status" => to_string(step.status)
        }
      end)
    else
      _not_kept -> nil
    end
  end

  defp plan(_turn), do: nil

  # Words it could not scan are not kept.
  defp redacted(text) do
    # Postgres takes no null byte.
    text = String.replace(text, <<0>>, "")

    case Ontic.Secrets.screen(text) do
      :clean -> text
      {:found, findings} -> Ontic.Secrets.redact(text, findings)
      {:error, _reason} -> nil
    end
  end

  @doc "The tools in flight in `session_id`'s last turn, as its last events showed them."
  @spec tools_in_flight(String.t()) :: %{turn_seq: pos_integer(), tools: [String.t()]} | nil
  def tools_in_flight(session_id) do
    Repo.one(
      from t in "turn_tools",
        where: t.session_id == type(^session_id, Ecto.UUID),
        select: %{turn_seq: t.turn_seq, tools: type(t.tools, {:array, :string})}
    )
  end

  @doc """
  Ends a session row that has no process: its open turn stops with the
  reason, the row gets status ended, the reason and `ended_at`, its
  thread is announced on the threads topic once the row reads ended
  (`Ontic.Agents.Presence.announce/1`), and the Claude MCP config file
  the session may have left in its cwd is deleted. Recovery, a harness
  switch, a stop from /workers and a failed launch use it. Its temporary folder goes too
  (`Ontic.Runtime.SessionTmp`).
  """
  @spec end_row!(Session.t(), atom() | String.t(), DateTime.t()) :: :ok
  def end_row!(%Session{kind: :helper} = session, :crashed, now) do
    # The watcher may have read this helper before its parent settled it.
    {:ok, ended} =
      Repo.transaction(fn ->
        if row =
             Repo.one(
               from s in Session,
                 where: s.id == ^session.id and s.status != :ended,
                 lock: "FOR UPDATE"
             ) do
          record_end!(row, :crashed, now)
          row
        end
      end)

    if ended, do: after_end(ended), else: :ok
  end

  def end_row!(%Session{kind: :chat} = session, :finished, now) do
    finish_chat(session.id, fn ->
      with :ok <- write_status(session.id, :ended, %{end_reason: :finished, ended_at: now}) do
        end_open_turn!(session, "finished", now)
      end
    end)

    Rows.close(session.id)
    after_end(session)
  end

  def end_row!(session, reason, now) do
    record_end!(session, reason, now)
    after_end(session)
  end

  # A delayed shutdown may never reach process cleanup before the next boot.
  defp finish_chat(id, write) do
    {:ok, result} =
      Repo.transaction(fn ->
        # The end write locks the session before settlement locks its holds and items.
        result = write.()
        if result == :ok, do: Asks.settle([id])
        Tokens.revoke(id)
        result
      end)

    result
  end

  defp record_end!(session, reason, now) do
    reason = LegacyOwner.end_reason(reason)
    end_open_turn!(session, to_string(reason), now)
    update!(session.id, status: :ended, end_reason: reason, ended_at: now)
  end

  defp after_end(session) do
    Asks.withdraw_messages(session.id)
    Presence.announce(session)
    Launch.delete_mcp_config(session)
    SessionTmp.delete(session.id)
    Background.keep(session.id, [])
  end

  @doc """
  Stops the open turn of `session`, if any, with `stop_reason`. What a cut
  Claude turn used is read back from its transcript.
  """
  @spec end_open_turn!(Session.t(), String.t(), DateTime.t()) :: :ok
  def end_open_turn!(session, stop_reason, now) do
    open = open_turn(session.id)
    usage = if open, do: cut_usage(session.id, open.seq), else: %{}
    still_open = from t in Turn, where: t.session_id == ^session.id and is_nil(t.ended_at)

    ended = [
      ended_at: now,
      stop_reason: stop_reason,
      usage_counted: "live",
      updated_at: DateTime.utc_now()
    ]

    {:ok, :ok} =
      Repo.transaction(fn ->
        {cut, _} =
          if usage == %{},
            do: {0, nil},
            else:
              Repo.update_all(from(t in still_open, where: t.id == ^open.id),
                set: [usage: usage] ++ ended
              )

        Repo.update_all(still_open, set: ended)

        if cut == 1 do
          count_usage!(session.id, usage, now)
          sum_usage!(session.id)
        else
          :ok
        end
      end)

    Ontic.Fleet.Copies.changed()
  end

  defp count_usage!(_id, usage, _at) when usage == %{}, do: :ok
  defp count_usage!(id, usage, at), do: Entries.add!(Repo.get!(Session, id), usage, at)

  # Claude gives a turn's usage with its result alone, so a turn that a restart or a
  # crash cut has none. Its transcript holds each call's. The row is read again, since
  # the caller's can be from before Claude named its conversation. A transcript that
  # cannot be read must never keep a turn open.
  defp cut_usage(session_id, seq) do
    row =
      Repo.one(
        from s in Session,
          join: t in Turn,
          on: t.session_id == s.id and t.seq == ^seq,
          where: s.id == ^session_id and s.harness == :claude and not is_nil(s.pointer),
          select: {s, t.started_at}
      )

    with {session, %DateTime{} = from} <- row,
         do: Claude.cut_usage(session, from),
         else: (_ -> %{})
  rescue
    error in [File.Error, ArgumentError, MatchError, FunctionClauseError] ->
      Logger.warning("no usage read for a cut turn: #{Exception.message(error)}")
      %{}
  end

  @doc "The open turn of `session_id`, if any."
  @spec open_turn(String.t()) :: Turn.t() | nil
  def open_turn(session_id) do
    Repo.one(
      from t in Turn,
        where: t.session_id == ^session_id and is_nil(t.ended_at),
        order_by: [desc: t.seq],
        limit: 1
    )
  end

  @doc "The newest turn of `session_id`, if any."
  @spec last_turn(String.t()) :: Turn.t() | nil
  def last_turn(session_id) do
    Repo.one(
      from t in Turn, where: t.session_id == ^session_id, order_by: [desc: t.seq], limit: 1
    )
  end

  # The session's usage is its turns' usage added key by key, numbers
  # only, summed in the one statement that writes it, so a turn's end
  # never loads the session's turns.
  # How full the context is goes with it, in the same write.
  defp sum_usage!(id, fill \\ nil) do
    {1, _} =
      Repo.update_all(
        from(s in Session,
          where: s.id == ^id,
          update: [
            set: [
              usage: json_sums("t.usage", "turns t", "t.session_id = ?", [s.id]),
              updated_at: ^DateTime.utc_now()
            ]
          ]
        ),
        set: if(fill, do: [fill: fill], else: [])
      )

    :ok
  end

  defp write_status(id, status, attrs) do
    fields =
      attrs
      |> Map.take([:end_reason, :ended_at, :reset_at])
      |> Map.to_list()
      |> Keyword.replace_lazy(:end_reason, &LegacyOwner.end_reason/1)

    live = from s in Session, where: s.id == ^id and s.status != :ended

    case Repo.update_all(live, set: [status: status, updated_at: DateTime.utc_now()] ++ fields) do
      {1, _} -> :ok
      {0, _} -> :already_ended
    end
  end

  defp update!(id, fields) do
    fields = Keyword.replace_lazy(fields, :end_reason, &LegacyOwner.end_reason/1)

    {1, _} =
      Repo.update_all(from(s in Session, where: s.id == ^id),
        set: Keyword.put(fields, :updated_at, DateTime.utc_now())
      )

    :ok
  end
end
