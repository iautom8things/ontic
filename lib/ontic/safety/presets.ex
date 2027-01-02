defmodule Ontic.Safety.Presets do
  @moduledoc """
  Locked, Standard and Open: the switches of /settings/safety as a bundle
  (ontic.web.shell.req.safety_presets).

  Each preset has a value for the six switches of the machine. Locked also takes back what the
  owner allowed by name to a project, an agent, a link or their own MCP servers, and what they
  allowed for a session or a thread. Standard and Open leave all of that as it is, and no preset
  gives it.

  `plan/1` reads what a preset would change, which is what the owner sees before they confirm.
  `set/2` does no more than that plan. When something changed since, it sets nothing and answers the
  new plan. It sets each switch where that is set anyway, reads everything back, and saves the
  preset's name (`safety_preset`) only once all of it took. Only the owner picks one, and no agent
  has a tool for it.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Agents, Autonomy, OwnServers, Projects, Repo, Safety, Settings, Terminals}
  alias Ontic.Domains.Crossing
  alias Ontic.Fleet.Links
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Safety.{AskFirst, Switches}
  alias Ontic.Sessions.Session

  @type name :: :locked | :standard | :open

  @names [:locked, :standard, :open]

  # Standard is what a fresh install has.
  @standard %{
    free: false,
    ask_first: true,
    terminals: true,
    new_links: true,
    setup_pages: true,
    linked_facts: true
  }

  @values %{
    locked: Map.new(@standard, fn {switch, _on?} -> {switch, false} end),
    standard: @standard,
    open: %{@standard | free: true}
  }

  # What `Ontic.Safety.read/1` calls them.
  @switches [
    ask_first: :ask_first?,
    terminals: :terminals?,
    new_links: :new_links?,
    setup_pages: :setup_pages?,
    linked_facts: :linked_facts?
  ]

  # As they stand on the page.
  @rows ~w(free ask_first post routines domains programs servers terminals
           rights shared new_links setup_pages linked_facts)a

  @typedoc "A project or an agent, and the rows in which the owner allowed it something."
  @type allowed :: %{
          kind: :project | :agent,
          id: String.t(),
          name: String.t(),
          rows: [atom()],
          was: map() | nil,
          version: pos_integer() | nil
        }

  @type work :: {:thread | :worker | :helper | :chat, String.t()}

  @typedoc """
  What a preset changes. `agents` and `work` are those that will ask, or for Open run free. `rest`
  is the work that does so already. What left `work` and is not there has ended by itself.
  """
  @type plan :: %{
          preset: name(),
          agents: [String.t()],
          work: [work()],
          rest: [work()],
          switches: keyword(boolean()),
          codex?: boolean(),
          manage: [String.t()],
          links: %{String.t() => Links.said()},
          strays: [String.t()],
          unread: String.t() | nil,
          allowed: [allowed()],
          servers: [{OwnServers.thing(), String.t() | nil}],
          yes?: boolean(),
          unsaved?: boolean()
        }

  @doc "The presets, from the one that allows least."
  @spec names() :: [name()]
  def names, do: @names

  # Open stands on the page alone.
  @first_run [:standard, :locked]

  @doc "Those the owner picks from when they claim Ontic, the one that is picked first."
  @spec first_run() :: [name()]
  def first_run, do: @first_run

  @doc """
  The settings that say one of those, for `Ontic.Accounts.claim_owner/3` to save with the owner.
  Nothing is there to take back yet, and the agents made later start as they say. None says nothing.
  """
  @spec at_claim(term()) :: {:ok, %{String.t() => term()}} | {:error, :unknown_preset}
  def at_claim(nil), do: {:ok, %{}}

  def at_claim(picked) do
    case Enum.find(@first_run, &(to_string(&1) == picked)) do
      nil ->
        {:error, :unknown_preset}

      preset ->
        switches =
          for {switch, _read} <- @switches, into: %{}, do: {key(switch), value(preset, switch)}

        {:ok, Map.merge(switches, pick(preset))}
    end
  end

  defp key(:terminals), do: "terminals"
  defp key(switch), do: Switches.key(switch)

  @doc "The preset the owner picked, or nil. The switch for how all agents run is none."
  @spec picked() :: name() | nil
  def picked do
    saved = Settings.Resolve.committed()["safety_preset"].value
    Enum.find(@names, &(to_string(&1) == saved))
  end

  @doc "The rows of the page that are not as the picked preset has them, none before a pick."
  @spec differs(Safety.t()) :: [atom()]
  def differs(%{preset: nil}), do: []
  def differs(state), do: Enum.filter(@rows, &differs?(&1, state))

  defp differs?(:free, state), do: free_differs?(state, value(state.preset, :free))

  defp differs?(row, state) when is_map_key(@standard, row),
    do: state[@switches[row]] != value(state.preset, row)

  # Something allowed by name differs from Locked alone.
  defp differs?(row, %{preset: :locked} = state) do
    case row do
      :rights -> state.links_allow?
      :shared -> state.shared != []
      :servers -> state.servers != []
      grant -> state.grants[grant] != []
    end
  end

  defp differs?(_allowed_by_name, _state), do: false

  # Under Open one thread that asks is the owner's pick for that thread, and no difference.
  defp free_differs?(%{free: %{total: 0, others: []}} = state, free?),
    do: state.new_agents == :run_free != free?

  defp free_differs?(%{free: free}, true), do: free.agents < free.total
  defp free_differs?(%{free: free}, false), do: free.agents > 0 or free.others != []

  defp value(preset, switch), do: @values[preset][switch]

  ## The plan

  @doc "What `preset` changes on this machine now."
  @spec plan(name()) :: plan()
  def plan(preset) when preset in @names do
    state = Safety.read()

    %{preset: preset, codex?: state.codex_sandbox?, unsaved?: false}
    |> Map.put(:switches, switches(preset, state))
    |> Map.merge(run(preset, state.who))
    |> Map.merge(taken(preset, state))
  end

  defp switches(preset, state) do
    for {switch, key} <- @switches,
        state[key] != value(preset, switch),
        do: {switch, value(preset, switch)}
  end

  defp run(:open, %{ask: []} = who), do: %{agents: [], work: [], rest: who.free_work}
  defp run(:open, who), do: %{agents: who.ask, work: who.ask_work, rest: who.free_work}

  defp run(_asks, who),
    do: %{agents: who.free, work: who.free_work ++ let_through(who), rest: who.ask_work}

  # A live session that the gate lets run free though its agent or thread asks.
  defp let_through(who) do
    live =
      Repo.all(
        from s in Session, where: s.kind in [:chat, :worker, :helper] and s.status != :ended
      )

    for(session <- live, AskFirst.runs_free?(session), do: work(session))
    |> Enum.uniq()
    |> Enum.reject(fn
      {:chat, agent_id} -> agent_id in who.free
      work -> work in who.free_work
    end)
  end

  defp work(%Session{kind: :helper, id: id}), do: {:helper, id}
  defp work(%Session{kind: :worker, ticket_ref: ref}), do: {:worker, ref}
  defp work(%Session{thread_id: nil, agent_id: id}), do: {:chat, id}
  defp work(%Session{thread_id: id}), do: {:thread, id}

  defp taken(:locked, state) do
    {links, unread} =
      case Links.said() do
        {:ok, said} -> {Map.reject(said, fn {_name, said} -> Links.nothing?(said) end), nil}
        {:error, why} -> {%{}, why}
      end

    %{
      links: links,
      unread: unread,
      manage: for(link <- state.links, :manage in link.rights, do: link.name),
      strays: Links.strays(),
      allowed: allowed(),
      servers: Enum.map(OwnServers.picked_on(), &{&1, name(&1)}),
      yes?: Rows.any_allowed?() or Crossing.any_agreed?()
    }
  end

  defp taken(_keeps, _state),
    do: %{links: %{}, unread: nil, manage: [], strays: [], allowed: [], servers: [], yes?: false}

  # Archived ones too, since they would come back with what they were allowed.
  defp allowed do
    agents = Agents.list(include_archived: true)
    versions = Agents.current_versions(agents)

    projects =
      for p <- Projects.list(as: :owner, include_archived: true),
          do: %{kind: :project, id: p.id, name: p.name, was: p.autonomy, version: nil}

    agents =
      for %{id: id} = a <- agents,
          do: %{
            kind: :agent,
            id: id,
            name: a.name,
            was: versions[id].autonomy,
            version: a.version
          }

    for one <- projects ++ agents, rows = rows(one.was), rows != [], do: Map.put(one, :rows, rows)
  end

  defp rows(autonomy) do
    given = Autonomy.normalize(autonomy)
    for {row, keys} <- keys(), Enum.any?(keys, &(given[&1] == true)), do: row
  end

  defp keys, do: [{:shared, ["linked_messages"]} | Safety.grant_keys()]

  defp name({:agent, id}) do
    with %{name: name} <- Agents.get(id), do: name
  end

  defp name(_all_or_work), do: nil

  @doc "Whether `plan` changes nothing and takes nothing back."
  @spec nothing?(plan()) :: boolean()
  def nothing?(plan) do
    plan.agents == [] and plan.work == [] and plan.switches == [] and plan.unread == nil and
      not takes_back?(plan)
  end

  @doc "Whether `plan` takes back something the owner allowed."
  @spec takes_back?(plan()) :: boolean()
  def takes_back?(plan) do
    plan.links != %{} or plan.strays != [] or plan.allowed != [] or plan.servers != [] or
      plan.yes?
  end

  # Work that ended by itself is no change, and neither is a yes that ended with its session.
  defp same?(shown, now) do
    gone = shown.work -- now.work

    comparable(shown) == comparable(now) and now.work -- shown.work == [] and
      not Enum.any?(gone, &(&1 in now.rest)) and (shown.yes? or not now.yes?)
  end

  defp comparable(plan) do
    {plan.switches, plan.links, plan.strays, plan.unread, Enum.sort(plan.agents),
     Enum.sort(for {thing, _name} <- plan.servers, do: thing),
     Map.new(plan.allowed, &{{&1.kind, &1.id}, &1.rows})}
  end

  ## Setting it

  @doc """
  Sets the preset of `shown`, the plan the owner confirmed. `{:changed, plan}` says that it was not
  the list any more and holds what is to do now. Nothing is set then, but what was taken back before
  a later one turned out to have changed stays so. `{:left, plan}` holds what did not take.
  """
  @spec set(Ontic.Ledger.actor(), plan()) ::
          :ok | {:changed, plan()} | {:left, plan()} | {:error, :owner_only}
  def set(:owner, %{preset: preset} = shown) do
    now = plan(preset)

    if same?(shown, now) and take_back(now) == :ok do
      switch(now)
      read_back(preset)
    else
      {:changed, plan(preset)}
    end
  end

  def set(_agent_or_system, _shown), do: {:error, :owner_only}

  # Each one checks that it is still as planned in the step that writes it, and the first that is
  # not stops the rest.
  defp take_back(plan) do
    steps =
      for({name, said} <- plan.links, do: {:link, fn -> Links.take_back(name, said) end}) ++
        for(name <- plan.strays, do: {:key, fn -> Links.put_away(name) end}) ++
        for(one <- plan.allowed, do: {one.kind, fn -> take_autonomy(one) end}) ++
        for {thing, _name} <- plan.servers,
            do: {:pick, fn -> OwnServers.set(:owner, thing, nil, was: true) end}

    if Enum.any?(steps, &changed?/1) do
      :changed
    else
      # Also with no yes in the plan: a caution that waits would let an older message count as one.
      if plan.preset == :locked, do: take_yes_back()
      :ok
    end
  end

  defp take_yes_back do
    :ok = Rows.take_allowed_back()
    :ok = Crossing.take_back()
  end

  # One that fails for another reason is named once all is read back.
  defp changed?({what, step}) do
    case step.() do
      {:error, :changed} ->
        true

      {:error, {:stale, _version}} ->
        true

      {:error, _why} ->
        Logger.warning("Could not take back what one #{what} allows")
        false

      _taken ->
        false
    end
  end

  defp take_autonomy(%{was: was} = one) do
    keys = Enum.flat_map(keys(), &elem(&1, 1))

    kept =
      was |> Autonomy.normalize() |> Map.reject(fn {key, on} -> on == true and key in keys end)

    case one.kind do
      :project -> Projects.update_autonomy(:owner, one.id, kept, was: was)
      :agent -> Agents.update(:owner, one.id, %{autonomy: kept}, one.version)
    end
  end

  # What an agent may start goes first, so none starts a free one meanwhile.
  defp switch(plan) do
    for {name, on?} <- plan.switches do
      if name == :terminals,
        do: Terminals.switch(:owner, on?),
        else: Switches.switch(:owner, name, on?)
    end

    free? = value(plan.preset, :free)

    # Where all that is open asks, what is archived or ended can still be set to run free.
    if not free? or plan.agents != [], do: AskFirst.switch(:owner, free?)
  end

  defp read_back(preset) do
    left = plan(preset)

    cond do
      not nothing?(left) ->
        {:left, left}

      save(preset) == :ok ->
        Switches.tell(:preset, true)
        :ok

      true ->
        {:left, %{left | unsaved?: true}}
    end
  end

  # New agents start as `permission` says from now on (`Ontic.Safety.AskFirst.default/1`).
  defp save(preset), do: Settings.put_now(:owner, pick(preset))

  defp pick(preset) do
    permission = if value(preset, :free), do: "run_free", else: "ask"
    %{"permission" => permission, "safety_preset" => to_string(preset)}
  end
end
