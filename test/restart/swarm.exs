defmodule Ontic.RestartSwarm do
  # The two stages of test/restart/machine.exs in which Ontic is killed in the middle of a
  # swarm: bob is in the turn that a post of the second round started, and the wake of ada by
  # another post is on its way.
  #
  # "swarm" gets there and prints WORKING. "swarm_again" boots as after an update, lets bob
  # answer, and prints "STATUS {...}" with the mentions and what each member got.
  import Ecto.Query

  alias Ontic.{Repo, RestartOrders, Runtime, Tools}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Swarms.{Member, Mention, Post}
  alias Ontic.Tools.Context

  def stage?(stage), do: stage in ~w(swarm swarm_again)
  def queues, do: RestartOrders.queues()
  def pass_time(_stage), do: :ok

  def config(dir) do
    RestartOrders.config(dir)
    Application.put_env(:ontic, Ontic.Workers, cap: 5)
    Application.put_env(:ontic, Ontic.Runtime.Places, limit: 5)
  end

  def run("swarm", dir) do
    thread = RestartOrders.garden!(dir)
    {:ok, id} = Runtime.start_session(thread.agent_id, thread_id: thread.id)
    :ok = Runtime.send_message(id, Ecto.UUID.generate(), "Plan the garden.")
    idle!(fn -> id end)
    coordinator = Context.for_session(Repo.get!(Session, id))

    members = for name <- ~w(ada bob), do: %{"handle" => name, "task" => "!reply Ready."}
    start = %{"goal" => "Plant the garden", "project" => "garden", "members" => members}
    {:ok, %{members: [%{ref: _}, %{ref: _}]}} = Tools.call(coordinator, "swarm.start", start)
    for name <- ~w(ada bob), do: idle!(fn -> session(name) end)

    {:ok, %{woke: ["ada"]}} = post(coordinator, "!reply First.", ["ada"])
    turns!("ada", 2)
    {:ok, %{woke: ["bob"]}} = post("ada", "!tool Bash dig\n!hang", ["bob"])

    until(fn ->
      Repo.exists?(from t in Turn, where: t.session_id == ^session("bob") and is_nil(t.ended_at))
    end)

    until(fn -> not Repo.exists?(from t in Mention, where: t.state == :waiting) end)

    # The kill comes while the queue hands this one over.
    :ok = Oban.pause_queue(queue: :delivery)
    Process.sleep(500)
    {:ok, %{woke: ["ada"]}} = post(coordinator, "!reply Third.", ["ada"])
    if System.get_env("RESTART_HANDED") == "true", do: hand_over!()

    Repo.update_all(
      from(j in Oban.Job, where: j.worker == "Ontic.Jobs.SwarmWake" and j.state == "available"),
      set: [state: "executing", attempt: 1, attempted_at: DateTime.utc_now()]
    )

    IO.puts("WORKING")
    Process.sleep(:infinity)
  end

  def run("swarm_again", _dir) do
    until(fn -> Runtime.Recovery.ready?() end)
    # bob goes on after the cut, and then writes the post that this wake asked for.
    until(fn ->
      Repo.exists?(
        from t in Turn,
          where:
            t.session_id == ^session("bob") and t.via == "recovery" and not is_nil(t.ended_at)
      )
    end)

    {:ok, _posted} = post("bob", "!reply Fourth.", ["ada"])

    settled? =
      wait(fn -> not Repo.exists?(from t in Mention, where: t.state == :waiting) end, 300)

    # A second copy would come from a sweep or a late job.
    for _ <- 1..2 do
      Ontic.Jobs.ReliabilitySweep.run()
      Process.sleep(2_000)
    end

    mentions =
      Repo.all(
        from t in Mention,
          join: p in Post,
          on: p.id == t.post_id,
          join: m in Member,
          on: m.id == t.member_id,
          where: p.by == :member,
          order_by: p.n,
          select: %{text: p.text, to: m.handle, depth: t.depth, state: t.state, post: p.id}
      )

    got =
      Repo.all(
        from r in Inbox.Row,
          where: r.via == "swarm" and not is_nil(r.delivered_at),
          select: r.message_id
      )

    status = %{
      settled: settled?,
      mentions:
        for(
          m <- mentions,
          do: Map.put(m, :got, Enum.count(got, &(&1 == "swarm:#{m.post}:#{m.to}")))
        ),
      sessions: Repo.aggregate(from(s in Session, where: s.kind == :worker), :count)
    }

    IO.puts("STATUS " <> Jason.encode!(status))
    System.halt(0)
  end

  # The message went out, and Ontic was killed before it wrote that down.
  defp hand_over! do
    %{id: id} = Repo.one!(from t in Mention, where: t.state == :waiting)
    turns = Repo.aggregate(from(t in Turn, where: t.session_id == ^session("ada")), :count)
    :ok = Ontic.Swarms.Wakes.deliver(id)
    turns!("ada", turns + 1)
    Repo.update_all(from(t in Mention, where: t.id == ^id), set: [state: :waiting])
  end

  defp post(%Context{} = ctx, text, wake),
    do: Tools.call(ctx, "swarm.post", %{"text" => text, "wake" => wake})

  defp post(name, text, wake),
    do: post(Context.for_session(Repo.get!(Session, session(name))), text, wake)

  defp session(name) do
    Repo.one(
      from s in Session,
        join: m in Member,
        on: m.target_id == s.ticket_ref,
        where: m.handle == ^name,
        order_by: [desc: s.inserted_at],
        limit: 1,
        select: s.id
    )
  end

  defp idle!(session), do: until(fn -> (id = session.()) && ended(id) > 0 end)
  defp turns!(name, count), do: until(fn -> ended(session(name)) >= count end)

  defp ended(id),
    do:
      Repo.aggregate(
        from(t in Turn, where: t.session_id == ^id and not is_nil(t.ended_at)),
        :count
      )

  defp until(fun), do: wait(fun, 600) || raise("waited too long")

  defp wait(fun, n) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> Process.sleep(100) && wait(fun, n - 1)
    end
  end
end
