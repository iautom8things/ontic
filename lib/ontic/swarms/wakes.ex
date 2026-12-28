defmodule Ontic.Swarms.Wakes do
  @moduledoc """
  Wakes a member for a mention (ontic.swarms.wake_job) and tells the coordinator when
  the swarm is quiet (ontic.swarms.quiet).

  A wake goes through `Ontic.Watches.Deliver` under a fixed message id. The swarm and
  the worker are read again right before the message is handed over, and once more
  after it, so nobody runs on after a stop that came in between.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [json_text: 2]

  alias Ontic.{Repo, Swarms, Workers}
  alias Ontic.Agents.Presence
  alias Ontic.Helpers.Open
  alias Ontic.Runtime.{Inbox, Records}
  alias Ontic.Sessions.Session
  alias Ontic.Swarms.{Board, Member, Mention, Post, Shows, Swarm}
  alias Ontic.Watches.Deliver
  alias Ontic.Workers.{Mail, Worker}

  @wait 15
  # A start whose program died before the worker had a row.
  @start_minutes 10
  @for_good [:gone, :archived, :not_found, :not_resumable, :stopped]

  @type activity :: :starting | :working | :idle | :stopped | :failed

  ## Wake

  @doc "Hands the mention `id` to its member. The last try gives up on an error."
  @spec deliver(String.t(), boolean()) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def deliver(id, last_try? \\ false) do
    case load(id) do
      {%Mention{state: :waiting} = mention, post, member, swarm} ->
        case ready(swarm, member) do
          :ok -> wake(mention, post, member, last_try?)
          {:wait, seconds} -> {:snooze, seconds}
          {:over, why} -> settle(mention, :skipped, why)
        end

      _settled_or_gone ->
        :ok
    end
  end

  defp load(id) do
    Repo.one(
      from t in Mention,
        join: p in Post,
        on: p.id == t.post_id,
        join: m in Member,
        on: m.id == t.member_id,
        join: s in Swarm,
        on: s.id == m.swarm_id,
        where: t.id == ^id,
        select: {t, p, m, s}
    )
  end

  defp ready(%Swarm{status: status}, _member) when status != :running,
    do: {:over, "the swarm was #{status}"}

  defp ready(_swarm, %Member{target_id: nil}), do: {:wait, @wait}

  defp ready(_swarm, %Member{target_type: :worker, target_id: ref}) do
    case Workers.get(ref) do
      nil -> {:over, "its worker is gone"}
      %Worker{stopped_at: %DateTime{}} -> {:over, "its worker was stopped"}
      %Worker{status: :dequeued} -> {:over, "its worker was stopped"}
      %Worker{status: :failed} -> {:over, "its worker could not start"}
      _worker -> if Mail.starting?(ref) or Mail.no_place?(ref), do: {:wait, @wait}, else: :ok
    end
  end

  defp ready(_swarm, _coordinator), do: :ok

  defp wake(mention, post, member, last_try?) do
    from = %{via: "swarm", owner?: post.by == :owner}
    message_id = Board.message_id(post.id, member.handle)
    text = text(mention, post, member)
    again = fn _session_id, _pid -> still_ready(mention.id) end

    result =
      Deliver.to_target({member.target_type, member.target_id}, text, from, message_id, again)

    stop_again(member)

    case result do
      :ok -> settle(mention, :woken, nil)
      {:error, {:over, why}} -> settle(mention, :skipped, why)
      {:error, :moving} -> {:snooze, 2 * @wait}
      {:error, reason} when reason in @for_good -> settle(mention, :failed, inspect(reason))
      {:error, reason} when last_try? -> settle(mention, :failed, inspect(reason))
      {:error, reason} -> {:error, reason}
    end
  end

  defp still_ready(id) do
    case load(id) do
      {%Mention{state: :waiting}, _post, member, swarm} ->
        with {:over, _why} = over <- ready(swarm, member), do: {:error, over}, else: (_ -> :ok)

      _settled ->
        {:error, {:over, "the swarm is over"}}
    end
  end

  # The wake may have started a session after the stop had looked for one.
  defp stop_again(%Member{target_type: :worker, role: role} = member) when role != :coordinator do
    if Repo.get!(Swarm, member.swarm_id).status == :stopped,
      do: Workers.stop(Workers.owner(), member.target_id, quiet: true)
  end

  defp stop_again(_coordinator), do: :ok

  defp settle(mention, state, reason) do
    from(t in Mention, where: t.id == ^mention.id and t.state == :waiting)
    |> Repo.update_all(set: [state: state, reason: reason, updated_at: DateTime.utc_now()])

    :ok
  end

  # copy: agent
  defp text(mention, post, member) do
    who =
      case post do
        %{by: :member, member_id: id} -> "@" <> Repo.get!(Member, id).handle
        %{by: :owner} -> Ontic.Identity.display_name()
        %{by: :ontic} -> "Ontic"
      end

    said =
      if mention.named or post.by == :ontic,
        do: "#{who} wrote post ##{post.n} on the swarm's board, for you:",
        else:
          "#{who} wrote post ##{post.n} on the swarm's board. It names nobody, so it comes to you:"

    said <> "\n\n" <> post.text <> "\n\n" <> with_it(post) <> unread(post, member) <> how(member)
  end

  defp with_it(post) do
    case Shows.load(post) do
      [] -> ""
      shows -> "With it: #{Enum.map_join(shows, ", ", &Shows.name/1)}. "
    end
  end

  defp unread(post, member) do
    count =
      Repo.one(
        from p in Post,
          where: p.swarm_id == ^post.swarm_id and p.n > ^member.read_to and p.id != ^post.id,
          where: is_nil(p.member_id) or p.member_id != ^member.id,
          select: count(p.id)
      )

    if count > 0, do: "You have not read #{count} other posts: swarm_read shows them. ", else: ""
  end

  defp how(%Member{role: :coordinator}),
    do:
      "Answer with swarm_post and name whom you want to wake, or end the swarm with swarm_finish."

  defp how(_member),
    do: "Answer with swarm_post, and only when somebody needs it. Name whom you want to wake."

  ## Quiet

  @doc """
  Looks whether anybody in the swarm still works. `:quiet` when it told the coordinator
  or there is nothing to follow, else `:busy`. `job_id` is the job that asks: of two for one
  swarm, the newer one goes on.
  """
  @spec look(String.t(), integer() | nil) :: :quiet | :busy
  def look(swarm_id, job_id \\ nil) do
    {:ok, answer} =
      Swarms.locked(swarm_id, fn swarm ->
        members = Repo.all(from m in Member, where: m.swarm_id == ^swarm_id)
        activity = for %{role: role} = m <- members, role != :coordinator, do: {m, activity(m)}

        cond do
          swarm.status != :running or newer?(swarm_id, job_id) -> {:ok, :quiet}
          Enum.all?(activity, fn {_, state} -> state == :stopped end) -> {:ok, :quiet}
          busy?(members, activity) -> {:ok, :busy}
          true -> {:ok, tell(swarm, activity)}
        end
      end)

    answer
  end

  defp newer?(_swarm_id, nil), do: false

  defp newer?(swarm_id, job_id) do
    Repo.exists?(
      from j in Oban.Job,
        where: j.worker == "Ontic.Jobs.SwarmQuiet" and j.id > ^job_id,
        where: j.state in ["available", "scheduled", "executing", "retryable"],
        where: json_text(j.args, "swarm_id") == ^swarm_id
    )
  end

  defp busy?(members, activity) do
    coordinator = Enum.find(members, &(&1.role == :coordinator))
    ids = Enum.map(members, & &1.id)

    Enum.any?(activity, fn {_, state} -> state in [:starting, :working] end) or
      Repo.exists?(from t in Mention, where: t.member_id in ^ids and t.state == :waiting) or
      session_works?(Swarms.session(coordinator))
  end

  # copy: agent
  defp tell(swarm, activity) do
    failed = for {m, :failed} <- activity, do: "@" <> m.handle
    unwoken = unwoken(swarm.id)

    Board.say(
      swarm.id,
      "The swarm is quiet: nobody works and nobody has mail. " <>
        if(failed != [], do: "#{Enum.join(failed, ", ")} did not start or broke off. ", else: "") <>
        if(unwoken != [], do: "#{Enum.join(unwoken, ", ")} could not be woken. ", else: "") <>
        "Read the board, then go on or finish the swarm.",
      true
    )

    :quiet
  end

  defp unwoken(swarm_id) do
    Repo.all(
      from t in Mention,
        join: m in Member,
        on: m.id == t.member_id,
        where: m.swarm_id == ^swarm_id and m.role != :coordinator and t.state == :failed,
        distinct: true,
        select: m.handle
    )
    |> Enum.map(&("@" <> &1))
  end

  @doc "What a member's worker does now."
  @spec activity(Member.t()) :: activity()
  def activity(%Member{target_id: nil} = member) do
    if DateTime.diff(DateTime.utc_now(), member.inserted_at, :minute) < @start_minutes,
      do: :starting,
      else: :failed
  end

  def activity(%Member{target_type: :worker, target_id: ref} = member) do
    case Workers.get(ref) do
      nil -> :failed
      %Worker{stopped_at: %DateTime{}} -> :stopped
      %Worker{status: :dequeued} -> :stopped
      %Worker{status: :failed} -> :failed
      _worker -> if Mail.starting?(ref), do: :starting, else: working(Swarms.session(member))
    end
  end

  def activity(%Member{} = coordinator), do: working(Swarms.session(coordinator))

  defp working(session) do
    cond do
      session_works?(session) -> :working
      match?(%Session{}, session) and Presence.by_turn(session) == :stuck -> :failed
      true -> :idle
    end
  end

  # What its program runs by itself and what it started count as work too.
  defp session_works?(nil), do: false
  defp session_works?(%Session{status: :ended}), do: false

  defp session_works?(%Session{id: id, status: status, kind: kind}) do
    status in [:running, :waiting] or (status == :starting and kind == :worker) or
      Records.open_turn(id) != nil or Inbox.waiting(id) != [] or Presence.own_work?(id) or
      (kind == :worker and Open.recorded(id) != [])
  end
end
