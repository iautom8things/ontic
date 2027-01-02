defmodule Ontic.Ontology.Sync.Intake do
  @moduledoc """
  Writes the facts that came from a linked machine (`Ontic.Ontology.Sync.import/3`).

  Each portion is one short transaction, since SQLite has one writer. What is new here goes
  in without a history row, and its receipt names it. A fact that was here already keeps its
  history. Links come after all facts of the portion are in, so a fact may name one that
  comes later in it, and one that comes with a later portion waits in `fact_sync_waiting`.
  """
  import Ecto.Query

  alias Ontic.{Instances, Ledger, Ontology, Pending, Repo}
  alias Ontic.Ontology.{Conflict, Derivation, Fact, FactSource, Kind, LinkKind, Node, Source}

  alias Ontic.Ontology.Sync.{
    Landed,
    Merge,
    Receipt,
    Refused,
    Rows,
    Said,
    Things,
    Vocabulary,
    Waiting
  }

  alias Ontic.Projects.Project
  alias Ontic.Repo.Dialect
  alias Ontic.Safety.Switches

  require Dialect

  @actor {:system, :fact_sync}
  @portion 100

  # What makes a statement: one stands only once.
  @slot [:subject_id, :predicate, :object_key]
  @ends [{"subject", :subject_id}, {"object", :object_node_id}]

  # `refused` holds `{id, reason, mark here}` of each fact until the end.
  @nothing %{new: 0, changed: 0, same: 0, refused: []}

  @doc "See `Ontic.Ontology.Sync.import/3`."
  def run(%Project{} = project, machine, rows) do
    marks = for %{"id" => id, "mark" => mark} <- rows, is_binary(mark), into: %{}, do: {id, mark}
    {parsed, refused} = parse(project, machine, rows)

    result =
      parsed
      |> Enum.chunk_every(@portion)
      |> Enum.reduce_while({:ok, %{@nothing | refused: refused}}, fn portion, {:ok, sum} ->
        case portion(project, machine, portion) do
          {:ok, done} -> {:cont, {:ok, add(sum, done)}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with {:ok, done} <- result do
      refusals =
        for {id, reason, here} <- done.refused, mark = marks[id] do
          %{fact_id: id, mark: mark, here: here, reason: reason}
        end

      Refused.remember(project.id, machine, refusals)
      {:ok, %{done | refused: Enum.frequencies_by(done.refused, &elem(&1, 1))}}
    end
  end

  defp add(sum, done) do
    Map.merge(sum, done, fn
      :refused, a, b -> b ++ a
      _count, a, b -> a + b
    end)
  end

  ## Checking

  defp parse(project, machine, rows) do
    parsed = Enum.map(rows, &{&1, Rows.parse(&1, project)})
    Vocabulary.add_missing(for({row, {:ok, _parsed}} <- parsed, do: row), machine)

    links = Map.new(Repo.all(from l in LinkKind, where: l.status == :approved), &{&1.key, &1})
    kinds = MapSet.new(Repo.all(from k in Kind, where: k.status == :approved, select: k.key))

    results =
      for {row, parsed} <- parsed do
        with {:ok, parsed} <- parsed,
             {:ok, parsed} <- known(parsed, links, kinds) do
          {:ok, parsed}
        else
          {:error, reason} -> {:refused, {id(row), reason, nil}}
        end
      end

    refused = for {:refused, refusal} <- results, do: refusal
    parsed = for {:ok, row} <- results, do: row

    # One fact twice in a call is one fact.
    parsed =
      parsed
      |> Enum.group_by(& &1.state.id)
      |> Map.values()
      |> Enum.map(fn [first | rest] ->
        %{first | state: Enum.reduce(rest, first.state, &Merge.join(&2, &1.state))}
      end)
      |> Enum.sort_by(&{&1.state.at, &1.state.id})

    {parsed, refused}
  end

  defp id(%{"id" => id}) do
    case Ontic.UUID.cast_text(id) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp id(_row), do: nil

  defp known(row, links, kinds) do
    link = links[row.predicate]
    nodes = for %{kind: kind} <- [row.subject, row.object], do: kind

    cond do
      is_nil(link) or not Enum.all?(nodes, &(&1 in kinds)) -> {:error, "unknown_kind"}
      link.object == :node != (row.object != nil) -> {:error, "invalid"}
      true -> {:ok, row}
    end
  end

  ## One portion

  defp portion(project, machine, rows) do
    ids = Enum.map(rows, & &1.state.id)
    here = Rows.states(ids)

    away =
      MapSet.new(
        Repo.all(
          from f in Fact,
            where: f.id in ^ids and (is_nil(f.project_id) or f.project_id != ^project.id),
            select: f.id
        )
      )

    {away, rows} = Enum.split_with(rows, &(&1.state.id in away))
    {same, rows} = Enum.split_with(rows, &same?(&1.state, here[&1.state.id]))

    done = %{
      @nothing
      | same: length(same),
        refused: Enum.map(away, &refusal(&1, "elsewhere", nil))
    }

    if rows == [],
      do: {:ok, done},
      else:
        project |> write(machine, rows) |> answer(rows, done, &portion(project, machine, [&1]))
  end

  defp refusal(row, reason, here), do: {row.state.id, reason, here && Merge.mark(here)}

  defp answer({:ok, {_change, wrote}}, _rows, done, _alone), do: {:ok, add(done, wrote)}

  # All of it stays out, or somebody else wrote it between the look and the lock.
  defp answer({:error, {:nothing, wrote}}, _rows, done, _alone), do: {:ok, add(done, wrote)}

  # One row that the database refuses must not keep the others out, now and at every later
  # run. So each goes in alone, and that one is counted.
  defp answer({:error, {:refused, _why}}, [row], done, _alone),
    do: {:ok, %{done | refused: [refusal(row, "failed", nil) | done.refused]}}

  defp answer({:error, {:refused, _why}}, rows, done, alone) do
    Enum.reduce_while(rows, {:ok, done}, fn row, {:ok, sum} ->
      case alone.(row) do
        {:ok, done} -> {:cont, {:ok, add(sum, done)}}
        error -> {:halt, error}
      end
    end)
  end

  defp answer({:error, reason}, _rows, _done, _alone), do: {:error, inspect(reason)}

  defp same?(_state, nil), do: false
  defp same?(state, here), do: Merge.mark(Merge.join(here, state)) == Merge.mark(here)

  defp write(project, machine, rows) do
    rows = first_names(rows, project)
    found = found(rows, project)

    Ledger.transact(@actor, "Took in facts of #{project.name} from #{machine}", fn change ->
      lock!(project, rows)

      result =
        silent(fn -> resolve(rows, project, found) end)
        |> plan(project)
        |> put!(project, change, machine, Switches.on?(:linked_facts))

      with {:ok, ids, wrote} <- result do
        for %{was: _} = row <- rows,
            node <- [row.subject, row.object],
            is_map(node) do
          {kind, key} = key(node)
          if kind != "decision", do: Things.note!(project, kind, key)
        end

        Repo.insert!(%Receipt{
          project_id: project.id,
          machine: machine,
          change_id: change.id,
          fact_ids: ids,
          changed: wrote.changed
        })

        {:ok, wrote}
      end
    end)
  rescue
    error in [Dialect.query_error(), Ecto.ConstraintError] ->
      {:error, {:refused, Exception.message(error)}}

    error in DBConnection.ConnectionError ->
      {:error, Exception.message(error)}
  end

  # The order every writer takes: the owner, the project's decisions, then the slots.
  defp lock!(project, rows) do
    Ontology.lock_owner!(project.id)

    if Enum.any?(rows, &(&1.predicate in ~w(agreement note))),
      do: Ontology.lock_decisions!(project.id)
  end

  ## Nodes

  # A fact goes to the thing it was written about, when a merge here names that one: it stands by
  # itself, or it is a part of another one, or it comes to be and the merge follows. And another
  # name that only a merge gave leads to nothing here, since the two can still be two.
  defp first_names(rows, project) do
    nodes = for row <- rows, %{} = node <- [row.subject, row.object], do: node
    was = for %{was: was} <- rows, {_side, node} <- was, do: key(node)
    free = for node <- nodes, name <- node.free, do: {node.kind, Node.normalize(name)}
    {kinds, names} = (was ++ free) |> Enum.uniq() |> Enum.unzip()
    known = if names == [], do: %{}, else: Things.known(kinds, names, project.domain)

    for %{was: was} = row <- rows do
      first = fn
        side, node ->
          cond do
            is_map_key(was, side) and is_map_key(known, key(was[side])) ->
              was[side]

            is_map(node) ->
              %{
                node
                | free:
                    Enum.reject(node.free, &is_map_key(known, {node.kind, Node.normalize(&1)}))
              }

            true ->
              node
          end
      end

      %{row | subject: first.("subject", row.subject), object: first.("object", row.object)}
    end
  end

  # Each node of the rows with its id here, or nil for one to make. It reads before the
  # transaction opens, since a name that nobody has here is looked for in every alias.
  defp found(rows, project) do
    nodes = for row <- rows, %{} = node <- [row.subject, row.object], uniq: true, do: node
    exact = exact(nodes, project)
    merged = merged(nodes, project)

    Map.new(nodes, fn node ->
      key = key(node)
      {node, exact[key] || merged[key] || find(node, project)}
    end)
  end

  defp key(node), do: {node.kind, Node.normalize(node.name)}

  # A decision belongs to its project, so its name alone does not find it.
  defp exact(nodes, project) do
    plain = Enum.reject(nodes, &(&1.kind == "decision"))
    kinds = plain |> Enum.map(& &1.kind) |> Enum.uniq()
    names = plain |> Enum.map(&Node.normalize(&1.name)) |> Enum.uniq()

    Map.new(
      Repo.all(
        from n in Node,
          where:
            n.kind_key in ^kinds and n.name_key in ^names and n.domain == ^project.domain and
              is_nil(n.retired_at),
          select: {{n.kind_key, n.name_key}, n.id}
      )
    )
  end

  # Each row with the ids of its nodes here and its object key. A node that was retired or
  # merged since it was found is looked for again.
  defp resolve(rows, project, found) do
    gone =
      MapSet.new(
        Repo.all(
          from n in Node,
            where: n.id in ^Enum.uniq(for {_node, id} <- found, id, do: id),
            where: not is_nil(n.retired_at),
            select: n.id
        )
      )

    ids =
      Map.new(found, fn {node, id} ->
        if id && (node.retired or id not in gone),
          do: {node, id},
          else: {node, create!(node, project)}
      end)

    parts = rows |> Enum.flat_map(&[&1.subject, &1.object]) |> Enum.filter(&is_map/1)
    parts = parts |> Enum.uniq() |> merged(project)

    for row <- rows do
      object_id = node_id(row.object, project, ids)
      object = if object_id, do: {:node, %{id: object_id}}, else: {:value, row.value}

      Map.merge(row, %{
        subject_id: node_id(row.subject, project, ids),
        object_node_id: object_id,
        object_key: Ontology.object_key(object),
        landed: landed(row, parts, ids)
      })
    end
  end

  # The names of things that are part of the ones the fact stands about here.
  defp landed(row, parts, ids) do
    for {side, %{} = node} <- [{"subject", row.subject}, {"object", row.object}],
        {kind, name} = key(node),
        part = parts[{kind, name}],
        part == ids[node],
        do: {side, kind, name, node.name}
  end

  defp node_id(nil, _project, _ids), do: nil
  defp node_id(:project, project, _ids), do: project.node_id
  defp node_id(node, _project, ids), do: Map.fetch!(ids, node)

  # By its name, or by another name that is free there. A thing here that only goes by its name as
  # another one can be another thing, and the machine it comes from may have both.
  defp find(node, project) do
    found =
      named(node.name, node, project) ||
        Enum.find_value(node.free, &by_free_name(&1, node, project)) ||
        (node.retired && retired(node, project))

    found && found.id
  end

  # A project says itself which node it is, so another name never leads to that one.
  defp by_free_name(name, node, project) do
    with %Node{id: id} = found <- named(name, node, project),
         false <- Repo.exists?(from p in Project, where: p.node_id == ^id),
         do: found,
         else: (_none_or_a_projects -> nil)
  end

  # Where somebody here merged a thing of this name into another, the two are one here.
  defp merged(nodes, project) do
    plain = Enum.reject(nodes, &(&1.kind == "decision"))
    kinds = plain |> Enum.map(& &1.kind) |> Enum.uniq()
    names = plain |> Enum.map(&Node.normalize(&1.name)) |> Enum.uniq()

    Repo.all(
      from n in Node,
        where:
          n.kind_key in ^kinds and n.name_key in ^names and n.domain == ^project.domain and
            not is_nil(n.merged_into_id),
        distinct: true,
        select: {{n.kind_key, n.name_key}, n.merged_into_id}
    )
    |> Enum.group_by(&elem(&1, 0), &survivor(elem(&1, 1), 20))
    |> Enum.flat_map(fn {key, into} ->
      case Enum.uniq_by(into, &(&1 && &1.id)) do
        [%Node{retired_at: nil, id: id}] -> [{key, id}]
        _none_or_several -> []
      end
    end)
    |> Map.new()
    |> then(&Map.merge(Things.parts(kinds, names, project.domain), &1))
  end

  defp survivor(id, left) do
    case Repo.get(Node, id) do
      %Node{merged_into_id: "" <> _ = into} when left > 0 -> survivor(into, left - 1)
      node -> node
    end
  end

  defp named(name, node, project) do
    opts = [domain: project.domain, domain_only: true, aliases: false]
    own = if node.own and node.kind == "decision", do: [project_id: project.id], else: []
    Ontology.node_named(node.kind, name, own ++ opts)
  end

  defp retired(node, project) do
    Repo.one(
      from n in Node,
        where:
          n.kind_key == ^node.kind and n.domain == ^project.domain and
            n.name_key == ^Node.normalize(node.name) and not is_nil(n.retired_at) and
            is_nil(n.merged_into_id),
        order_by: [asc: n.inserted_at],
        limit: 1
    )
  end

  defp create!(node, project) do
    name_key = Node.normalize(node.name)
    Repo.advisory_lock!("node_name:#{node.kind}:#{name_key}")
    same = named(node.name, node, project) || (node.retired && retired(node, project))

    if same do
      same.id
    else
      Repo.insert!(%Node{
        kind_key: node.kind,
        name: node.name,
        name_key: name_key,
        aliases: node.aliases,
        alias_keys: Node.alias_keys(node.aliases),
        domain: project.domain,
        project_id: if(node.own, do: project.id),
        home_instance_id: Instances.local!().id,
        retired_at: if(node.retired, do: DateTime.utc_now())
      }).id
    end
  end

  ## Merging

  # What each fact becomes, with the slots locked: `{rows, was, came, refused}`. `was`
  # holds the states of those that are here already, and `came` the ids of the rows that stay in. A fact here that says the same as one that comes
  # joins in. One in another project does not, since its project may not be on the other
  # machine, and one statement stands only once: so the fact that comes stays out.
  defp plan(rows, project) do
    lock_slots!(rows)
    was = Rows.states(Enum.map(rows, & &1.state.id))
    kept = slots(Map.keys(was))
    astray = astray(rows, kept, project)

    rows =
      for %{state: %{id: id}} = row <- rows do
        # A fact that is here keeps its nodes, but for one that came under a wrong name.
        cond do
          is_nil(was[id]) -> row
          id in astray -> Map.put(row, :moved, true)
          true -> row |> Map.merge(kept[id]) |> Map.put(:landed, [])
        end
        |> Map.update!(:state, &if(was[id], do: Merge.join(was[id], &1), else: &1))
      end

    {rows, was} = one_stands(rows, was)
    rows = on_standing(rows)
    {twins, away} = rows |> twins() |> Enum.split_with(&(&1.project_id == project.id))
    taken = MapSet.new(away, &Map.take(&1, @slot))

    {out, rows} =
      Enum.split_with(rows, &(Merge.standing?(&1.state) and Map.take(&1, @slot) in taken))

    states = Rows.states(Enum.map(twins, & &1.id))
    refused = Enum.map(out, &refusal(&1, "elsewhere", was[&1.state.id]))

    more = for twin <- twins, do: here(twin, states[twin.id])

    {one_each(rows ++ more), Map.merge(was, states), MapSet.new(rows, & &1.state.id), refused}
  end

  defp lock_slots!(rows) do
    rows
    |> Enum.map(&{&1.subject_id, &1.predicate})
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(fn {id, predicate} -> Ontology.lock_fact_slot!(id, predicate, notes: false) end)
  end

  # The facts that stand here about what their thing was merged into, since an earlier release sent
  # them under that name, and that come now about the thing itself.
  defp astray(rows, kept, project) do
    apart =
      for %{state: %{id: id} = state} = row <- rows,
          Merge.standing?(state),
          {side, column} <- @ends,
          here = kept[id][column],
          here != nil and here != row[column],
          %{} = node <- [if(side == "subject", do: row.subject, else: row.object)],
          do: {id, side, here, key(node)}

    if apart == [] do
      MapSet.new()
    else
      ids = for {id, _side, _here, _key} <- apart, do: id
      nodes = for {_id, _side, here, _key} <- apart, do: here
      {kinds, names} = Enum.unzip(for {_id, _side, _here, key} <- apart, do: key)
      known = Things.known(kinds, names, project.domain)
      names = Map.new(Repo.all(from n in Node, where: n.id in ^nodes, select: {n.id, n.name_key}))
      noted = from l in Landed, where: l.fact_id in ^ids, select: {l.fact_id, l.side}
      noted = MapSet.new(Repo.all(noted))

      for {id, side, here, key} <- apart,
          {id, side} not in noted,
          name = if(here != project.node_id, do: names[here]),
          name in Map.get(known, key, []),
          into: MapSet.new(),
          do: id
    end
  end

  # A fact that stands again stands about what its thing is part of by now.
  defp on_standing(rows) do
    ids =
      for row <- rows,
          Merge.standing?(row.state),
          {_side, column} <- @ends,
          id = row[column],
          uniq: true,
          do: id

    gone = from n in Node, where: n.id in ^ids and not is_nil(n.merged_into_id)

    into =
      for node <- Repo.all(gone),
          %Node{retired_at: nil} = into <- [survivor(node.id, 20)],
          into: %{},
          do: {node.id, {node, into}}

    for row <- rows do
      if Merge.standing?(row.state),
        do: Enum.reduce(@ends, row, &on_standing(&2, &1, into)),
        else: row
    end
  end

  defp on_standing(row, {side, column}, into) do
    case into[row[column]] do
      nil ->
        row

      {node, into} ->
        note = {side, node.kind_key, node.name_key, node.name}
        notes = if node.kind_key == "decision", do: [], else: [note]
        row = Map.merge(row, %{column => into.id, moved: true})
        row = Map.update(row, :landed, notes, &(&1 ++ notes))

        if side == "object",
          do: Map.put(row, :object_key, Ontology.object_key({:node, into})),
          else: row
    end
  end

  # Where one machine merged a into b and another one b into a, both have ended, and one of
  # them has to stand again. The others of such a ring can be here already.
  defp one_stands(rows, was) do
    by_id = Map.new(rows, &{&1.state.id, &1})
    ids = Map.keys(by_id)
    all = with_merged(by_id, 20)

    again =
      for id <- ids, ring = ring(all, id, []), uniq: true do
        state = ring |> Enum.map(&all[&1].state) |> Merge.stands_again()
        %{all[state.id] | state: state}
      end

    here =
      for %{state: %{id: id}} <- again,
          not is_map_key(by_id, id),
          into: %{},
          do: {id, all[id].state}

    rows = Map.values(Map.merge(by_id, Map.new(again, &{&1.state.id, &1})))
    {rows, Map.merge(was, here)}
  end

  # The rows with each fact here that one of them was merged into.
  defp with_merged(rows, 0), do: rows

  defp with_merged(rows, left) do
    into = for {_id, row} <- rows, id = Merge.merged_into(row.state), uniq: true, do: id

    case into -- Map.keys(rows) do
      [] ->
        rows

      ids ->
        states = Rows.states(ids)

        found =
          Repo.all(
            from f in Fact,
              where: f.id in ^ids,
              select: map(f, ^[:id, :updated_at, :object_node_id | @slot])
          )

        more = Map.new(found, &{&1.id, here(&1, states[&1.id])})
        if more == %{}, do: rows, else: rows |> Map.merge(more) |> with_merged(left - 1)
    end
  end

  # A fact that is here, as a row.
  defp here(fact, state) do
    fact
    |> Map.drop([:id, :project_id])
    |> Map.update!(:updated_at, &DateTime.to_iso8601/1)
    |> Map.put(:state, state)
  end

  # The ids from `id` around to itself, smallest first, or nil when they lead to another end.
  defp ring(rows, id, seen) do
    cond do
      id == List.last(seen) -> Enum.sort(seen)
      id in seen or not is_map_key(rows, id) -> nil
      into = Merge.merged_into(rows[id].state) -> ring(rows, into, [id | seen])
      true -> nil
    end
  end

  defp slots(ids),
    do:
      Map.new(
        Repo.all(
          from f in Fact, where: f.id in ^ids, select: {f.id, map(f, ^[:object_node_id | @slot])}
        )
      )

  # The facts that stand here and say what one of the rows says.
  defp twins(rows) do
    standing = Enum.filter(rows, &Merge.standing?(&1.state))
    slots = MapSet.new(standing, &Map.take(&1, @slot))
    ids = Enum.map(rows, & &1.state.id)

    from(f in Fact,
      where:
        f.subject_id in ^Enum.uniq(Enum.map(standing, & &1.subject_id)) and
          f.object_key in ^Enum.uniq(Enum.map(standing, & &1.object_key)) and
          is_nil(f.retired_at) and f.status != :replaced and f.id not in ^ids,
      select: map(f, ^[:id, :project_id, :updated_at, :object_node_id | @slot])
    )
    |> Repo.all()
    |> Enum.filter(&(Map.take(&1, @slot) in slots))
  end

  # One standing fact for each statement: the oldest.
  defp one_each(rows) do
    {standing, ended} = Enum.split_with(rows, &Merge.standing?(&1.state))

    standing
    |> Enum.group_by(&Map.take(&1, @slot))
    |> Enum.flat_map(fn {_slot, rows} ->
      [oldest | rest] = Enum.sort_by(rows, &{&1.state.at, &1.state.id})

      {oldest, merged} =
        Enum.reduce(rest, {oldest, []}, fn row, {oldest, merged} ->
          {older, newer} = Merge.same_statement(oldest.state, row.state)
          {%{oldest | state: older}, [%{row | state: newer} | merged]}
        end)

      [oldest | merged]
    end)
    |> Enum.concat(ended)
  end

  ## Writing

  # Without `counts?` a part of what the other machine said waits (`Ontic.Ontology.Sync.Said`).
  defp put!({rows, was, came, refused}, project, change, machine, counts?) do
    {old, new} =
      rows |> Merge.here(counts?) |> Enum.split_with(&is_map_key(was, &1.state.id))

    {same, old} = Enum.split_with(old, &unchanged?(&1, was[&1.state.id]))
    same = Enum.count(same, &(&1.state.id in came))
    wrote = %{new: length(new), changed: length(old), same: same, refused: refused}

    # Who wrote it must not read as somebody here.
    new = if counts?, do: new, else: for(row <- new, do: %{row | by: row.by || machine})

    if old == [] and new == [] do
      {:error, {:nothing, wrote}}
    else
      said = new ++ old
      [new, old] = for rows <- [new, old], do: Enum.map(rows, &as_here/1)
      {stands, ends} = Enum.split_with(old, &Merge.standing?(&1.state))
      ids = Enum.map(new, & &1.state.id)

      # What ends goes first, so that one statement never stands twice.
      counted(fn -> Enum.each(ends, &update!/1) end)
      silent(fn -> insert!(new, project) end)
      Said.note!(said, machine)
      counted(fn -> Enum.each(stands, &update!/1) end)
      silent(fn -> link!(new, was, project, change) end)
      counted(fn -> link!(old, was, project, change) end)
      silent(fn -> arrived!(ids, change) end)
      silent(fn -> old |> Enum.filter(& &1[:moved]) |> landed!() end)
      counted(fn -> settle!(new ++ old, change) end)

      {:ok, ids, wrote}
    end
  end

  defp unchanged?(%{state: state, here: here}, was),
    do: here == was.here and Merge.mark(state) == Merge.mark(was)

  # From here on a row is what this machine holds of it.
  defp as_here(%{state: state, here: here} = row), do: %{row | state: Map.merge(state, here)}

  @doc """
  Takes what linked machines said of the facts `ids` of `project` as it is, also what waited for
  the owner (`Ontic.Ontology.Sync.Said`). It tells no other machine anything new.
  """
  @spec let_in(Ledger.actor(), Project.t(), [String.t()], String.t()) :: :ok | {:error, term()}
  def let_in(actor, project, ids, reason) do
    fields = [:id, :updated_at, :object_node_id | @slot]
    read = fn -> Repo.all(from f in Fact, where: f.id in ^ids, select: map(f, ^fields)) end

    Ledger.transact(actor, reason, fn change ->
      facts = read.()
      lock!(project, facts)
      lock_slots!(facts)
      was = Rows.states(ids)
      rows = for fact <- read.(), do: here(fact, was[fact.id])

      with {:ok, _new, wrote} <-
             put!({rows, was, MapSet.new(), []}, project, change, nil, true),
           do: {:ok, wrote}
    end)
    |> case do
      {:ok, _done} -> :ok
      {:error, {:nothing, _wrote}} -> :ok
      error -> error
    end
  end

  # A ref that another fact has here gives way to a new one. Links go by id.
  defp refs(rows) do
    taken =
      MapSet.new(
        Repo.all(from f in Fact, where: f.ref in ^Enum.map(rows, & &1.ref), select: f.ref)
      )

    {rows, _taken} =
      Enum.map_reduce(rows, taken, fn row, taken ->
        ref = if row.ref in taken, do: Ontology.free_ref([]), else: row.ref
        {%{row | ref: ref}, MapSet.put(taken, ref)}
      end)

    rows
  end

  defp insert!(rows, project) do
    entries =
      for %{state: %{life: life, review: review}} = row <- refs(rows) do
        Map.merge(columns(life, review), %{
          id: row.state.id,
          ref: row.ref,
          subject_id: row.subject_id,
          predicate: row.predicate,
          object_node_id: row.object_node_id,
          object_key: row.object_key,
          value: row.value,
          value_text: row.value && Ontology.value_text(row.value),
          project_id: project.id,
          written_by: row.by,
          inserted_at: Rows.at(row.state.at),
          updated_at: Rows.at(row.updated_at)
        })
      end

    Repo.insert_all(Fact, entries)
    landed!(rows)
  end

  # What a fact was noted with first is what it was written with.
  defp landed!(rows) do
    landed =
      for row <- rows, {side, kind, key, name} <- Map.get(row, :landed, []) do
        %{fact_id: row.state.id, side: side, kind_key: kind, name_key: key, name: name}
      end

    Repo.insert_all(Landed, landed, on_conflict: :nothing)
  end

  defp update!(%{state: %{id: id, life: life, review: review}} = row) do
    fact = Repo.get!(Fact, id)
    columns = columns(life, review)

    # A fact that stands reads current or conflict by what is here (settle!/2).
    columns =
      if columns.status == :current and fact.status == :conflict,
        do: Map.delete(columns, :status),
        else: columns

    # link!/4 names a successor that comes later in this portion, or waits for it.
    by = life.replaced_by
    by = if by && Repo.exists?(from f in Fact, where: f.id == ^by), do: by
    columns = Map.put(columns, :replaced_by_id, by)

    columns =
      if row[:moved],
        do: Map.merge(columns, Map.take(row, [:subject_id, :object_node_id, :object_key])),
        else: columns

    updated_at = Enum.max([fact.updated_at, Rows.at(row.updated_at)], DateTime)
    fact |> Ecto.Changeset.change(Map.put(columns, :updated_at, updated_at)) |> Repo.update!()
  end

  defp columns(life, review) do
    %{
      status: if(life.ended, do: :replaced, else: :current),
      retired_at: Rows.at(life.retired_at),
      end_reason: life.end_reason && String.to_existing_atom(life.end_reason),
      valid_from: Rows.at(life.valid_from),
      valid_to: Rows.at(life.valid_to),
      qualifiers: life.qualifiers,
      life_rev: life.rev,
      review: String.to_existing_atom(review.state),
      agent_changed: review.agent_changed,
      review_rev: review.rev
    }
  end

  ## Links

  defp link!(rows, was, project, change) do
    states = Enum.map(rows, & &1.state)
    ids = Enum.map(states, & &1.id)

    # A fact names one of each, and links/2 names them anew.
    Repo.delete_all(
      from w in Waiting, where: w.fact_id in ^ids and w.link in ["replaced_by", "corrected_from"]
    )

    cite!(states, was, project)

    links =
      for state <- states,
          link <- links(state, was[state.id]),
          do: Map.put(link, :fact_id, state.id)

    targets = links |> Enum.map(& &1.target_id) |> Enum.uniq()
    here = MapSet.new(Repo.all(from f in Fact, where: f.id in ^targets, select: f.id))
    {ready, waiting} = Enum.split_with(links, &(&1.target_id in here))
    fulfil!(ready, change)

    waiting =
      for link <- waiting do
        Map.merge(
          %{id: Ecto.UUID.generate(version: 7), life_rev: nil, settled_at: nil, retired_at: nil},
          link
        )
      end

    Repo.insert_all(Waiting, waiting,
      on_conflict: {:replace, [:life_rev, :settled_at, :retired_at]},
      conflict_target: [:fact_id, :link, :target_id]
    )
  end

  # What the state names that the fact did not name here before.
  defp links(state, was) do
    replaced_by =
      if id = state.life.replaced_by,
        do: [%{link: "replaced_by", target_id: id, life_rev: state.life.rev}],
        else: []

    corrected_from =
      if id = state.corrected_from,
        do: [%{link: "corrected_from", target_id: id}],
        else: []

    premises =
      for {id, premise} <- state.premises, was == nil or was.premises[id] != premise do
        %{
          link: "premise",
          target_id: id,
          settled_at: Rows.at(premise.settled_at),
          retired_at: Rows.at(premise.retired_at)
        }
      end

    beside =
      for {id, true} <- state.beside,
          was == nil or not is_map_key(was.beside, id),
          do: %{link: "beside", target_id: id}

    replaced_by ++ corrected_from ++ premises ++ beside
  end

  # The links that waited for the facts that came.
  defp arrived!(ids, change) do
    waiting = Repo.all(from w in Waiting, where: w.target_id in ^ids)

    revs =
      from f in Fact, where: f.id in ^Enum.map(waiting, & &1.fact_id), select: {f.id, f.life_rev}

    revs = Map.new(Repo.all(revs))

    waiting
    |> Enum.reject(&(&1.link == "replaced_by" and &1.life_rev != revs[&1.fact_id]))
    |> fulfil!(change)

    Repo.delete_all(from w in Waiting, where: w.id in ^Enum.map(waiting, & &1.id))
  end

  defp fulfil!(links, change) do
    for {link, column} <- [
          {"replaced_by", :replaced_by_id},
          {"corrected_from", :corrected_from_id}
        ],
        {target_id, links} <-
          links |> Enum.filter(&(&1.link == link)) |> Enum.group_by(& &1.target_id) do
      ids = Enum.map(links, & &1.fact_id)

      Repo.update_all(
        from(f in Fact,
          where: f.id in ^ids and (is_nil(field(f, ^column)) or field(f, ^column) != ^target_id)
        ),
        set: [{column, target_id}]
      )
    end

    for %{link: "premise"} = link <- links, do: premise!(link)
    for %{link: "beside"} = link <- links, do: beside!(link, change)
  end

  defp premise!(link) do
    at = DateTime.utc_now()

    Repo.insert_all(
      Derivation,
      [
        %{
          id: Ecto.UUID.generate(version: 7),
          derived_fact_id: link.fact_id,
          premise_fact_id: link.target_id,
          settled_at: link.settled_at,
          retired_at: link.retired_at,
          inserted_at: at,
          updated_at: at
        }
      ],
      on_conflict: {:replace, [:settled_at, :retired_at, :updated_at]},
      conflict_target: [:derived_fact_id, :premise_fact_id]
    )
  end

  # The owner kept the two side by side on some machine, so nobody asks again.
  defp beside!(%{fact_id: a, target_id: b}, change) do
    pair =
      from c in Conflict,
        where:
          (c.fact_a_id == ^a and c.fact_b_id == ^b) or (c.fact_a_id == ^b and c.fact_b_id == ^a)

    case Repo.all(pair) do
      [] ->
        Repo.insert!(%Conflict{
          fact_a_id: min(a, b),
          fact_b_id: max(a, b),
          project_id: Repo.one(from f in Fact, where: f.id == ^a, select: f.project_id),
          status: :resolved,
          resolution: :kept_both
        })

      found ->
        if not Enum.any?(found, &(&1.resolution == :kept_both)) do
          open = Enum.find(found, hd(found), &(&1.status == :open))

          open
          |> Ecto.Changeset.change(status: :resolved, resolution: :kept_both)
          |> Repo.update!()

          for item <- Pending.open_for_conflict(open.id),
              do: Pending.settle!(change, item, "Kept both on a linked machine.")
        end
    end
  end

  ## Sources

  defp cite!(states, was, project) do
    cited =
      for state <- states,
          {key, source} <- state.sources,
          was[state.id] == nil or not is_map_key(was[state.id].sources, key),
          do: {state.id, source}

    if cited != [] do
      at = DateTime.utc_now()

      wanted =
        for {_id, %{"kind" => kind} = source} <- cited, uniq: true do
          locator = Rows.keep(kind, source["locator"])
          {{String.to_existing_atom(kind), Source.locator_key(locator)}, locator, source}
        end

      entries =
        for {{kind, key}, locator, source} <- Enum.uniq_by(wanted, &elem(&1, 0)) do
          %{
            id: Ecto.UUID.generate(version: 7),
            kind: kind,
            locator: locator,
            locator_key: key,
            url: source["url"],
            title: source["title"],
            observed_at: Rows.at(source["observed_at"]),
            project_id: project.id,
            inserted_at: at,
            updated_at: at
          }
        end

      Repo.insert_all(Source, entries,
        on_conflict: :nothing,
        conflict_target: [:kind, :locator_key]
      )

      keys = Enum.map(entries, & &1.locator_key)

      ids =
        Map.new(
          Repo.all(
            from s in Source,
              where: s.locator_key in ^keys,
              select: {{s.kind, s.locator_key}, s.id}
          )
        )

      links =
        for {fact_id, %{"kind" => kind} = source} <- cited do
          key =
            {String.to_existing_atom(kind),
             Source.locator_key(Rows.keep(kind, source["locator"]))}

          %{
            id: Ecto.UUID.generate(version: 7),
            fact_id: fact_id,
            source_id: Map.fetch!(ids, key),
            excerpt: source["excerpt"],
            project_id: project.id,
            inserted_at: at
          }
        end

      for part <- Enum.chunk_every(links, 1_000),
          do:
            Repo.insert_all(FactSource, part,
              on_conflict: :nothing,
              conflict_target: [:fact_id, :source_id]
            )
    end
  end

  ## Conflicts

  # Only a slot where two values stand, or that an open conflict names, has anything to settle.
  defp settle!(rows, change) do
    slots = rows |> Enum.map(&{&1.subject_id, &1.predicate}) |> Enum.uniq()
    subjects = slots |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    crowded =
      Repo.all(
        from f in Fact,
          join: l in LinkKind,
          on: l.key == f.predicate,
          where:
            f.subject_id in ^subjects and is_nil(f.retired_at) and f.status != :replaced and
              l.cardinality == :one,
          group_by: [f.subject_id, f.predicate],
          having: count(f.id) > 1,
          select: {f.subject_id, f.predicate}
      )

    asked =
      Repo.all(
        from f in Fact,
          where: f.subject_id in ^subjects and f.status == :conflict,
          distinct: true,
          select: {f.subject_id, f.predicate}
      )

    open =
      Repo.all(
        from c in Conflict,
          join: f in Fact,
          on: f.id == c.fact_a_id or f.id == c.fact_b_id,
          where: c.status == :open and f.subject_id in ^subjects,
          distinct: true,
          select: {f.subject_id, f.predicate}
      )

    due = MapSet.new(crowded ++ asked ++ open)

    for {subject_id, predicate} = slot <- slots,
        slot in due,
        do: Ontology.settle_synced!(@actor, change, subject_id, predicate)
  end

  ## What the triggers do meanwhile

  # New rows: no history, and the counters stay as they came.
  defp silent(fun), do: mode("new", fun)

  # Rows that were here: history, and the counters stay as they came.
  defp counted(fun), do: mode("change", fun)

  # A rollback puts it back, on both databases.
  defp mode(name, fun) do
    Dialect.fact_sync(Repo, name)
    result = fun.()
    Dialect.fact_sync(Repo, "")
    result
  end
end
