defmodule Ontic.Fleet.Served do
  @moduledoc """
  Which domains go over a link whose two entries differ (ontic.domains.req.uneven_link).

  Each machine lists in its own peers.json what the other one may see there. The two say so to
  each other in the header `x-ontic-serves`, on every request and every answer, and
  a table of its own keeps what a machine said last. Agents' tools read it,
  so it holds names and domains and nothing of how a machine is reached
  (ontic.tools.agent_key_only). `Ontic.Fleet.Store` owns the table.

    * What agents do goes by the domains that both entries have (`for_agents/1`): messages,
      lists, facts, starts, swarms and events, in both directions.
    * The owner's pages go by what the machine that answers allows (`Ontic.Fleet.Shown`).
    * What a machine shows of itself on the owner's pages elsewhere goes by its own entry.

  The header `x-ontic-keeps-copies` goes the same way. It says whether the machine that sends it
  keeps copies for the other one (`Ontic.Fleet.Copies`). One that has said nothing keeps none.
  `x-ontic-temporary` says whether the machine that sends it is temporary.

  A machine that has said nothing of its domains, as an older Ontic does, counts as if its entry were the
  same as the one here. What it says only takes away from what agents get.
  """
  alias Ontic.Instances

  @table :ontic_fleet_served
  @header "x-ontic-serves"
  @keeps "x-ontic-keeps-copies"
  @temporary "x-ontic-temporary"
  @domains %{"work" => :work, "personal" => :personal}

  @type domain :: :work | :personal

  @doc "The header that tells the machine `name` what its entry here allows and whether this one keeps its copies, or none when it has no entry."
  @spec headers(String.t()) :: [{String.t(), String.t()}]
  def headers(name) do
    case own(name) do
      nil ->
        []

      domains ->
        [
          {@header, Enum.map_join(domains, ",", &Atom.to_string/1)},
          {@keeps, if(Instances.accepts_offload?(name), do: "yes", else: "no")},
          {@temporary, if(Instances.temporary?(), do: "yes", else: "no")}
        ]
    end
  end

  @doc "Keeps what the machine `name` said in `values`, its header of a request or an answer."
  @spec learn(String.t(), [String.t()]) :: :ok
  def learn(name, [value]) do
    said = value |> String.split(",") |> Enum.map(&@domains[String.trim(&1)])

    if nil not in said, do: :ets.insert(@table, {{scope(), name}, said})
    :ok
  end

  def learn(_name, _none), do: :ok

  @doc "Keeps whether the machine `name` said in `values`, its header, that it keeps copies for this one."
  @spec learn_keeps(String.t(), [String.t()]) :: :ok
  def learn_keeps(name, [word]) when word in ["yes", "no"] do
    :ets.insert(@table, {{scope(), {:keeps, name}}, word == "yes"})
    :ok
  end

  def learn_keeps(_name, _none), do: :ok

  @doc "Keeps whether the machine `name` said in `values`, its header, that it is temporary."
  @spec learn_temporary(String.t(), [String.t()]) :: :ok
  def learn_temporary(name, [word]) when word in ["yes", "no"] do
    :ets.insert(@table, {{scope(), {:temporary, name}}, word == "yes"})
    :ok
  end

  def learn_temporary(_name, _none), do: :ok

  @doc "Whether the machine `name` said last that it is temporary."
  @spec temporary?(String.t()) :: boolean()
  def temporary?(name),
    do: match?([{_key, true}], :ets.lookup(@table, {scope(), {:temporary, name}}))

  @doc "Whether the machine `name` said last that it keeps copies for this one."
  @spec keeps_copies?(String.t()) :: boolean()
  def keeps_copies?(name),
    do: match?([{_key, true}], :ets.lookup(@table, {scope(), {:keeps, name}}))

  @doc "Whether the machine `name` said since Ontic started if it keeps copies for this one."
  @spec said_keeps?(String.t()) :: boolean()
  def said_keeps?(name), do: :ets.member(@table, {scope(), {:keeps, name}})

  @doc "Forgets what the machine `name` said."
  @spec forget(String.t()) :: :ok
  def forget(name) do
    :ets.delete(@table, {scope(), name})
    :ets.delete(@table, {scope(), {:keeps, name}})
    :ets.delete(@table, {scope(), {:temporary, name}})
    :ok
  end

  @doc """
  What the machine `name` said last that its entry allows, or nil. While Ontic starts, others
  ask before `Ontic.Fleet.Store` made the `table`, and then no machine has said anything.
  """
  @spec theirs(String.t(), atom()) :: [domain()] | nil
  def theirs(name, table \\ @table) do
    with true <- :ets.whereis(table) != :undefined,
         [{_key, domains}] <- :ets.lookup(table, {scope(), name}),
         do: domains,
         else: (_nothing_said -> nil)
  end

  @doc "`domains`, which the entry of `name` here has, without those that its own entry lacks."
  @spec both(String.t(), [domain()]) :: [domain()]
  def both(name, domains) do
    case theirs(name) do
      nil -> domains
      theirs -> Enum.filter(domains, &(&1 in theirs))
    end
  end

  @doc "`peer` with the domains that agents go by."
  @spec for_agents(peer) :: peer when peer: map()
  def for_agents(%{name: name, allowed_domains: domains} = peer),
    do: %{peer | allowed_domains: both(name, domains)}

  @doc "The one domain that agents have over the link to `name`, as `Ontic.Instances.only_domain/1`."
  @spec only_domain(String.t()) :: domain() | nil
  def only_domain(name) do
    case own(name) do
      nil -> nil
      domains -> with([only] <- both(name, domains), do: only, else: (_both_or_none -> nil))
    end
  end

  defp own(name) do
    with {:ok, %{peers: peers}} <- Instances.read_peers(),
         %{allowed_domains: domains} <- Enum.find(peers, &(&1.name == name)),
         do: domains,
         else: (_unlisted -> nil)
  end

  # As `Ontic.Fleet.Store`: each async test has its own.
  defp scope, do: Ontic.Env.async_owner() || :global
end
