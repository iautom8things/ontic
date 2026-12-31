defmodule Ontic.Threads.Opened do
  @moduledoc """
  What a conversation on a linked machine may change here (ontic.tools.threads_there): the
  threads it opened with `thread.open`, and no other.

  Who opened a thread is what this machine recorded when it did so. The brief in the inbox
  names the machine, by its key, and the session. A later session of the same conversation is
  known by the `opener` that the thread keeps. Whatever else a call names, a thread of a domain
  that the key does not reach included, answers as an id that is not here.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Threads}
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.Session
  alias Ontic.ThreadGroups.Open
  alias Ontic.Threads.{Lifecycle, Thread, Tidy}
  alias OnticWeb.Peer.Scope

  @missing {:error, "No thread in your project has that id."}

  @typedoc """
  Who asks: its machine by the key, its session and conversation, and the domains it reaches, with
  what its link reads by, which can hold projects of the other domain that the owner opened.
  """
  @type from :: %{
          actor: Ontic.Ledger.actor(),
          instance: String.t(),
          session_id: Ecto.UUID.t(),
          conversation: String.t() | nil,
          domains: [:work | :personal],
          reach: Scope.reach()
        }

  @doc """
  Runs `action` on each thread of `keys`. `done` has those that changed or were so already, and
  `left_alone` the others with why. Every action sets a state, so a repeat changes nothing.
  """
  @spec change(from(), String.t(), [String.t()], map()) :: %{done: [map()], left_alone: [map()]}
  def change(from, action, keys, args) do
    look = Tidy.look(action)

    results =
      for key <- Enum.uniq(keys) do
        case one(from, action, key, args, look) do
          {:ok, row} -> {:ok, Map.put(row, :thread, key)}
          {:error, why} -> {:error, %{thread: key, why: why}}
        end
      end

    %{
      done: for({:ok, row} <- results, do: row),
      left_alone: for({:error, row} <- results, do: row)
    }
  end

  defp one(from, action, key, args, look) do
    with {:ok, id} <- Lifecycle.thread_id(key, %{thread_id: nil}),
         query = theirs(id, from),
         %Thread{} = thread <- Repo.one(query),
         :ok <- reached(thread, from),
         :ok <- Tidy.free({thread, query}, look),
         ctx = %{actor: from.actor, session: session(from)},
         permit = &permit(&1, from, look),
         {:ok, row} <- Lifecycle.write(ctx, action, query, args: args, permit: permit) do
      {:ok,
       if(Tidy.unread?(thread, look), do: Map.put(row, :note, "had an unread reply"), else: row)}
    else
      {:error, _why} = refused -> refused
      _none -> @missing
    end
  end

  # Asked with the row locked, since the thread can have moved to another project meanwhile.
  defp permit(locked, from, look) do
    with :ok <- reached(locked, from), do: if(look, do: Tidy.unpinned(locked), else: :ok)
  end

  defp reached(thread, from) do
    if Threads.domain(thread) in from.domains or opened?(thread, from.reach),
      do: :ok,
      else: @missing
  end

  defp opened?(thread, {:opened, _domain} = reach),
    do: Scope.known(:thread, [thread], reach) != []

  defp opened?(_thread, _own), do: false

  # It has no project or thread here, so nothing but the opened thread is its own.
  defp session(from),
    do: %{id: from.session_id, instance: from.instance, project_id: nil, thread_id: nil}

  defp theirs(id, from) do
    opener = if from.conversation, do: "#{from.instance}:#{from.conversation}", else: ""

    briefs =
      from r in Row,
        join: s in Session,
        on: s.id == r.session_id,
        where: s.thread_id == ^id and r.via == ^Open.via(),
        where: r.sender_instance == ^from.instance

    from t in Thread,
      where: t.id == ^id and exists(briefs),
      where:
        t.opener == ^opener or
          exists(from r in briefs, where: r.sender_session_id == ^from.session_id)
  end
end
