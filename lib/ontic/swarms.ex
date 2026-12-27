defmodule Ontic.Swarms do
  @moduledoc """
  Swarms (ontic.decision.swarm): the workers of one coordinator, each with an
  @handle, and a board they share.

  A swarm has no process and no steps. It stands on `Ontic.Workers`, which starts and
  stops its members, and on `Ontic.Watches.Deliver`, which wakes them.

  Every write takes who asks as `t:Ontic.Workers.caller/0`, so the owner is
  `Ontic.Workers.owner/0`. An agent leaves the swarm out (nil) for the running one it
  is in. Handles go without their @. A refusal is a sentence that an agent can read.
  """
  import Ecto.Query

  alias Ontic.{Repo, Watches, Workers}
  alias Ontic.Swarms.{Member, Mention, Post, Swarm}
  alias Ontic.Workers.Worker

  @not_yet {:error, "This version of Ontic cannot run a swarm yet."}
  @page 50

  @typedoc """
  A member to start. `ticket_ref` names a bw ticket, or `task` holds a brief, which
  runs in `repo` or in the repo of the `project`. `role` is `:author` by default.
  """
  @type new_member :: %{
          required(:handle) => String.t(),
          optional(:ticket_ref) => String.t(),
          optional(:task) => String.t(),
          optional(:repo) => String.t(),
          optional(:project) => String.t(),
          optional(:role) => :author | :reviewer,
          optional(:harness) => String.t(),
          optional(:model) => String.t(),
          optional(:profile) => String.t()
        }

  @typedoc "A member as a page or a tool shows it. `ref` is its worker, `thread_id` the coordinator's thread."
  @type member :: %{
          handle: String.t(),
          role: Member.role(),
          ref: String.t() | nil,
          thread_id: String.t() | nil,
          agent_id: String.t() | nil,
          title: String.t() | nil,
          harness: atom() | nil
        }

  @typedoc "A post as a page or a tool shows it. `from` is a handle, `:owner` or `:ontic`."
  @type post :: %{
          n: pos_integer(),
          from: String.t() | :owner | :ontic,
          to: [String.t()],
          text: String.t(),
          at: DateTime.t()
        }

  ## Read

  @doc """
  The handles of the workers in `refs`, by ref. A worker that was in several swarms
  answers with the newest. No refs, no query.
  """
  @spec handles([String.t()]) :: %{String.t() => String.t()}
  def handles([]), do: %{}

  def handles(refs) do
    from(m in Member,
      where: m.target_type == :worker and m.target_id in ^refs and m.role != :coordinator,
      order_by: [asc: m.inserted_at, asc: m.id],
      select: {m.target_id, m.handle}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "The swarm that `target` coordinates: the running one, else the newest, else nil."
  @spec of_coordinator(Watches.target()) :: Swarm.t() | nil
  def of_coordinator({type, id}) do
    Repo.one(
      from s in Swarm,
        join: m in Member,
        on: m.swarm_id == s.id and m.role == :coordinator,
        where: m.target_type == ^type and m.target_id == ^id,
        order_by: [
          asc: fragment("CASE WHEN ? THEN 0 ELSE 1 END", s.status == :running),
          desc: s.inserted_at,
          desc: s.id
        ],
        limit: 1
    )
  end

  @doc "The swarm `id`, or nil."
  @spec get(String.t()) :: Swarm.t() | nil
  def get(id), do: Repo.get(Swarm, id)

  @doc "The members of the swarm `id`, the coordinator first, then in the order they came."
  @spec members(String.t()) :: [member()]
  def members(id) do
    rows =
      Repo.all(
        from m in Member,
          left_join: w in Worker,
          on: m.target_type == :worker and w.ticket_ref == m.target_id,
          where: m.swarm_id == ^id,
          order_by: [asc: m.inserted_at, asc: m.id],
          select: {m, w.title, w.harness}
      )

    for {%Member{target_type: type, target_id: target} = m, title, harness} <- rows do
      %{
        handle: m.handle,
        role: m.role,
        ref: if(type == :worker, do: target),
        thread_id: if(type == :thread, do: target),
        agent_id: if(type == :agent, do: target),
        title: title,
        harness: harness
      }
    end
  end

  @doc """
  Posts of the swarm `id`, oldest first: the last `:limit` ones (#{@page} by default),
  `:before` a number or `:after` one.
  """
  @spec posts(String.t(), keyword()) :: [post()]
  def posts(id, opts \\ []) do
    rows =
      from(p in Post,
        left_join: m in Member,
        on: m.id == p.member_id,
        where: p.swarm_id == ^id,
        order_by: [desc: p.n],
        limit: ^Keyword.get(opts, :limit, @page),
        select: {p, m.handle}
      )
      |> bounded(opts[:before], opts[:after])
      |> Repo.all()
      |> Enum.reverse()

    named = named(for {post, _handle} <- rows, do: post.id)

    for {post, handle} <- rows do
      %{
        n: post.n,
        from: if(post.by == :member, do: handle, else: post.by),
        to: Map.get(named, post.id, []),
        text: post.text,
        at: post.inserted_at
      }
    end
  end

  defp bounded(query, nil, nil), do: query
  defp bounded(query, before, nil), do: from(p in query, where: p.n < ^before)
  defp bounded(query, nil, last), do: from(p in query, where: p.n > ^last)

  defp bounded(query, before, last),
    do: from(p in query, where: p.n > ^last and p.n < ^before)

  defp named([]), do: %{}

  defp named(post_ids) do
    from(t in Mention,
      join: m in Member,
      on: m.id == t.member_id,
      where: t.post_id in ^post_ids and t.named,
      order_by: [asc: m.inserted_at, asc: m.id],
      select: {t.post_id, m.handle}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  What each member's branch changed so far, read from its worktree. A file that two
  members changed stands in both.
  """
  @spec changes(String.t()) :: [%{handle: String.t(), branch: String.t(), files: [String.t()]}]
  def changes(_id), do: []

  @doc "Subscribes to `{:swarm_changed, id}`, sent after a post, a member or a status was saved."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(id), do: Phoenix.PubSub.subscribe(Ontic.PubSub, "swarm:" <> id)

  ## Work

  @doc """
  Starts a swarm that the caller coordinates, with its first members. A caller has
  one running swarm at a time.
  """
  @spec start(Workers.caller(), %{
          required(:goal) => String.t(),
          optional(:project) => String.t(),
          optional(:repo) => String.t(),
          optional(:members) => [new_member()]
        }) :: {:ok, %{swarm: String.t(), members: [map()]}} | {:error, String.t()}
  def start(_caller, _attrs), do: @not_yet

  @doc """
  Adds members to a running swarm and starts their workers. Only its coordinator may.
  Each answer has the `handle` and what `Ontic.Workers.start/3` said, or an `error`.
  """
  @spec add(Workers.caller(), String.t() | nil, [new_member()]) ::
          {:ok, %{swarm: String.t(), members: [map()]}} | {:error, String.t()}
  def add(_caller, _swarm_id, _members), do: @not_yet

  @doc """
  Writes a post and wakes the members in `handles`, or the coordinator when it names
  nobody. A post of the coordinator that names nobody wakes nobody. The post, its
  mentions and the jobs that wake are one transaction.

  `woke` has the handles that are being woken, and `note` says why another one is not.
  """
  @spec post(Workers.caller(), String.t() | nil, String.t(), [String.t()]) ::
          {:ok, %{post: pos_integer(), woke: [String.t()], note: String.t() | nil}}
          | {:error, String.t()}
  def post(_caller, _swarm_id, _text, _handles \\ []), do: @not_yet

  @doc """
  The board for an agent: the swarm, its members with their state, and one line for
  each post after `:after`, by default after the last one the caller read. With
  `:post` it is the whole text of that post.
  """
  @spec read(Workers.caller(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, String.t()}
  def read(_caller, _swarm_id, _opts \\ []), do: @not_yet

  @doc """
  Finishes a swarm with a summary. Nobody is woken after it. Members end their turn,
  and their worktrees and branches stay. `open` names who still works.
  """
  @spec finish(Workers.caller(), String.t() | nil, String.t()) ::
          {:ok, %{status: Swarm.status(), open: [String.t()]}} | {:error, String.t()}
  def finish(_caller, _swarm_id, _summary), do: @not_yet

  @doc "Stops a swarm and then its members. Their worktrees and branches stay."
  @spec stop(Workers.caller(), String.t() | nil) ::
          {:ok, %{status: Swarm.status(), members: [String.t()]}} | {:error, String.t()}
  def stop(_caller, _swarm_id), do: @not_yet
end
