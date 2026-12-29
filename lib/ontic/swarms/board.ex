defmodule Ontic.Swarms.Board do
  @moduledoc """
  Writes a post and says whom it wakes (ontic.swarms.post, ontic.swarms.wakes,
  ontic.swarms.rounds). The post, a `Ontic.Swarms.Mention` for each member and the
  job that wakes it are one transaction, so a crash loses none of them.
  """
  import Ecto.Query

  alias Ontic.{Ledger, Pending, Repo, Swarms}
  alias Ontic.Jobs.{SwarmQuiet, SwarmWake}
  alias Ontic.Runtime.{Inbox, Records}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Swarms.{Member, Mention, Post, Shows, Swarm, There}
  alias Ontic.Workers.Worker

  @rounds 6
  @most_names 3
  @same_minutes 10

  @type author :: Member.t() | :owner | :ontic

  @doc "How many rounds of answers to answers a swarm runs before posts wake nobody."
  @spec rounds() :: pos_integer()
  def rounds, do: @rounds

  @doc """
  The id under which the wake of `handle` by the post `post_id` reaches an inbox. It is
  fixed, so a wake that is delivered twice is read once.
  """
  @spec message_id(String.t(), String.t()) :: String.t()
  def message_id(post_id, handle), do: "swarm:#{post_id}:#{handle}"

  @doc """
  The deepest round among the mentions that session `id` read in its turn. A turn
  that read none, such as one the owner started, has 0. A turn that goes on after a
  restart of Ontic reads on from the one that was cut, also in the session that took over.
  """
  @spec depth(String.t()) :: non_neg_integer()
  def depth(id) do
    case Records.open_turn(id) || Records.last_turn(id) do
      nil -> 0
      turn -> turn |> read_in() |> deepest()
    end
  end

  defp read_in(turn) do
    ids =
      Repo.all(
        from r in Inbox.Row,
          where: r.session_id == ^turn.session_id and r.via == "swarm",
          where: r.delivered_at >= ^turn.started_at,
          select: r.message_id
      )

    case before(turn) do
      %Turn{stop_reason: "host_restarted"} = cut -> ids ++ read_in(cut)
      _whole -> ids
    end
  end

  defp before(%Turn{seq: seq, session_id: id}) do
    earlier = from t in Turn, where: t.session_id == ^id and t.seq < ^seq

    case Repo.one(from t in earlier, order_by: [desc: t.seq], limit: 1) do
      nil ->
        session = Repo.get(Session, id)
        old = session && (session.handoff_from_id || session.parent_session_id)
        old && Records.last_turn(old)

      turn ->
        turn
    end
  end

  defp deepest(ids) do
    posts = for "swarm:" <> <<post::binary-size(36), ":", _handle::binary>> <- ids, do: post
    here = Repo.one(from t in Mention, where: t.post_id in ^posts, select: max(t.depth)) || 0
    Enum.max([here | Enum.map(ids, &linked_depth/1)])
  end

  # A wake from the board's machine carries its round in its id (`Ontic.Swarms.Linked.wake/5`).
  defp linked_depth("msg-swarm-" <> <<_mention::binary-size(36), "-", depth::binary>>) do
    case Integer.parse(depth) do
      {depth, ""} -> depth
      _other -> 0
    end
  end

  defp linked_depth(_id), do: 0

  @doc "Writes `text` and what it `shows` by `author`, whose turn has `depth`, naming `handles`."
  @spec write(
          String.t(),
          author(),
          String.t(),
          [String.t()],
          non_neg_integer(),
          [Shows.t()],
          String.t() | nil
        ) ::
          {:ok, %{post: pos_integer(), woke: [String.t()], note: String.t() | nil}}
          | {:error, String.t()}
  def write(swarm_id, author, text, handles, depth, shows \\ [], id \\ nil) do
    Swarms.locked(swarm_id, fn swarm ->
      members = members(swarm_id)

      with :ok <- running(swarm),
           {:ok, named} <- named(members, author, handles) do
        case (id && Repo.get(Post, id)) || same(swarm_id, author, {text, shows}, handles) do
          nil -> {:ok, insert(swarm, members, author, {id, text, shows}, named, depth + 1)}
          post -> {:ok, answer(post, handles_of(members, mentions(post.id)), [])}
        end
      end
    end)
  end

  defp running(%Swarm{status: :running}), do: :ok

  defp running(%Swarm{status: status}),
    do: {:error, "This swarm is #{status}. Its board can only be read."}

  defp named(members, author, handles) do
    by_handle = Map.new(members, &{&1.handle, &1})
    unknown = Enum.reject(handles, &is_map_key(by_handle, &1))

    cond do
      unknown != [] ->
        {:error,
         "The swarm has no #{ats(unknown)}, so nothing was written. Its members are #{ats(Enum.map(members, & &1.handle))}."}

      match?(%Member{}, author) and author.handle in handles ->
        {:error, "You named yourself, so nothing was written."}

      match?(%Member{role: role} when role != :coordinator, author) and
          length(handles) > @most_names ->
        {:error, "A post names at most #{@most_names} members, so nothing was written."}

      true ->
        {:ok, Enum.map(handles, &by_handle[&1])}
    end
  end

  # An agent whose turn was cut may write its last post again. With anything written
  # since, or by the owner, the same words are a new post.
  defp same(swarm_id, %Member{id: id}, {text, shows}, handles) do
    last =
      Repo.one(from p in Post, where: p.swarm_id == ^swarm_id, order_by: [desc: p.n], limit: 1)

    with %Post{member_id: ^id, text: ^text} <- last,
         true <- Shows.load(last) == shows,
         true <- DateTime.diff(DateTime.utc_now(), last.inserted_at, :minute) < @same_minutes,
         named = for(%{named: true, member_id: id} <- mentions(last.id), do: id),
         true <- Enum.sort(handles) == named |> handles_by_id() |> Enum.sort() do
      last
    else
      _another -> nil
    end
  end

  defp same(_swarm_id, _owner, _text, _handles), do: nil

  defp insert(swarm, members, author, content, named, depth) do
    post = post!(swarm.id, author, content)
    {targets, named?} = targets(members, author, named)
    written = Enum.map(targets, &mention!(post, &1, named?, depth))
    if Enum.any?(written, &(&1.state == :waiting)), do: watch!(swarm.id)
    if Enum.any?(written, &(&1.state == :too_deep)), do: at_limit(swarm, members, post)
    answer(post, handles_of(members, written), notes(members, written))
  end

  defp targets(_members, %Member{role: :coordinator}, []), do: {[], false}
  defp targets(members, _author, []), do: {[coordinator(members)], false}
  defp targets(_members, _author, named), do: {named, true}

  defp post!(swarm_id, author, {id, text, shows}) do
    last = Repo.one(from p in Post, where: p.swarm_id == ^swarm_id, select: max(p.n)) || 0
    {by, member_id} = if is_atom(author), do: {author, nil}, else: {:member, author.id}
    Swarms.changed(swarm_id)

    Repo.insert!(%Post{
      id: id || Ecto.UUID.generate(version: 7),
      swarm_id: swarm_id,
      n: last + 1,
      by: by,
      member_id: member_id,
      text: text,
      shows: Shows.dump(shows)
    })
  end

  defp mention!(post, member, named?, depth) do
    cond do
      depth > @rounds ->
        row!(post, member, named?, depth, :too_deep, nil)

      stopped?(member) ->
        row!(post, member, named?, depth, :skipped, "its worker was stopped")

      waiting = not named? && waiting_wake(member) ->
        # Its next turn reads this post too, so it belongs to the deeper round.
        waiting |> Ecto.Changeset.change(depth: max(waiting.depth, depth)) |> Repo.update!()

      true ->
        mention = row!(post, member, named?, depth, :waiting, nil)
        Oban.insert!(SwarmWake.new(%{"mention_id" => mention.id}))
        mention
    end
  end

  defp row!(post, member, named?, depth, state, reason) do
    Repo.insert!(%Mention{
      post_id: post.id,
      member_id: member.id,
      named: named?,
      depth: depth,
      state: state,
      reason: reason
    })
  end

  # Under the lock nobody is asked. One that was stopped there drops the wake itself.
  defp stopped?(%Member{peer: peer, id: id} = member) when is_binary(peer),
    do: There.activity(member, %{id => :working}) == :stopped

  defp stopped?(%Member{target_type: :worker, target_id: ref}) when is_binary(ref),
    do: Repo.exists?(from w in Worker, where: w.ticket_ref == ^ref and not is_nil(w.stopped_at))

  defp stopped?(_member), do: false

  # The newest wake of the coordinator that it has not read yet.
  defp waiting_wake(%Member{id: id, handle: handle}) do
    newest =
      Repo.one(
        from t in Mention,
          where: t.member_id == ^id and t.state in [:waiting, :woken],
          order_by: [desc: t.inserted_at],
          limit: 1
      )

    if newest && (newest.state == :waiting or unread?(message_id(newest.post_id, handle))),
      do: newest
  end

  defp unread?(message_id) do
    Repo.exists?(
      from r in Inbox.Row, where: r.message_id == ^message_id and is_nil(r.delivered_at)
    )
  end

  @doc "Follows the swarm until it is quiet (`Ontic.Swarms.Wakes.look/2`)."
  @spec watch!(String.t()) :: Oban.Job.t()
  def watch!(swarm_id),
    do: Oban.insert!(SwarmQuiet.new(%{"swarm_id" => swarm_id}, schedule_in: SwarmQuiet.every()))

  @doc "Writes `text` as Ontic, which wakes the coordinator when `wake?`. Needs the swarm's lock."
  @spec say(String.t(), String.t(), boolean()) :: Post.t()
  def say(swarm_id, text, wake?) do
    post = post!(swarm_id, :ontic, {nil, text, []})

    if wake? do
      mention = row!(post, coordinator(members(swarm_id)), false, 0, :waiting, nil)
      Oban.insert!(SwarmWake.new(%{"mention_id" => mention.id}))
    end

    post
  end

  ## The round limit

  # Told once until the coordinator or the owner writes again.
  defp at_limit(swarm, members, post) do
    unless told?(swarm.id, coordinator(members).id) do
      times = swarm.limit_reached + 1
      swarm |> Ecto.Changeset.change(limit_reached: times) |> Repo.update!()

      say(
        swarm.id,
        "Post ##{post.n} woke nobody. It came after #{@rounds} rounds of answers to answers, and from there on posts only stand on the board. Read them, then decide whether to go on.",
        times == 1
      )

      if times == 2, do: tell_owner(swarm, members)
    end
  end

  defp told?(swarm_id, coordinator_id) do
    last = fn query -> Repo.one(from p in query, select: max(p.n)) || 0 end
    posts = from p in Post, where: p.swarm_id == ^swarm_id

    last.(from p in posts, where: p.by == :ontic) >
      last.(from p in posts, where: p.by == :owner or p.member_id == ^coordinator_id)
  end

  defp tell_owner(swarm, members) do
    session_id = members |> coordinator() |> Swarms.session_id()

    Repo.after_commit(fn ->
      actor = {:system, :swarms}

      {:ok, _} =
        Ledger.transact(actor, "A swarm ran in circles again", fn _change ->
          item =
            Pending.open!(actor, %{
              kind: :report,
              summary:
                "A swarm came to its limit of #{@rounds} rounds again: #{String.slice(swarm.goal, 0, 120)}",
              project_id: swarm.project_id,
              refs: %{"about" => "swarm", "swarm_id" => swarm.id, "session_id" => session_id}
            })

          {:ok, item}
        end)
    end)
  end

  ## Words

  defp answer(post, by_mention, notes) do
    woke = for {%{state: state}, handle} <- by_mention, state in [:waiting, :woken], do: handle
    %{post: post.n, woke: Enum.uniq(woke), note: if(notes != [], do: Enum.join(notes, " "))}
  end

  # copy: agent
  defp notes(members, written) do
    skipped = for {%{state: :skipped}, handle} <- handles_of(members, written), do: handle

    Enum.reject(
      [
        if(skipped != [], do: "#{ats(skipped)} was stopped and is not woken."),
        if(Enum.any?(written, &(&1.state == :too_deep)),
          do:
            "It woke nobody, because it came after #{@rounds} rounds of answers to answers. The coordinator decides whether to go on."
        )
      ],
      &is_nil/1
    )
  end

  defp ats(handles), do: Enum.map_join(handles, ", ", &("@" <> &1))

  defp members(swarm_id) do
    Repo.all(from m in Member, where: m.swarm_id == ^swarm_id, order_by: [asc: m.inserted_at])
  end

  defp coordinator(members), do: Enum.find(members, &(&1.role == :coordinator))
  defp mentions(post_id), do: Repo.all(from t in Mention, where: t.post_id == ^post_id)

  defp handles_of(members, mentions) do
    by_id = Map.new(members, &{&1.id, &1.handle})
    for mention <- mentions, do: {mention, by_id[mention.member_id]}
  end

  defp handles_by_id(ids), do: Repo.all(from m in Member, where: m.id in ^ids, select: m.handle)
end
