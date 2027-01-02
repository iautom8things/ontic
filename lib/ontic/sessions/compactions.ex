defmodule Ontic.Sessions.Compactions do
  @moduledoc """
  The compactions of a session's conversation, as its program's own files tell them
  (ontic.runtime.session.req.compactions_backfill). `Ontic.Sessions.Fill` keeps those a session
  reports while it runs. Those from before Ontic kept any are read here, once, when somebody
  first looks at the list.
  """
  alias Ontic.Harness
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store, as: GrokStore
  alias Ontic.Harness.History.Claude, as: ClaudeHistory
  alias Ontic.Harness.History.Codex, as: CodexHistory
  alias Ontic.Runtime
  alias Ontic.Sessions.{Fill, Session}

  @tasks Ontic.Sessions.CompactionTasks
  @reads Ontic.Sessions.CompactionReads
  # The other machine waits 5 seconds for its answer.
  @look_ms 2_000

  @type row :: %{
          id: String.t(),
          at: DateTime.t(),
          trigger: :auto | :manual | nil,
          pre_tokens: non_neg_integer() | nil,
          post_tokens: non_neg_integer() | nil,
          summary?: boolean()
        }
  @type t :: %{
          count: non_neg_integer(),
          last_at: DateTime.t() | nil,
          rows: [row()],
          state: :read | :reading | :failed
        }

  ## What a page draws

  @doc "The compactions kept for `session`, the newest first, or nil without a session."
  @spec shown(map() | nil) :: t() | nil
  def shown(%{compactions: rows} = session) do
    rows = rows(rows, session.harness)
    count = session.compactions_total || length(rows)
    state = if unread?(session), do: :reading, else: :read
    %{count: count, last_at: last_at(rows), rows: rows, state: state}
  end

  def shown(_none), do: nil

  @doc """
  `kept`, rows of a session of `harness`, for another machine, which reads them with
  `decode/1`. Their count is of these alone.
  """
  @spec json([map()], atom(), :read | :reading | :failed) :: map()
  def json(kept, harness, state) do
    rows = rows(kept, harness)
    %{"count" => length(rows), "rows" => rows, "state" => state}
  end

  @doc "What another machine sent as its compactions, or nil from one that sends none."
  @spec decode(term()) :: t() | nil
  def decode(%{"count" => count} = json) when is_integer(count) and count >= 0 do
    rows =
      for %{} = row <- List.wrap(json["rows"]), one = row(row, row["summary?"] == true), do: one

    %{
      count: count,
      last_at: time(json["last_at"]) || last_at(rows),
      rows: rows,
      state: Enum.find([:reading, :failed], :read, &(to_string(&1) == json["state"]))
    }
  end

  def decode(_older), do: nil

  defp rows(kept, harness),
    do: for(row <- kept || [], one = row(row, harness != :codex), do: one)

  defp row(%{"id" => "" <> _ = id} = row, summary?) do
    with %DateTime{} = at <- time(row["at"]) do
      %{
        id: id,
        at: at,
        trigger: Enum.find([:auto, :manual], &(to_string(&1) == row["trigger"])),
        pre_tokens: count(row["pre_tokens"]),
        post_tokens: count(row["post_tokens"]),
        summary?: summary?
      }
    end
  end

  defp row(_unreadable, _summary?), do: nil

  defp last_at([%{at: at} | _older]), do: at
  defp last_at([]), do: nil

  defp count(n), do: if(is_integer(n) and n >= 0, do: n)

  defp time("" <> _ = at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp time(_none), do: nil

  @doc "The summary of compaction `id` before it is read, with what its row in `shown` says of it."
  @spec unread(map() | nil, String.t()) :: map()
  def unread(shown, id) do
    row = with %{rows: rows} <- shown, do: Enum.find(rows, &(&1.id == id))
    none = Map.from_keys([:trigger, :pre_tokens, :post_tokens, :at, :summary, :error], nil)

    none
    |> Map.merge(Map.take(row || %{}, [:trigger, :pre_tokens, :post_tokens, :at]))
    |> Map.merge(%{id: id, state: :loading, request: nil})
  end

  @doc "`compact` with the summary that was `found`. A number it lacks stays as the row had it."
  @spec read(map(), map()) :: map()
  def read(compact, found) do
    compact
    |> Map.merge(Map.reject(found, fn {_key, value} -> value == nil end))
    |> Map.put(:state, :ok)
  end

  ## What the program's files say

  @doc "Whether nobody has read the transcript of `session` for its compactions yet."
  @spec unread?(Session.t() | nil) :: boolean()
  def unread?(%Session{compactions_backfilled_at: nil}), do: true
  def unread?(_session), do: false

  @doc """
  Reads the whole transcript of `session`, which the files of `told` hold, and keeps what it
  says. `chain` has the sessions of that conversation, each with its `id` and `started_at`, and
  a compaction belongs to the one that ran then. A read that fails keeps nothing, so the next
  look reads again.
  """
  @spec backfill(Session.t(), Session.t(), [map()]) :: :ok | {:error, term()}
  def backfill(%Session{} = session, told, chain) do
    with {:ok, found} <- told(told) do
      rows =
        for one <- found, at = time(one.at) do
          Fill.compaction(one(one, told), ran_at(at, chain) || session.id, at)
        end

      Runtime.compactions_read(session.id, rows)
    end
  end

  # Codex tells its own ids apart within one conversation alone.
  defp one(found, %{harness: :codex} = told),
    do: Map.put(found, :conversation, conversation(told))

  defp one(found, _told), do: found

  defp ran_at(at, chain) do
    oldest_first =
      chain |> Enum.filter(& &1.started_at) |> Enum.sort_by(& &1.started_at, DateTime)

    before = Enum.take_while(oldest_first, &(not DateTime.after?(&1.started_at, at)))
    with %{id: id} <- List.last(before) || List.first(oldest_first), do: id
  end

  @doc """
  Runs `read`, which reads the transcript of session `id`, in a task of its own for a machine
  that asks, and waits a moment for it. One read at a time: `:reading` while it goes on.
  """
  @spec look(String.t(), (-> :ok | {:error, term()})) :: :read | :reading | :failed
  def look(id, read) do
    task =
      Task.Supervisor.async_nolink(@tasks, fn ->
        with {:ok, _owner} <- Registry.register(@reads, id, nil), do: read.()
      end)

    case Task.yield(task, @look_ms) do
      {:ok, :ok} -> :read
      {:ok, {:error, {:already_registered, _pid}}} -> :reading
      nil -> :reading
      _failed -> :failed
    end
  end

  # A session that has not begun has no conversation, and one before its first reply no file.
  defp told(%Session{pointer: nil}), do: {:ok, []}

  defp told(session) do
    with {:ok, reader} <- reader(session) do
      case reader.compactions(pointer(session)) do
        {:error, :gone} when session.status != :ended and session.fill == nil -> {:ok, []}
        result -> result
      end
    end
  end

  @doc """
  The summary that the program of `session` wrote at compaction `id`:
  `{:ok, %{trigger:, pre_tokens:, post_tokens:, at:, summary:}}`, `{:error, :encrypted}` from
  Codex, `{:error, {:not_copied, machine}}` for a copy that holds no such files, or
  `{:error, :gone}`.
  """
  @spec summary(Session.t() | nil, String.t()) :: {:ok, map()} | {:error, term()}
  def summary(%Session{pointer: %{} = pointer} = session, id) do
    with {:ok, reader} <- reader(session),
         {:error, reason} <- reader.compaction(pointer(session), id) do
      if copied?(session) and reason != :encrypted,
        do: {:error, {:not_copied, pointer["from"]}},
        else: {:error, reason}
    end
  end

  def summary(_session, _id), do: {:error, :gone}

  # Claude's copy has the summary in it. The others keep theirs in files that stay there.
  defp copied?(%{harness: harness, pointer: %{"from" => "" <> _}}), do: harness != :claude
  defp copied?(_session), do: false

  defp pointer(%{pointer: pointer} = session) do
    case conversation(session) do
      nil -> pointer
      id -> Map.put_new(pointer, "id", id)
    end
  end

  defp conversation(%{pointer: %{"id" => "" <> _ = id}}), do: id
  defp conversation(%{harness_session_id: id}), do: id

  defp reader(%{harness: harness}) do
    case Harness.module(harness) do
      Ontic.Harness.Claude -> {:ok, ClaudeHistory}
      Ontic.Harness.Codex -> {:ok, CodexHistory}
      Ontic.Harness.Grok -> {:ok, GrokStore}
      Ontic.Harness.Antigravity -> {:ok, AgyStore}
      _override -> {:error, :gone}
    end
  end
end
