defmodule Ontic.Threads.Starter do
  @moduledoc """
  Who starts a thread (ontic.runtime.session.req.thread_starter): the fields a new
  `Ontic.Threads.Thread` keeps about it, and when the owner writes in one.

  A thread an agent starts keeps the conversation it did it from. A thread on this machine is
  its `parent_thread_id`. Anything else is its `opener`: `chat:<agent id>` or
  `worker:<ticket ref>`, and `<machine>:<key>` when that conversation is on another machine,
  as a thread group names one. The project's lead is never stored as either. Where a thread
  with none of them stands is worked out when a list is read (`Ontic.Threads.Tree`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Instances, PrWatcher, Repo, ThreadGroups, Workers}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  @key ~r/\A(chat|thread|worker):(\S{1,200})\z/
  @away ~r/\A([A-Za-z0-9][A-Za-z0-9._-]{0,63}):((?:chat|thread|worker):\S{1,200})\z/

  @doc """
  What a thread that agent session `id` opens here keeps. The name is the one a work
  session may read, so no title of a personal thread is stored.
  """
  @spec session(String.t()) :: map()
  def session(id), do: agent(Inbox.name_of(id, :work), key(id))

  @doc """
  What a thread that an agent named `name` starts keeps. `key` is the conversation it does
  it from, on `machine` when that is another one.
  """
  @spec agent(String.t() | nil, String.t() | nil, String.t() | nil) :: map()
  def agent(name, key, machine \\ nil),
    do:
      Map.merge(%{started_by: :agent, starter_name: Inbox.shown_name(name)}, place(key, machine))

  @doc "The key of the conversation session `id` belongs to, or nil. A helper has its asker's."
  @spec key(String.t()) :: String.t() | nil
  def key(id) do
    case ThreadGroups.target_of(id) do
      {:thread, id} -> "thread:" <> id
      {:worker, ref} -> "worker:" <> ref
      {:agent, id} -> "chat:" <> id
      nil -> nil
    end
  end

  @doc "The key of the conversation `thread` was started from, or nil."
  @spec opened_from(Thread.t()) :: String.t() | nil
  def opened_from(%{parent_thread_id: id}) when is_binary(id), do: "thread:" <> id
  def opened_from(%{opener: opener}), do: opener

  @doc """
  The newest session of the conversation here that an agent started `session` from, or nil when
  the owner started it or the agent is on another machine.
  """
  @spec session_of(Session.t()) :: String.t() | nil
  def session_of(%Session{kind: :worker, ticket_ref: ref}),
    do: ref |> Workers.get() |> Workers.starter_session()

  def session_of(%Session{thread_id: id}) when is_binary(id) do
    with %Thread{started_by: :agent} = thread <- Repo.get(Thread, id),
         do: thread |> opened_from() |> newest()
  end

  def session_of(_session), do: nil

  defp newest("thread:" <> id), do: PrWatcher.newest_session({:thread, id})
  defp newest("worker:" <> ref), do: PrWatcher.newest_session({:worker, ref})
  defp newest("chat:" <> id), do: PrWatcher.newest_session({:agent, id})
  defp newest(_elsewhere), do: nil

  # A key from another machine can name a conversation of this one, when a thread moves back.
  defp place(key, machine) when is_binary(key) do
    here = Instances.name()

    case Regex.run(@away, key, capture: :all_but_first) do
      [^here, key] -> here(key)
      [_other, _key] -> %{opener: key}
      nil -> if machine in [nil, here], do: here(key), else: there(key, machine)
    end
  end

  defp place(_key, _machine), do: %{}

  defp here(key) do
    case Regex.run(@key, key, capture: :all_but_first) do
      ["thread", id] ->
        case Ontic.UUID.cast_text(id) do
          {:ok, id} -> %{parent_thread_id: id}
          :error -> %{}
        end

      [_kind, _id] ->
        %{opener: key}

      nil ->
        %{}
    end
  end

  defp there(key, machine),
    do: if(Regex.match?(@key, key), do: %{opener: machine <> ":" <> key}, else: %{})

  @doc "Records that the owner wrote in the thread of session `id`, if it has one."
  @spec owner_wrote(String.t(), DateTime.t()) :: :ok
  def owner_wrote(id, at) do
    thread =
      from s in Session,
        where: s.id == ^id and s.kind == :chat and not is_nil(s.thread_id),
        select: s.thread_id

    Repo.update_all(from(t in Thread, where: t.id in subquery(thread)),
      set: [owner_last_wrote_at: at]
    )

    :ok
  end
end
