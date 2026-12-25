defmodule Ontic.Sessions do
  @moduledoc """
  Session records outside the runtime's own writes. A visit is the owner
  looking at an agent's thread: `visit/3` stamps `last_visit_at` on the
  newest chat session of that thread (its canonical chat or a project thread), and `Ontic.Context.Since` starts the next since
  list there (ontic.runtime.session.req.since_list). `mark_unread/3` marks
  that session unread until the next visit (ontic.web.shell.req.mark_unread).
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [greatest: 2]

  alias Ontic.Agents.Agent
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @doc """
  Stamps `at` as a visit to `agent` on its newest chat session: of its
  canonical chat, the sessions with no project thread, or with `thread_id`
  of that project thread, so a visit to one thread never moves another's
  since list, and a side chat or an eval never takes the stamp. Every
  device stamps the same row and the newest stamp wins: an `at` no later
  than the row's stamp moves nothing. A visit always clears an unread mark.
  An agent or thread with no chat session has nothing to stamp. Returns
  how many rows it stamped, 0 or 1.
  """
  @spec visit(Agent.t(), DateTime.t(), String.t() | nil) :: 0 | 1
  def visit(%Agent{id: id}, %DateTime{} = at, thread_id \\ nil) do
    {count, _} =
      Repo.update_all(
        from(s in Session,
          where: s.id in subquery(newest(id, thread_id)),
          where: is_nil(s.last_visit_at) or s.last_visit_at < ^at or not is_nil(s.unread_mark_at),
          update: [
            set: [
              last_visit_at:
                type(
                  greatest(
                    coalesce(s.last_visit_at, type(^at, s.last_visit_at)),
                    type(^at, s.last_visit_at)
                  ),
                  :utc_datetime_usec
                ),
              unread_mark_at: nil
            ]
          ]
        ),
        []
      )

    count
  end

  @doc """
  Marks `agent`'s thread unread (its canonical chat, or with `thread_id`
  that project thread) on its newest chat session at `at`, so its row reads
  unread until the owner opens it again. It never moves `last_visit_at`, so
  the since list still starts where they last looked. Returns 0 or 1.
  """
  @spec mark_unread(Agent.t(), String.t() | nil, DateTime.t()) :: 0 | 1
  def mark_unread(%Agent{id: id}, thread_id \\ nil, %DateTime{} = at \\ DateTime.utc_now()) do
    {count, _} =
      Repo.update_all(
        from(s in Session, where: s.id in subquery(newest(id, thread_id))),
        set: [unread_mark_at: at]
      )

    count
  end

  @doc """
  The id of `agent`'s live chat session in its canonical chat, or with
  `thread_id` in that thread, or nil when none runs.
  """
  @spec live_id(Agent.t(), String.t() | nil) :: String.t() | nil
  def live_id(%Agent{id: id}, thread_id \\ nil) do
    Repo.one(
      from s in Session,
        where: s.agent_id == ^id and s.kind == :chat and s.status != :ended,
        where: ^thread_filter(thread_id),
        order_by: [desc: s.inserted_at],
        limit: 1,
        select: s.id
    )
  end

  @doc """
  The id of `agent`'s newest chat session in its canonical chat, or with
  `thread_id` in that thread, live or ended, or nil with none.
  """
  @spec newest_id(Agent.t(), String.t() | nil) :: String.t() | nil
  def newest_id(%Agent{id: id}, thread_id \\ nil), do: Repo.one(newest(id, thread_id))

  defp newest(agent_id, thread_id) do
    from s in Session,
      where: s.agent_id == ^agent_id and s.kind == :chat,
      where: ^thread_filter(thread_id),
      order_by: [desc: s.inserted_at],
      limit: 1,
      select: s.id
  end

  @doc """
  The condition that keeps a session of one thread: the canonical chat's
  (no `thread_id`) when `thread_id` is nil, else that project thread's.
  """
  @spec thread_filter(String.t() | nil) :: Ecto.Query.dynamic_expr()
  def thread_filter(nil), do: dynamic([s], is_nil(s.thread_id))
  def thread_filter(thread_id), do: dynamic([s], s.thread_id == ^thread_id)
end
