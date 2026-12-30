defmodule Ontic.RestartEvents do
  # The two stages of test/restart/machine.exs in which Ontic is killed while an event wakes
  # its agent. With RESTART_HANDED the agent has read it, and only the note of that is missing.
  #
  # "events" gets there and prints WORKING. "events_again" boots as after an update, reads the
  # same events again, and prints "STATUS {...}" with how often each message was read.
  import Ecto.Query

  alias Ontic.{Events, Repo, RestartOrders, Runtime}
  alias Ontic.Events.{Deliveries, Delivery, Match}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.{Session, Turn}

  defmodule Harbor do
    # A service that always answers with the one event in its file.
    @behaviour Ontic.Events.Provider

    @impl true
    def accounts(_domain), do: [%{workspace: "home", login: "robin"}]

    @impl true
    def fields, do: []

    @impl true
    def read(_account, _wanted, _cursor) do
      events =
        for key <- File.read!(Application.fetch_env!(:ontic, __MODULE__)) |> String.split(),
            do: %{key: key, at: DateTime.utc_now(), kind: "message.created", subject: "thread-1"}

      {:ok, %{events: events, cursor: %{}, more?: false}}
    end
  end

  def stage?(stage), do: stage in ~w(events events_again)
  def queues, do: RestartOrders.queues()
  def pass_time(_stage), do: :ok

  def config(dir) do
    RestartOrders.config(dir)
    file = Path.join(dir, "harbor")
    File.write!(file, "", [:append])
    Application.put_env(:ontic, Harbor, file)
    Application.put_env(:ontic, Ontic.Events, providers: %{"harbor" => Harbor})
  end

  def run("events", dir) do
    thread = RestartOrders.garden!(dir)
    {:ok, id} = Runtime.start_session(thread.agent_id, thread_id: thread.id)
    :ok = Runtime.send_message(id, Ecto.UUID.generate(), "Plan the garden.")
    until(fn -> ended() == 1 end)

    domain = Ontic.ThreadGroups.domain({:thread, thread.id}) || :work
    {:ok, _source} = Events.connect("harbor", %{workspace: "home", login: "robin"}, domain)

    {:ok, %{source_id: source}} =
      Events.subscribe(Repo.get!(Session, id), %{"provider" => "harbor"})

    until(fn -> Repo.exists?(from s in Events.Subscription, where: s.status == :active) end)

    # The kill comes while the queue hands this one over.
    :ok = Oban.pause_queue(queue: :delivery)
    Process.sleep(500)
    File.write!(Path.join(dir, "harbor"), "a")
    until(fn -> Events.read(source) == :ok end)
    now = DateTime.utc_now()
    Repo.update_all(Delivery, set: [due_at: now])
    if System.get_env("RESTART_HANDED") == "true", do: hand_over!()

    Repo.update_all(
      from(j in Oban.Job, where: j.worker == "Ontic.Jobs.EventWake"),
      set: [state: "executing", attempt: 1, attempted_at: now]
    )

    IO.puts("WORKING")
    Process.sleep(:infinity)
  end

  def run("events_again", _dir) do
    until(fn -> Runtime.Recovery.ready?() end)
    settled? = wait(fn -> not Repo.exists?(open()) end, 300)
    until(fn -> not Repo.exists?(from t in Turn, where: is_nil(t.ended_at)) end)

    # A second copy would come from another read, a sweep or a late job.
    %{id: source} = Repo.one!(Events.Source)
    until(fn -> Events.read(source) == :ok end)
    Ontic.Jobs.ReliabilitySweep.run()
    Process.sleep(2_000)

    status = %{
      settled: settled?,
      deliveries: Repo.all(from d in Delivery, select: d.status),
      matches: Repo.aggregate(Match, :count),
      noted: Repo.exists?(from t in Turn, join: d in Delivery, on: d.turn_id == t.id),
      read:
        Repo.aggregate(
          from(r in Inbox.Row, where: r.via == "events" and not is_nil(r.delivered_at)),
          :count
        )
    }

    IO.puts("STATUS " <> Jason.encode!(status))
    System.halt(0)
  end

  defp open, do: from(d in Delivery, where: d.status in [:waiting, :sending])

  defp hand_over! do
    %{id: id} = Repo.one!(open())
    :ok = Deliveries.deliver(id)
    until(fn -> ended() == 2 end)
    Repo.update_all(Delivery, set: [status: :sending])
  end

  defp ended, do: Repo.aggregate(from(t in Turn, where: not is_nil(t.ended_at)), :count)
  defp until(fun), do: wait(fun, 600) || raise("waited too long")

  defp wait(fun, n) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> Process.sleep(100) && wait(fun, n - 1)
    end
  end
end
