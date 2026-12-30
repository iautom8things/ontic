defmodule Ontic.Ontology.Sync.Things do
  @moduledoc """
  The merges of two things, the same on all linked machines (ontic.ontology.req.merges_travel).

  `Ontic.Ontology.merge_nodes/4` and `unmerge/2` leave a `ThingMerge` for each project with a
  fact about the thing that goes. Two machines send each other all of a project's
  (`states/1`), join them (`take/2`) and act on them:

    1. `take/2` joins and takes apart what is not one any more. That comes before the facts, so
       a new fact about the old name finds its own thing.
    2. The facts travel.
    3. `settle/1` merges. That comes after the facts, so it moves only what they did not move,
       which is what was written here about the old name.

  The higher count wins. At one count of two merges the project's own thing stays, else the one
  whose name comes first. Where merges lead in a circle, the best one of it stays and its own
  merge is undone, so all machines come to the same. All rows of one thing on a machine say the
  same, whatever project they are of.

  The thing that goes is looked for among the standing ones by its own name only. A project's
  own thing never ends here. A thing that is not here leaves its name as another name on the one
  that stays. When the one that stays is not here, the row waits for it. But when it was a
  project's own on the other machine, it does not wait: such a thing can get another name, and a
  new one with the old name would be a wrong one.
  """
  import Ecto.Query

  require Logger

  alias Ontic.{Ontology, Repo, Secrets}
  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Ontology.Sync.{Landed, ThingMerge}
  alias Ontic.Projects.Project

  @most 5_000
  @max_rev 9_007_199_254_740_991

  ## Written where it happens

  @doc """
  Notes in the caller's transaction that `goes` became part of `stays`, before a project that
  has `goes` as its own takes the other one. `rev` is the count another machine sent, nil for a
  merge that was made here. When the one that goes is a project's own, the project now has the
  other one, so the names are noted the other way round.
  """
  @spec merged!(Node.t(), Node.t(), pos_integer() | nil) :: :ok
  def merged!(%Node{kind_key: "decision"}, _goes, _rev), do: :ok

  def merged!(stays, goes, rev) do
    {to, from} = if owner(goes.id), do: {goes, stays}, else: {stays, goes}
    rows = rows(from.domain, from.kind_key, from.name_key)

    # What another machine said stays as it said it, also when the thing is a part of a third here.
    said = if rev, do: rows, else: []
    rev = rev || next(rows, 1)

    about =
      Repo.all(
        from f in Fact,
          where: f.subject_id in ^[goes.id, from.id] or f.object_node_id in ^[goes.id, from.id],
          where: not is_nil(f.project_id),
          distinct: true,
          select: f.project_id
      )

    ids = Enum.uniq(about ++ Enum.map(rows, & &1.project_id) ++ List.wrap(owner(to.id)))

    for project <- Repo.all(from p in Project, where: p.id in ^ids and p.domain == ^from.domain) do
      put!(
        %{
          project_id: project.id,
          kind_key: from.kind_key,
          goes_key: from.name_key,
          domain: from.domain,
          goes_name: from.name,
          rev: rev,
          acted: rev,
          goes_id: goes.id,
          stays_id: stays.id,
          added: nil
        }
        |> Map.merge(stays(to, project))
        |> Map.merge(said(said, project))
      )
    end

    :ok
  end

  defp said(rows, project) do
    row = Enum.find(rows, &(&1.project_id == project.id)) || seen_from(project, rows)
    Map.take(row || %{}, [:stays_key, :stays_name, :elsewhere])
  end

  @doc """
  Notes in the caller's transaction that the thing `id` stands by itself again. `rev` is the
  count another machine sent, nil when it was taken back here.
  """
  @spec apart!(String.t(), pos_integer() | nil) :: :ok
  def apart!(id, rev \\ nil) do
    # The rows of all projects say the same, so one of them speaks for all.
    with %ThingMerge{} = row <-
           Repo.one(from m in ThingMerge, where: m.goes_id == ^id, limit: 1) do
      rows = rows(row.domain, row.kind_key, row.goes_key)
      act!(row, rev || next(rows, 0), %{goes_id: nil, stays_id: nil, added: nil})
    end

    :ok
  end

  @doc """
  Notes for `project` a merge that was made here before anything of the project named the thing
  that went. Until then nothing said that the merge is the project's.
  """
  @spec note!(Project.t(), String.t(), String.t()) :: :ok
  def note!(project, kind, key) do
    rows = rows(project.domain, kind, key)

    with false <- Enum.any?(rows, &(&1.project_id == project.id)),
         nil <- standing(project.domain, kind, key),
         %Node{} = goes <- merged(project.domain, kind, key),
         rev when rem(rev, 2) == 1 <- if(rows == [], do: 1, else: hd(rows).rev) do
      stays = Repo.get!(Node, goes.merged_into_id)

      put!(
        %{
          project_id: project.id,
          kind_key: kind,
          goes_key: key,
          domain: project.domain,
          goes_name: goes.name,
          rev: rev,
          acted: rev,
          goes_id: goes.id,
          stays_id: stays.id,
          added: nil
        }
        |> Map.merge(stays(stays, project))
      )
    end

    :ok
  end

  defp next(rows, odd) do
    most = rows |> Enum.map(& &1.rev) |> Enum.max(fn -> 0 end)
    if rem(most + 1, 2) == odd, do: most + 1, else: most + 2
  end

  defp owner(node_id),
    do: Repo.one(from p in Project, where: p.node_id == ^node_id, select: p.id, limit: 1)

  # How `project` names the thing that stays.
  defp stays(%Node{id: id}, %Project{node_id: id}),
    do: %{stays_key: nil, stays_name: nil, elsewhere: false}

  defp stays(%Node{} = node, _project),
    do: %{stays_key: node.name_key, stays_name: node.name, elsewhere: owner(node.id) != nil}

  defp stays(%{stays_key: _} = named, _project), do: named

  defp rows(domain, kind, key) do
    Repo.all(
      from m in ThingMerge,
        where: m.domain == ^domain and m.kind_key == ^kind and m.goes_key == ^key,
        order_by: m.project_id
    )
  end

  defp put!(row) do
    Repo.insert!(struct!(ThingMerge, row),
      on_conflict: {:replace_all_except, [:project_id, :kind_key, :goes_key, :goes_name]},
      conflict_target: [:project_id, :kind_key, :goes_key]
    )
  end

  # Every row of this thing says what was done, and at which count.
  defp act!(row, rev, more) do
    Repo.update_all(
      from(m in ThingMerge,
        where:
          m.domain == ^row.domain and m.kind_key == ^row.kind_key and m.goes_key == ^row.goes_key
      ),
      set: Map.to_list(Map.merge(%{rev: rev, acted: rev}, more))
    )

    if rem(rev, 2) == 0, do: followers!(row)
  end

  # What became a part of `row`'s thing can lie with the one that had it here. It goes along.
  defp followers!(row) do
    Repo.update_all(
      from(m in ThingMerge,
        where: m.domain == ^row.domain and m.kind_key == ^row.kind_key,
        where: m.stays_key == ^row.goes_key and m.acted == m.rev and fragment("? % 2 = 1", m.rev)
      ),
      inc: [acted: -1]
    )
  end

  ## For the other machine

  @doc "All merges of `project` as plain JSON maps. One with a secret in a name stays home."
  @spec states(Project.t()) :: [map()]
  def states(project) do
    for row <- open(project) do
      %{
        "kind" => row.kind_key,
        "goes" => row.goes_name,
        "stays" => row.stays_name,
        "elsewhere" => row.elsewhere,
        "rev" => row.rev
      }
    end
  end

  @doc "One digest over what `states/1` gives, without the spelling of a name."
  @spec digest(Project.t()) :: String.t()
  def digest(project) do
    lines = for row <- open(project), do: [row.kind_key, row.goes_key, row.stays_key, row.rev]
    :sha256 |> :crypto.hash(Jason.encode!(Enum.sort(lines))) |> Base.encode16(case: :lower)
  end

  # What may be sent. The names are screened once. join!/2 asks again when the one that stays
  # gets another name.
  defp open(project) do
    rows =
      Repo.all(
        from m in ThingMerge, where: m.project_id == ^project.id and m.domain == ^project.domain
      )

    for row <- rows, not one?(row), screened(row) == false, do: row
  end

  defp screened(%{secret: secret}) when is_boolean(secret), do: secret

  defp screened(row) do
    case Secrets.screen(Enum.join([row.goes_name, row.stays_name], "\n")) do
      {:error, _unfinished} ->
        nil

      said ->
        secret = said != :clean

        Repo.update_all(
          from(m in ThingMerge,
            where: m.project_id == ^row.project_id and m.kind_key == ^row.kind_key,
            where: m.goes_key == ^row.goes_key
          ),
          set: [secret: secret]
        )

        secret
    end
  end

  ## From the other machine

  @doc """
  Joins the `states` of a linked machine with the ones here, and takes apart what is not one any
  more. The order of calls does not matter, and a second time changes nothing.
  """
  @spec take(Project.t(), term()) :: :ok | {:error, String.t()}
  def take(project, states) when is_list(states) and length(states) <= @most do
    came = for state <- states, {:ok, came} <- [parse(state)], do: came

    {:ok, _done} =
      Repo.transaction(fn ->
        Ontology.lock_owner!(project.id)

        for state <- came,
            key <- [state.goes_key, state.stays_key],
            key != nil,
            do: note!(project, state.kind_key, key)

        Enum.each(came, &join!(project, &1))
        circles!(project)
      end)

    for row <- waiting(project), rem(row.rev, 2) == 0, do: part(project, row)
    :ok
  end

  def take(_project, _states), do: {:error, "Send at most #{@most} merges."}

  defp parse(%{"kind" => kind, "goes" => goes, "rev" => rev} = state)
       when is_binary(kind) and kind != "decision" and is_integer(rev) and rev in 1..@max_rev do
    stays = state["stays"]

    if named?(goes) and (stays == nil or named?(stays)) and
         (stays == nil or Node.normalize(stays) != Node.normalize(goes)) do
      {:ok,
       %{
         kind_key: kind,
         goes_key: Node.normalize(goes),
         goes_name: goes,
         stays_key: stays && Node.normalize(stays),
         stays_name: stays,
         elsewhere: stays != nil and state["elsewhere"] == true,
         rev: rev
       }}
    else
      :error
    end
  end

  defp parse(_state), do: :error

  defp named?(name),
    do:
      is_binary(name) and String.valid?(name) and byte_size(name) <= 2_000 and
        Node.normalize(name) != ""

  defp join!(project, came) do
    rows = rows(project.domain, came.kind_key, came.goes_key)
    mine = Enum.find(rows, &(&1.project_id == project.id))
    here = mine || seen_from(project, rows)
    best = if here, do: better(here, came), else: came
    changed? = is_nil(here) or says(best) != says(here)

    if is_nil(mine) or changed? do
      base = Map.take(here || %{}, [:acted, :goes_id, :stays_id, :added])
      # Another one stays at the same count, so what was done here is done anew.
      again? = here && not one?(here) && best.rev == here.rev && best.stays_key != here.stays_key
      again = if again?, do: %{acted: best.rev - 1}, else: %{}
      put!(row(project, came, best) |> Map.merge(base) |> Map.merge(again))
    end

    if changed? do
      to = node_of(project, best)

      for other <- rows, other.project_id != project.id do
        owner = Repo.get!(Project, other.project_id)
        kept = other |> Map.from_struct() |> Map.drop([:__meta__, :secret])
        named = better(other, Map.put(seen(to, best, owner), :goes_key, other.goes_key))
        put!(Map.merge(kept, Map.take(named, [:stays_key, :stays_name, :elsewhere, :rev])))
      end
    end
  end

  defp row(project, came, best) do
    came
    |> Map.take([:kind_key, :goes_key, :goes_name])
    |> Map.merge(Map.take(best, [:stays_key, :stays_name, :elsewhere, :rev]))
    |> Map.merge(%{project_id: project.id, domain: project.domain})
  end

  # Two merges with one count are both merges, as merges are odd. Two that stay apart differ in
  # nothing that counts. So "apart" never has to win over "merged" at one count. A project's own
  # thing wins over one that can end.
  defp better(a, b) do
    cond do
      one?(a) and not one?(b) -> named_as(a, b)
      one?(b) and not one?(a) -> named_as(b, a)
      a.rev != b.rev -> Enum.max_by([a, b], & &1.rev)
      true -> Enum.min_by([a, b], &{&1.stays_key != nil, not &1.elsewhere, &1.stays_key})
    end
  end

  # A project's own thing can have another name on each machine. Where it has the name of the one
  # that goes, both are one thing already. There is nothing to do, and only the count matters.
  defp one?(row), do: row.stays_key == row.goes_key

  # What the other one says, at the higher count of the two.
  defp named_as(one, other), do: %{other | rev: max(one.rev, other.rev)}

  defp says(row), do: Map.take(row, [:rev, :stays_key, :elsewhere])

  # What the rows of other projects say, as this project names it.
  defp seen_from(_project, []), do: nil

  defp seen_from(project, rows) do
    seen =
      for row <- rows do
        owner = Repo.get!(Project, row.project_id)
        Map.merge(Map.from_struct(row), seen(node_of(owner, row), row, project))
      end

    Enum.find(seen, hd(seen), &(not one?(&1)))
  end

  defp seen(node, best, project) do
    named = stays(node || Map.take(best, [:stays_key, :stays_name, :elsewhere]), project)
    elsewhere = named.stays_key != nil and (named.elsewhere or best.elsewhere)
    Map.merge(named, %{elsewhere: elsewhere, rev: best.rev})
  end

  # The thing that stays, for a project whose own one it is.
  defp node_of(project, %{stays_key: nil}), do: Repo.get!(Node, project.node_id)

  defp node_of(project, %{stays_key: key, kind_key: kind}),
    do: standing(project.domain, kind, key)

  # In each circle the thing whose name comes first stays, so its own merge counts as undone. A
  # project's own thing never ends, so what leads to one is in no circle, also when each machine
  # calls it by another name.
  defp circles!(project) do
    into =
      for %{stays_key: "" <> _} = row <-
            Repo.all(from m in ThingMerge, where: m.project_id == ^project.id),
          rem(row.rev, 2) == 1 and not row.elsewhere and not one?(row),
          into: %{},
          do: {{row.kind_key, row.goes_key}, {row.kind_key, row.stays_key}}

    into
    |> Map.keys()
    |> Enum.map(&circle(into, &1, []))
    |> Enum.reject(&(&1 == []))
    |> Enum.uniq()
    |> Enum.each(fn [{kind, key} | _] ->
      rows = rows(project.domain, kind, key)

      for row <- rows do
        Repo.update_all(
          from(m in ThingMerge,
            where: m.project_id == ^row.project_id and m.kind_key == ^kind and m.goes_key == ^key
          ),
          set: [rev: row.rev + 1]
        )
      end
    end)
  end

  defp circle(into, at, seen) do
    case Enum.find_index(seen, &(&1 == at)) do
      nil -> if next = into[at], do: circle(into, next, [at | seen]), else: []
      n -> seen |> Enum.take(n + 1) |> Enum.sort()
    end
  end

  ## Acting on it

  defp waiting(project) do
    Repo.all(
      from m in ThingMerge,
        where: m.project_id == ^project.id and m.acted < m.rev,
        order_by: [m.kind_key, m.goes_key]
    )
  end

  @doc """
  Does here what the merges of `project` say and nobody did yet, once its facts are in. It opens
  no card and asks nothing.
  """
  @spec settle(Project.t()) :: :ok
  def settle(project) do
    # A second time for what followed a thing that went elsewhere in the first.
    if again = settle(project, waiting(project)), do: settle(project, again)
    :ok
  end

  defp settle(project, waiting) do
    for row <- waiting,
        # An earlier one can have done this one too.
        row =
          Repo.get_by(
            ThingMerge,
            Map.take(row, [:project_id, :kind_key, :goes_key]) |> Map.to_list()
          ),
        row.acted < row.rev do
      if rem(row.rev, 2) == 0, do: part(project, row), else: merge(project, row)
    end

    left = waiting(project)
    if left != waiting, do: left
  end

  defp part(project, row) do
    # Without a thing here that went or that stayed, nothing was done.
    said = if row.goes_id || row.stays_id, do: Ontology.take_apart(row), else: :ok
    if said != :ok, do: log(project, row, "could not be taken apart: #{inspect(said)}")
    act!(row, row.rev, %{goes_id: nil, stays_id: nil, added: nil})
  end

  defp merge(project, row) do
    stays = into(project, row)
    before = row.stays_id && survivor(Repo.get(Node, row.stays_id), 20)

    if stays && before && before.id != stays.id do
      Ontology.take_apart(row)
      followers!(row)
      merge(project, stays, %{row | goes_id: nil, stays_id: nil, added: nil})
    else
      merge(project, stays, row)
    end
  end

  defp merge(project, stays, row) do
    goes = standing(row.domain, row.kind_key, row.goes_key)

    cond do
      # Such a thing can have another name by now, and another thing the old one.
      is_nil(stays) and row.elsewhere ->
        act!(row, row.rev, %{})

      is_nil(stays) ->
        :waits

      is_nil(goes) ->
        gone(row, stays)

      goes.id == stays.id ->
        act!(row, row.rev, %{})

      owner(goes.id) != nil ->
        log(project, row, "would end a project's own thing here, so both stay")
        act!(row, row.rev, %{})

      true ->
        with {:error, why} <-
               Ontology.merge_nodes({:system, :fact_sync}, stays.id, goes.id,
                 rev: row.rev,
                 cards: false
               ) do
          log(project, row, "could not be done here: #{inspect(why)}")
          act!(row, row.rev, %{})
        end
    end
  end

  # It is not here, or it is a part of another one already.
  defp gone(row, stays) do
    Ontology.bring_along(row.kind_key, row.goes_key, stays)

    case merged(row.domain, row.kind_key, row.goes_key) do
      %Node{} = goes ->
        act!(row, row.rev, %{goes_id: goes.id, stays_id: goes.merged_into_id})

      nil ->
        act!(row, row.rev, %{stays_id: stays.id, added: Ontology.name_too(stays, row.goes_name)})
    end
  end

  defp into(project, %{stays_key: nil}), do: Repo.get(Node, project.node_id)

  defp into(_project, row) do
    key = {row.kind_key, row.stays_key}

    standing(row.domain, row.kind_key, row.stays_key) ||
      survivor(merged(row.domain, row.kind_key, row.stays_key), 20) ||
      with(
        %{^key => id} <- parts([row.kind_key], [row.stays_key], row.domain),
        do: Repo.get(Node, id),
        else: (_never_here -> nil)
      )
  end

  defp survivor(%Node{merged_into_id: "" <> _ = into}, left) when left > 0,
    do: survivor(Repo.get(Node, into), left - 1)

  defp survivor(node, _left), do: node

  defp standing(domain, kind, key) do
    Repo.one(
      from n in Node,
        where: n.domain == ^domain and n.kind_key == ^kind and n.name_key == ^key,
        where: is_nil(n.retired_at),
        limit: 1
    )
  end

  defp merged(domain, kind, key) do
    Repo.one(
      from n in Node,
        where: n.domain == ^domain and n.kind_key == ^kind and n.name_key == ^key,
        where: not is_nil(n.merged_into_id),
        order_by: [desc: n.retired_at, desc: n.inserted_at],
        limit: 1
    )
  end

  # Names no other project, and nothing of the two things.
  defp log(project, _row, what),
    do: Logger.warning("A merge of two things from a linked machine in #{project.name} #{what}.")

  ## Facts that came about a thing that is part of another one here

  @doc """
  The thing that each of these names is a part of here, by its kind and name, as the merges say.
  It also knows the ones that were never here, and which one counts where two had one name.
  """
  @spec parts([String.t()], [String.t()], :work | :personal) :: %{
          {String.t(), String.t()} => String.t()
        }
  def parts(kinds, names, domain) do
    rows =
      Repo.all(
        from m in ThingMerge,
          where: m.kind_key in ^kinds and m.goes_key in ^names and m.domain == ^domain,
          where: not is_nil(m.stays_id)
      )

    for row <- rows,
        rem(row.rev, 2) == 1 and row.acted == row.rev,
        %Node{retired_at: nil, id: id} <- [survivor(Repo.get(Node, row.stays_id), 20)],
        into: %{},
        do: {{row.kind_key, row.goes_key}, id}
  end

  @doc """
  Those of these kinds and names that went into another thing somewhere, once or now, each with
  the names of what it went into. nil is a project's own thing.
  """
  @spec known([String.t()], [String.t()], :work | :personal) ::
          %{{String.t(), String.t()} => [String.t() | nil]}
  def known(kinds, names, domain) do
    Repo.all(
      from m in ThingMerge,
        where: m.kind_key in ^kinds and m.goes_key in ^names and m.domain == ^domain,
        distinct: true,
        select: {{m.kind_key, m.goes_key}, m.stays_key}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "The facts that came about a thing of this name and stand about another one."
  @spec landed(Node.t()) :: [{Landed.t(), Fact.t()}]
  def landed(%Node{} = thing) do
    Repo.all(
      from l in Landed,
        join: f in Fact,
        on: f.id == l.fact_id,
        join: p in Project,
        on: p.id == f.project_id,
        where: l.kind_key == ^thing.kind_key and l.name_key == ^thing.name_key,
        where: p.domain == ^thing.domain,
        order_by: f.inserted_at,
        select: {l, f}
    )
  end
end
