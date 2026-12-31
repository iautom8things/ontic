defmodule Ontic.Ontology.Sync.TrialTest do
  # Three machines each change the same project at random and then exchange their facts. After
  # that all three say the same of every fact. A trial that fails fails again by its number.
  use Ontic.DataCase, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.ontology.req.fact_sync"

  alias Ontic.{Ontology, Projects, TestEnv}
  alias Ontic.Ontology.{Conflict, Fact, Sync}

  @trials 16
  @names ["Robin Quill", "robin  quill", "Kim Holt"]
  @words ["flies on Sundays", "likes wind", "sells boats"]
  # What reads the same everywhere. A ref can differ, and a name keeps the spelling it has.
  @same ~w(id mark at predicate value life review premises beside)

  setup do
    TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Clean)
    :ok
  end

  for trial <- 1..@trials do
    test "all three end the same, trial #{trial}" do
      :rand.seed(:exsss, unquote(trial))
      # In every second trial all facts have one time, so only their ids tell them apart.
      one_time? = rem(unquote(trial), 2) == 0

      start = machine([], [], 6, one_time?)
      [a, b, c] = for _ <- 1..3, do: machine(start, [], :rand.uniform(7) + 1, one_time?)

      [a, b, c] = meet([a, b, c], one_time?, 4)

      assert said(a) == said(b)
      assert said(b) == said(c)
      assert lost(a) == []
    end
  end

  # The middle one meets both others, until all say the same. A merge can take a second round.
  defp meet([a, b, c], one_time?, left) do
    b = machine(b, a, 0, one_time?)
    c = machine(c, b, 0, one_time?)
    b = machine(b, c, 0, one_time?)
    a = machine(a, b, 0, one_time?)

    if left == 0 or (said(a) == said(b) and said(b) == said(c)),
      do: [a, b, c],
      else: meet([a, b, c], one_time?, left - 1)
  end

  # What a person or a sync merged has to stand in the end, or to have ended for another reason.
  # These facts lead only to one another, or to nothing.
  defp lost(rows) do
    facts = Map.new(rows, &{&1["id"], &1["life"]})
    for {id, _life} <- facts, leads_nowhere?(facts, id, map_size(facts)), do: id
  end

  defp leads_nowhere?(_facts, _id, left) when left < 0, do: true

  defp leads_nowhere?(facts, id, left) do
    case facts[id] do
      nil ->
        true

      %{"end_reason" => "merged", "replaced_by" => "" <> _ = into} ->
        leads_nowhere?(facts, into, left - 1)

      _stands_or_ended_otherwise ->
        false
    end
  end

  # A machine is the facts it holds. It takes in what another one sends, somebody works
  # there, and what it holds then comes out.
  defp machine(own, sent, changes, one_time?) do
    seed = :rand.uniform(1_000_000_000)

    Task.async(fn ->
      :rand.seed(:exsss, seed)
      isolated(fn -> machine(own, sent, changes) end)
    end)
    |> Task.await(to_timeout(second: 30))
    |> Enum.map(&if(one_time?, do: %{&1 | "at" => "2026-12-30T10:00:00.000000Z"}, else: &1))
  end

  defp machine(own, sent, changes) do
    {:ok, project} = Projects.create(:owner, %{name: "Kite shop", domain: :work})

    for rows <- [own, sent] do
      assert {:ok, %{refused: refused}} = Sync.import(project, "north", Enum.shuffle(rows))
      assert refused == %{}
    end

    for _ <- 1..changes//1, do: work(project, :rand.uniform(12))

    Sync.Digests.changed(project.id)
    Sync.export(project, Map.keys(Sync.ids(project, Enum.to_list(0..255)))).rows
  end

  defp said(rows) do
    Map.new(rows, fn row ->
      # Of two facts that were corrected to this one, each machine may name another.
      same = row |> Map.take(@same) |> Map.put("corrected", row["corrected_from"] != nil)

      {row["id"],
       %{same | "premises" => Enum.sort(row["premises"]), "beside" => Enum.sort(row["beside"])}}
    end)
  end

  # Ontic refuses some of these, such as a sentence that was taken back. That is fine here.
  defp work(project, n) when n <= 3,
    do: say(project, "person", Enum.random(@names), "note", Enum.random(@words))

  defp work(project, 4),
    do: say(project, "ticket", "Mend the spools", "status", Enum.random(~w(open done)))

  defp work(project, n) do
    fact =
      some(
        from f in Fact,
          where: f.project_id == ^project.id and is_nil(f.retired_at) and f.status != :replaced
      )

    case {n, fact} do
      {_n, nil} -> work(project, 1)
      {5, fact} -> Ontology.confirm(:owner, fact.id)
      {6, fact} -> Ontology.retract(:owner, fact.id)
      {7, fact} -> Ontology.correct(:owner, fact.id, %{value: Enum.random(@words)})
      {8, fact} -> Ontology.replace(:owner, fact.id, %{value: Enum.random(@words)}, [])
      {10, fact} -> merge(fact)
      {11, _fact} -> merge_things(project)
      {12, _fact} -> take_back(project)
      {9, fact} -> settle(project, fact, some(from c in Conflict, where: c.status == :open))
    end
  end

  # An older one into a newer one as well as the other way round.
  defp merge(fact) do
    other =
      some(
        from f in Fact,
          where: f.subject_id == ^fact.subject_id and f.predicate == ^fact.predicate,
          where: f.id != ^fact.id and is_nil(f.retired_at) and f.status != :replaced
      )

    other && Ontology.merge_facts(:owner, fact.id, other.id)
  end

  defp merge_things(project) do
    people =
      Repo.all(
        from n in Ontic.Ontology.Node,
          where: n.project_id == ^project.id and n.kind_key == "person" and is_nil(n.retired_at),
          order_by: n.name_key,
          select: n.id
      )

    with [_, _ | _] <- people,
         [one, other] = Enum.take_random(people, 2),
         do: Ontology.merge_nodes(:owner, one, other)
  end

  defp take_back(project) do
    merged =
      some(
        from n in Ontic.Ontology.Node,
          where: n.project_id == ^project.id and not is_nil(n.merged_into_id)
      )

    merged && Ontology.unmerge(:owner, merged.id)
  end

  defp settle(project, fact, nil),
    do: say(project, "person", "Robin Quill", "note", "is free", %{derived_from: [fact.id]})

  defp settle(_project, _fact, conflict),
    do: Ontology.resolve_conflict(:owner, conflict.id, Enum.random([:a, :b, :both]))

  defp say(project, kind, name, predicate, value, more \\ %{}) do
    subject =
      Ontology.node_named(kind, name, domain: :work, domain_only: true, aliases: true) ||
        elem(Ontology.create_node(:owner, %{kind: kind, name: name, project_id: project.id}), 1)

    fact = %{subject_id: subject.id, predicate: predicate, value: value, project_id: project.id}
    Ontology.assert(:owner, Map.merge(fact, more))
  end

  # Never by the database's own order, so that a trial can be repeated.
  defp some(query) do
    case query |> Repo.all() |> Enum.sort_by(&{&1.inserted_at, &1.id}) do
      [] -> nil
      rows -> Enum.random(rows)
    end
  end
end
