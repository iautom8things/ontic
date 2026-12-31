defmodule OnticWeb.AgentLive.History do
  @moduledoc """
  The rows of an agent's version history, newest first: each version's number, time and author
  from its change record, and what it changed (ontic.agents.version_diffs).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Pending, Repo}
  alias Ontic.Agents.Version
  alias Ontic.Ledger.Change

  @type row :: %{n: pos_integer(), at: DateTime.t(), who: String.t(), what: String.t() | nil}

  @doc "How many versions an agent has."
  @spec count(Agents.Agent.t()) :: non_neg_integer()
  def count(agent), do: Repo.aggregate(from(v in Version, where: v.agent_id == ^agent.id), :count)

  @doc """
  At most `size` rows before version `before_n`, or the newest, whether there are more, and the
  `before_n` of the next page. `:from` is the first version of all, and `:named` says of an agent
  whether its name may stand there.
  """
  @spec page(Agents.Agent.t(), pos_integer() | nil, pos_integer(), keyword()) ::
          {[row()], boolean(), pos_integer() | nil}
  def page(agent, before_n, size, opts \\ []) do
    first = opts[:from] || 1

    query =
      from v in Version,
        where: v.agent_id == ^agent.id and v.n >= ^first,
        order_by: [desc: v.n],
        limit: ^(size + 1),
        select: struct(v, [:n, :change_id, :inserted_at])

    query =
      if is_integer(before_n),
        do: from(v in query, where: v.n < ^before_n),
        else: query

    fetched = Repo.all(query)
    versions = Enum.take(fetched, size)
    ids = for %{change_id: "" <> _ = id} <- versions, do: id

    changes =
      if ids == [],
        do: %{},
        else: Map.new(Repo.all(from c in Change, where: c.id in ^ids), &{&1.id, &1})

    names = names(Map.values(changes), opts[:named] || fn _agent -> true end)
    rows = for version <- versions, do: row(version, changes[version.change_id], names)
    last = List.last(versions)

    {rows, length(fetched) > size, if(last, do: last.n, else: before_n)}
  end

  defp names(changes, named?) do
    refs = for %Change{actor_kind: :agent, actor_id: ref} <- changes, do: ref
    for {ref, agent} <- Agents.actors(refs), named?.(agent), into: %{}, do: {ref, agent.name}
  end

  @doc "The row of `version` from its `change`, with the names of agents by what the change recorded."
  @spec row(Version.t(), Change.t() | nil, map()) :: row()
  def row(version, change, names) do
    %{
      n: version.n,
      at: if(change, do: change.at, else: version.inserted_at),
      who: if(change, do: who(change, names), else: "Unknown"),
      what: what(change, version.n == 1)
    }
  end

  # A version's title from its change record: Created, "Restored v3", or
  # the fields it changed, read from rows stored with the agent's name too
  # ("Changed Triage PM: tools" reads "Changed tools"). With no record, no
  # title: the version number beside it says enough.
  defp what(_change, true), do: "Created"
  defp what(nil, _before), do: nil

  defp what(%Change{restores_ref: "agent_versions:" <> ref}, _before),
    do: "Restored v" <> (ref |> String.split(":") |> List.last())

  defp what(%Change{reason: reason}, _before),
    do: Regex.replace(~r/\AChanged .+?: /, reason, "Changed ")

  defp who(%Change{actor_kind: :agent, actor_id: id}, names),
    do: Map.get(names, id, "An agent")

  defp who(%Change{actor_kind: kind, actor_id: id}, _names), do: Pending.who({kind, id})
end
