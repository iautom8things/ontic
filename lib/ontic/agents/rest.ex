defmodule Ontic.Agents.Rest do
  @moduledoc """
  The owner uses the chief of staff of another machine, and the one here rests
  (ontic.agents.chief_rest).

  Only the owner's tap starts it (`start/3`). The chief is archived, so it leaves the lists. Its
  routines, watches and event subscriptions pause, and `agents.rest` keeps the machine and the
  ids of what paused. `Ontic.Agents.unarchive/2` ends it: what the tap paused goes on, and
  what was paused before stays paused.

  While it rests, `Ontic.Runtime` starts no session of it, and a message to it is answered with
  `refusal/1`. An answer of the owner and a promise that falls due wait until it is back.
  Nothing is sent to the other machine.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, CommandRoutines, Events, Instances, Ledger, Repo, Runtime, Schedules}
  alias Ontic.Agents.Agent
  alias Ontic.CommandRoutines.Routine
  alias Ontic.Events.Subscription
  alias Ontic.Fleet.{Asked, Served, Store}
  alias Ontic.Holds.{Hold, Notify}
  alias Ontic.Jobs.PromiseWake
  alias Ontic.Schedules.Schedule
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Watches
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Promise

  @slug "chief-of-staff"
  @note "Its chief of staff rests"

  @type held :: %{
          schedules: [Schedule.t()],
          commands: [Routine.t()],
          watches: [Watch.t()],
          events: [Subscription.t()],
          promises: [Promise.t()],
          questions: non_neg_integer()
        }

  @doc """
  The linked machines that say they have a chief of staff, also one that is off now. One that only
  connects here and lets no snapshot be read is asked (`Ontic.Fleet.Asked`), all at once, so this
  can wait 5 seconds.
  """
  @spec machines() :: [%{name: String.t(), online?: boolean()}]
  def machines do
    Store.list()
    |> Task.async_stream(&asked/1, timeout: :infinity)
    |> Enum.flat_map(fn {:ok, peer} ->
      if says(peer) == true,
        do: [%{name: peer.name, online?: peer.status == :online}],
        else: []
    end)
  end

  @doc """
  Whether the machine `name` has no chief of staff at work. One that only connects here and says
  nothing now, as while it sleeps, is not taken for one without.
  """
  @spec gone?(String.t()) :: boolean()
  def gone?(name) do
    case Store.get(name) do
      nil ->
        true

      peer ->
        says = peer |> asked() |> says()
        says == false or (says == nil and not Instances.connects?(peer))
    end
  end

  defp asked(peer) do
    case Served.for_agents(peer).allowed_domains do
      [domain | _] -> Asked.peer(peer, domain)
      [] -> peer
    end
  end

  defp says(%{enabled: true, snapshot: %{"capabilities" => %{"chief_here" => here?}}}), do: here?
  defp says(_peer), do: nil

  @doc "Whether this machine has a chief of staff that works, which linked machines are told."
  @spec here?() :: boolean()
  def here?, do: match?(%Agent{kind: :chat, archived_at: nil}, Agents.get(@slug))

  @doc "Whether `agent` is the chief of staff, the one agent that can rest."
  @spec chief?(Agent.t() | nil) :: boolean()
  def chief?(%Agent{slug: @slug, kind: :chat}), do: true
  def chief?(_agent), do: false

  @doc "The machine whose chief of staff the owner uses in place of `agent`, or nil."
  @spec machine(Agent.t() | nil) :: String.t() | nil
  def machine(%Agent{archived_at: %DateTime{}, rest: %{"machine" => machine}}), do: machine
  def machine(_agent), do: nil

  @doc "Whether the agent `target` leads to rests. A target is one of a watch, or an agent's id."
  @spec resting?(Watches.target() | String.t() | nil) :: boolean()
  def resting?({:thread, id}) when is_binary(id) do
    case Repo.get(Thread, id) do
      %Thread{agent_id: agent_id} -> resting?(agent_id)
      nil -> false
    end
  end

  def resting?({:agent, id}), do: resting?(id)
  def resting?(id) when is_binary(id), do: machine(Agents.get(id)) != nil
  def resting?(_worker_or_none), do: false

  @doc "Why `agent` takes no work here."
  @spec refusal(Agent.t()) :: String.t()
  # copy: owner
  def refusal(%Agent{} = agent),
    do:
      "#{agent.name} on #{Instances.name()} rests. The one on #{machine(agent)} is used instead."

  @doc "What an agent reads that wrote to `agent` while it rests."
  @spec answer(Agent.t()) :: String.t()
  # copy: agent
  def answer(%Agent{} = agent) do
    there = machine(agent)

    # The other machine decides, by the rule of ontic.domains.req.chief_messages.
    only =
      if Ontic.Fleet.Served.only_domain(there) == :work,
        do: " That link is for work, so it takes a message there only from an agent it wrote to.",
        else: ""

    "#{refusal(agent)} Your message was not delivered. Write to #{there}/#{@slug}.#{only}"
  end

  @doc "What `agent` has going: what would pause with it, its open promises and questions."
  @spec holds(Agent.t()) :: held()
  def holds(%Agent{} = agent) do
    {threads, targets} = places(agent)

    %{
      schedules:
        Repo.all(
          from s in Schedule,
            where: s.agent_id == ^agent.id and s.enabled and is_nil(s.deleted_at),
            order_by: [asc: s.inserted_at]
        ),
      # Without a time it runs only when somebody starts it, so there is nothing to pause.
      commands:
        Repo.all(
          from r in Routine,
            where: r.agent_id == ^agent.id and r.enabled and is_nil(r.deleted_at),
            where: not is_nil(r.cron),
            order_by: [asc: r.inserted_at]
        ),
      watches:
        Repo.all(
          from w in Watch,
            where: w.status == :active and w.target_type in [:agent, :thread],
            where: w.target_id in ^targets,
            order_by: [asc: w.inserted_at]
        ),
      events:
        Repo.all(
          from s in Subscription,
            where: s.status in [:starting, :active] and s.target_type in [:agent, :thread],
            where: s.target_id in ^targets,
            order_by: [asc: s.inserted_at],
            preload: :source
        ),
      promises:
        Repo.all(
          from p in Promise,
            where: p.status in [:open, :blocked],
            where: p.agent_id == ^agent.id or p.thread_id in ^threads,
            order_by: [asc: p.inserted_at]
        ),
      questions:
        Repo.aggregate(
          from(h in Hold, where: ^Hold.waiting(), where: h.agent_id == ^agent.id),
          :count
        )
    }
  end

  defp places(agent) do
    threads = Repo.all(from t in Thread, where: t.agent_id == ^agent.id, select: t.id)
    {threads, [agent.id | threads]}
  end

  @doc "What paused with `agent` and is still there, in the shape of `holds/1`."
  @spec paused(Agent.t()) :: %{
          schedules: [Schedule.t()],
          commands: [Routine.t()],
          watches: [Watch.t()],
          events: [Subscription.t()]
        }
  def paused(%Agent{rest: rest}) do
    %{
      schedules:
        Repo.all(
          from s in Schedule,
            where: s.id in ^ids(rest, "schedules") and not s.enabled and is_nil(s.deleted_at),
            order_by: [asc: s.inserted_at]
        ),
      commands:
        Repo.all(
          from r in Routine,
            where: r.id in ^ids(rest, "commands") and not r.enabled and is_nil(r.deleted_at),
            order_by: [asc: r.inserted_at]
        ),
      watches:
        Repo.all(
          from w in Watch,
            where: w.id in ^ids(rest, "watches") and w.status == :paused,
            order_by: [asc: w.inserted_at]
        ),
      events:
        Repo.all(
          from s in Subscription,
            where: s.id in ^ids(rest, "events") and s.status == :paused,
            order_by: [asc: s.inserted_at],
            preload: :source
        )
    }
  end

  @doc "The ids of the watches that paused with a resting chief. Home asks nothing about them."
  @spec paused_watches() :: [String.t()]
  def paused_watches do
    chief = Agents.get(@slug)
    if machine(chief), do: ids(chief.rest, "watches"), else: []
  end

  @doc "Marks the holds of a chief that rests, so their cards say when it reads the answer."
  @spec mark([Hold.t()]) :: [Hold.t()]
  def mark([]), do: []

  def mark(holds) do
    chief = Agents.get(@slug)

    if machine(chief),
      do: Enum.map(holds, &%{&1 | resting: &1.agent_id == chief.id}),
      else: holds
  end

  defp ids(rest, key), do: Map.get(rest || %{}, key, [])

  @doc """
  Lets `agent` rest while the owner uses the chief of staff on `machine`. A turn that runs now
  goes on to its end, and then the session ends.
  """
  @spec start(Ledger.actor(), Agent.t(), String.t()) :: {:ok, Agent.t()} | {:error, String.t()}
  def start(actor, %Agent{id: id}, machine) do
    agent = Repo.get(Agent, id)

    cond do
      not owner?(actor) ->
        {:error, "Only the owner can do this."}

      not chief?(agent) or agent.archived_at != nil ->
        {:error, "This agent does not work here now. Reload the page."}

      machine not in Enum.map(machines(), & &1.name) ->
        {:error, "#{machine} has no Chief of staff now."}

      true ->
        put_to_rest(actor, agent, machine)
    end
  end

  defp owner?(:owner), do: true
  defp owner?({:owner, _from}), do: true
  defp owner?(_actor), do: false

  defp put_to_rest(actor, agent, machine) do
    result =
      Ledger.transact(
        actor,
        "The chief of staff on #{machine} is used in place of #{agent.name}",
        fn _change ->
          held = holds(agent)
          pause(held)

          agent
          |> Ecto.Changeset.change(
            archived_at: DateTime.utc_now(),
            rest: %{
              "machine" => machine,
              "schedules" => Enum.map(held.schedules, & &1.id),
              "commands" => Enum.map(held.commands, & &1.id),
              "watches" => Enum.map(held.watches, & &1.id),
              "events" => Enum.map(held.events, & &1.id)
            }
          )
          |> Repo.update()
        end,
        screen_reason: false
      )

    with {:ok, {_change, rested}} <- result do
      end_sessions(rested)
      tell(rested)
      {:ok, rested}
    else
      {:error, _reason} -> {:error, "That did not work, and nothing changed. Try again."}
    end
  end

  defp pause(held) do
    for schedule <- held.schedules, do: {:ok, _} = Schedules.set_enabled(schedule, false)

    for routine <- held.commands,
        do: {:ok, _} = CommandRoutines.set_enabled(routine, false, note: @note)

    for s <- held.events, do: {:ok, _} = Events.pause({s.target_type, s.target_id}, s.id)

    ids = Enum.map(held.watches, & &1.id)

    Repo.update_all(from(w in Watch, where: w.id in ^ids and w.status == :active),
      set: [status: :paused, updated_at: DateTime.utc_now()]
    )

    if ids != [], do: Watches.cancel_jobs(ids)
    :ok
  end

  defp end_sessions(agent) do
    for id <-
          Repo.all(
            from s in Session,
              where: s.agent_id == ^agent.id and s.kind == :chat and s.status != :ended,
              select: s.id
          ),
        do: Runtime.restart_session(id)

    :ok
  end

  @doc """
  Starts again what paused with `agent`, inside the transaction of `Ontic.Agents.unarchive/2`.
  What the owner started, stopped or deleted since stays as they left it.
  """
  @spec go_on(Agent.t(), DateTime.t()) :: :ok
  def go_on(agent, now \\ DateTime.utc_now())
  def go_on(%Agent{rest: nil}, _now), do: :ok

  def go_on(%Agent{} = agent, now) do
    paused = paused(agent)
    for schedule <- paused.schedules, do: {:ok, _} = Schedules.set_enabled(schedule, true, now)

    for routine <- paused.commands,
        do: {:ok, _} = CommandRoutines.set_enabled(routine, true, now: now)

    # One whose source is gone ends here with its reason, as it does on the page.
    for s <- paused.events, do: Events.resume({s.target_type, s.target_id}, s.id)
    for watch <- paused.watches, do: go_on_watching(watch, now)
    hear(agent, now)
  end

  # What waited for it runs now: a watch that its last turn set, a promise that fell due and an
  # answer of the owner. Each waits in a job of its own.
  defp hear(agent, now) do
    held = holds(agent)

    for %{next_run_at: at} = watch when at != nil <- held.watches,
        DateTime.compare(at, now) != :gt,
        do: {:ok, _job} = Watches.schedule(watch, now)

    for promise <- held.promises, do: PromiseWake.schedule(promise, now)

    jobs =
      for %{args: %{"session_id" => id}} = job <- answers(),
          match?(%Session{agent_id: agent_id} when agent_id == agent.id, Repo.get(Session, id)),
          do: job.id

    Repo.update_all(from(j in Oban.Job, where: j.id in ^jobs), set: [scheduled_at: now])
    :ok
  end

  # An answer whose seconds to take it back still run was not tried yet, and keeps them.
  defp answers do
    Repo.all(
      from j in Oban.Job,
        where: j.worker == ^inspect(Notify) and j.state == "scheduled",
        where: not is_nil(j.attempted_at)
    )
  end

  # A timer that fell due meanwhile runs now, also past its end, as every timer does. A
  # repeating watch past its end is over, and its tick says so.
  defp go_on_watching(watch, now) do
    at = Enum.max([watch.next_run_at || now, now], DateTime)

    watch =
      watch |> Ecto.Changeset.change(status: :active, next_run_at: at) |> Repo.update!()

    {:ok, _job} = Watches.schedule(watch, at)
  end

  @doc "Tells the pages that the watches and what Home lists changed."
  @spec tell(Agent.t()) :: :ok
  def tell(%Agent{id: id, slug: slug}) do
    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.Agents.Presence.topic(),
      {:thread_changed, {:chat, slug}}
    )

    Watches.broadcast({:agent, id})
    Ontic.Attention.broadcast()
    :ok
  end
end
