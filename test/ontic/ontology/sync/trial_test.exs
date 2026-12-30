defmodule Ontic.Ontology.Sync.TrialTest do
  # Three machines each change the same project at random and then exchange their facts. After
  # that all three say the same of every fact. A trial that fails fails again by its number.
  use Ontic.DataCase, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.ontology.req.fact_sync"

  alias Ontic.{Ontology, Projects, TestEnv}
  alias Ontic.Ontology.{Conflict, Fact, Sync}

  @trials 16
  @names ["Robin Vale", "robin  vale", "Kim Sands"]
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

      b = machine(b, a, 0, one_time?)
      c = machine(c, b, 0, one_time?)
      b = machine(b, c, 0, one_time?)
      a = machine(a, b, 0, one_time?)

      assert said(a) == said(b)
      assert said(b) == said(c)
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

    for _ <- 1..changes//1, do: work(project, :rand.uniform(9))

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
    do: say(project, "ticket", "Repair the spools", "status", Enum.random(~w(open done)))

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
      {9, fact} -> settle(project, fact, some(from c in Conflict, where: c.status == :open))
    end
  end

  defp settle(project, fact, nil),
    do: say(project, "person", "Robin Vale", "note", "is free", %{derived_from: [fact.id]})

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
