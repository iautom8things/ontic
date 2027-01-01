defmodule Ontic.Fleet.Copies do
  @moduledoc """
  Which linked machines keep the copies of a temporary one
  (ontic.decision.temporary_machine_copies), and what tells them that there is something new.

  The owner sets both sides on /instances, and both are off until then:

    * the switch Temporary on the machine they will delete (`switch/2`,
      `Ontic.Instances.temporary?/0`). `"lifetime": "temporary"` in its instance file counts
      until they use the switch.
    * the box Keep copies in the link to that machine, on the one that stays. It is
      `"accepts_offload": true` in its entry in peers.json
      (`Ontic.Instances.accepts_offload?/1`). It tells the other one so with each
      request and answer (`Ontic.Fleet.Served`).

  A machine keeps only the domains that both entries of the link have.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Preparing, Receipt}
  alias Ontic.Fleet.{Served, Store}
  alias Ontic.{Instances, Repo, Settings}

  @doc """
  The machines that keep the copies of this one, by name, for each domain it serves. A domain
  with no machine has an empty list. Empty on a machine that stays. A machine that is away
  counts, since it is still the one that keeps them.
  """
  @spec keepers() :: %{Served.domain() => [String.t()]}
  def keepers do
    if Instances.temporary?() do
      kept = for peer <- Store.list(), keeps?(peer), do: {peer.name, domains(peer)}

      Map.new(Instances.local_domains(), fn domain ->
        {domain, for({name, domains} <- kept, domain in domains, do: name)}
      end)
    else
      %{}
    end
  end

  @doc """
  The linked machines that have copies of this one and did not say since Ontic started here
  whether they still keep them, such as in the first seconds.
  """
  @spec unheard() :: [String.t()]
  def unheard do
    names = Repo.all(from r in Receipt, where: r.sha256 != "", distinct: true, select: r.keeper)

    for peer <- Store.list(),
        peer.name in names and linked?(peer) and not Served.said_keeps?(peer.name),
        do: peer.name
  end

  @doc "The domains of this temporary machine that no linked machine keeps."
  @spec uncovered() :: [Served.domain()]
  def uncovered, do: for({domain, []} <- keepers(), do: domain)

  @doc """
  Marks this machine as temporary, or not any more. Only the owner can, and no agent's tool
  reaches it. While it is prepared for its end or retired it stays temporary: to end that starts
  work here again, so it takes a tap of its own.
  """
  @spec switch(Ontic.Ledger.actor(), boolean()) ::
          :ok | {:error, :owner_only | String.t() | term()}
  def switch(:owner, on?) when is_boolean(on?) do
    cond do
      not Instances.temporary_machines?() ->
        {:error, "Ontic does not offer temporary machines now."}

      on? ->
        save(on?, 2)

      Preparing.retired() ->
        {:error, "This machine is retired. Tap Keep using it first."}

      Preparing.on?() ->
        {:error,
         "This machine is prepared for teardown. End that first, with the button at the top of this card."}

      true ->
        save(on?, 2)
    end
  end

  def switch(_agent_or_system, _on?), do: {:error, :owner_only}

  # Another change of the settings can land between the read and the write.
  defp save(on?, tries) do
    head = Settings.current(:workspace)

    case Settings.put(:owner, :workspace, "temporary", on?, (head && head.version) || 0) do
      {:error, {:stale, _}} when tries > 1 -> save(on?, tries - 1)
      {:error, why} -> {:error, why}
      _saved -> Settings.Resolve.catch_up()
    end
  end

  @doc "The topic for `:temporary_switched`, when the owner used the switch."
  @spec switch_topic() :: String.t()
  def switch_topic, do: Ontic.Env.test_topic("temporary")

  @doc "Tells pages that the owner used the switch, and keeping machines what there is now."
  @spec switched() :: :ok
  def switched do
    Phoenix.PubSub.broadcast(Ontic.PubSub, switch_topic(), :temporary_switched)
    changed()
  end

  @doc "The topic for `:copies_changed`, when a temporary machine has something new to copy."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("copies")

  @doc "Something that is copied changed here. Says so once the open transaction commits."
  @spec changed() :: :ok
  def changed do
    if Instances.temporary?(),
      do:
        Repo.after_commit(fn ->
          Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), :copies_changed)
        end),
      else: :ok
  end

  @doc "How long a change waits for more before a keeping machine hears of it, in milliseconds."
  @spec quiet_ms() :: pos_integer()
  def quiet_ms, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :quiet_ms, to_timeout(second: 10))

  defp keeps?(peer), do: linked?(peer) and Served.keeps_copies?(peer.name)
  defp linked?(peer), do: peer.enabled or Instances.connects?(peer)

  defp domains(peer), do: Served.both(peer.name, peer.allowed_domains)
end
