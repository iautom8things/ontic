defmodule Ontic.Concurrency.OntologyTest do
  # The ontology's rules under real concurrency, outside the SQL sandbox, on
  # a scratch database this module migrates and drops: concurrent asserts of
  # one triple, disagreeing single-valued asserts, and creates of one node.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Attention, NativeRestore, Ontology, Pending, Projects, Repo}
  alias Ontic.Ontology.{Conflict, Fact, FactSource, Node}

  @moduletag :concurrency
  @moduletag timeout: 120_000

  setup_all do
    db = "ontic_gates_#{System.unique_integer([:positive])}"
    admin = start_supervised!({Postgrex, connection(database: "postgres")}, id: :admin)
    Postgrex.query!(admin, ~s(CREATE DATABASE "#{db}"), [])

    on_exit(fn ->
      {:ok, conn} = Postgrex.start_link(connection(database: "postgres"))
      Postgrex.query!(conn, ~s[DROP DATABASE "#{db}" WITH (FORCE)], [])
      GenServer.stop(conn)
    end)

    repo =
      start_supervised!(
        {Repo, name: nil, database: db, pool: DBConnection.ConnectionPool, pool_size: 10},
        id: :scratch_repo
      )

    [_ | _] = Ecto.Migrator.run(Repo, :up, all: true, dynamic_repo: repo, log: false)
    Repo.put_dynamic_repo(repo)
    Ontology.Seeds.run!()

    {:ok, _} =
      Ontology.propose_link_kind(:owner, %{
        key: "poll_interval",
        label: "poll interval",
        object: :value,
        cardinality: :one
      })

    %{repo: repo}
  end

  setup %{repo: repo} do
    Repo.put_dynamic_repo(repo)
    triage = Projects.get_by_slug("triage")
    %{repo: repo, case_triage: Repo.get!(Node, triage.node_id)}
  end

  defp connection(overrides) do
    Repo.config()
    |> Keyword.drop([:pool, :pool_size, :name, :database])
    |> Keyword.merge(overrides)
  end

  defp at_once(repo, n, fun) do
    1..n
    |> Task.async_stream(
      fn i ->
        Repo.put_dynamic_repo(repo)
        fun.(i)
      end,
      max_concurrency: n,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  @tag spec: "ontic.ontology.req.pending_items_never_expire"
  @tag spec: "ontic.agents.stale_save_refused"
  test "a competing Restore settles the item before either unlocked version check" do
    {item, tasks} = pending_restores("-early-restore")
    assert {:ok, %{version: version}} = decide(:restore, item.id)
    assert Enum.map(tasks, &NativeRestore.resume/1) == [{:error, :settled}, {:error, :settled}]
    assert Pending.get(item.id).settled_change_id == version.change_id
    assert Agents.get(item.refs["agent_id"]).version == 3
  end

  @tag spec: "ontic.ontology.req.pending_items_never_expire"
  @tag spec: "ontic.agents.stale_save_refused"
  test "an independent edit leaves the item open and both version checks stale" do
    {item, tasks} = pending_restores("-early-edit")

    assert {:ok, _} =
             Agents.update(:owner, item.refs["agent_id"], %{instructions: "Keep this edit"}, 2)

    for task <- tasks, do: assert({:error, {:stale, 3}} = NativeRestore.resume(task))
    assert Pending.get(item.id).status == :open

    assert %{n: 3, permission: :ask, instructions: "Keep this edit"} =
             Agents.current_version(Agents.get(item.refs["agent_id"]))
  end

  defp pending_restores(suffix) do
    item = native_change(suffix)

    tasks =
      for source <- [{"pending_items", item.id}, {"agent_versions", item.refs["agent_id"]}] do
        NativeRestore.pause_after_read(source, fn -> decide(:restore, item.id) end)
      end

    {item, tasks}
  end

  defp native_change(suffix) do
    owner = self()
    Ontic.TestEnv.mark_async(owner)
    on_exit(fn -> Ontic.HostCatalog.reset_owner!(owner) end)
    NativeRestore.change!(suffix)
  end

  @tag spec: "ontic.ontology.req.pending_items_never_expire"
  @tag spec: "ontic.agents.first_tap"
  test "Keep wins against an in-flight Restore and leaves Ask intact", %{repo: repo} do
    {item, version} = race(repo, :keep, [:restore])
    assert %{n: 2, permission: :ask} = version
    assert item.receipt == "Read on home."
  end

  @tag spec: "ontic.ontology.req.pending_items_never_expire"
  @tag spec: "ontic.agents.first_tap"
  test "Restore wins once against Keep and another Restore", %{repo: repo} do
    {item, version} = race(repo, :restore, [:keep, :restore])
    assert %{n: 3, permission: :run_free} = version
    assert item.settled_change_id == version.change_id
  end

  defp race(repo, winner, contenders) do
    owner = self()
    item = native_change("-#{winner}")

    # Other connections see the old open item until the winner commits.
    {:ok, {settled, tasks}} =
      Repo.transaction(fn ->
        assert {:ok, _} = decide(winner, item.id)

        tasks =
          Enum.map(contenders, fn action ->
            Task.async(fn ->
              Repo.put_dynamic_repo(repo)

              Repo.checkout(fn ->
                [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
                send(owner, {:backend, self(), backend})
                decide(action, item.id)
              end)
            end)
          end)

        for %Task{pid: pid} <- tasks do
          assert_receive {:backend, ^pid, backend}

          assert Ontic.RuntimeCase.eventually(fn ->
                   Repo.query!("SELECT cardinality(pg_blocking_pids($1)) > 0", [backend]).rows ==
                     [[true]]
                 end)
        end

        {Pending.get(item.id), tasks}
      end)

    for task <- tasks, do: assert({:error, :settled} = Task.await(task))
    assert settled.status == :settled
    assert Pending.get(item.id) == settled
    {settled, Agents.current_version(Agents.get(item.refs["agent_id"]))}
  end

  defp decide(:keep, id), do: Attention.settle(id, actor: {:owner, "peer:work"})
  defp decide(:restore, id), do: Attention.agent_change(id, :restore)

  @tag spec: "ontic.ontology.req.equal_fact_gains_sources"
  test "8 concurrent asserts of one triple give one fact citing all 8 sources", ctx do
    {:ok, zuri} =
      Ontology.create_node(:owner, %{kind: :person, name: "Zuri Yale", domain: :work})

    results =
      at_once(ctx.repo, 8, fn i ->
        Ontology.assert({:system, :gates}, %{
          subject_id: zuri.id,
          predicate: "stakeholder_of",
          object_id: ctx.case_triage.id,
          sources: [
            %{kind: :slack_message, locator: %{channel: "C07TRIAGE", ts: "17327123#{i}.000100"}}
          ]
        })
      end)

    assert Enum.all?(results, &match?({:ok, _}, &1))
    assert [fact] = Repo.all(from f in Fact, where: f.subject_id == ^zuri.id)
    assert fact.status == :current
    assert Repo.aggregate(from(fs in FactSource, where: fs.fact_id == ^fact.id), :count) == 8
  end

  @tag spec: "ontic.ontology.req.single_valued_disagreement_conflicts"
  test "two concurrent disagreeing asserts leave one open conflict", ctx do
    results =
      at_once(ctx.repo, 2, fn i ->
        Ontology.assert({:system, :gates}, %{
          subject_id: ctx.case_triage.id,
          predicate: "poll_interval",
          value: "#{i * 30} seconds"
        })
      end)

    assert Enum.all?(results, &match?({:ok, _}, &1))

    facts =
      Repo.all(
        from f in Fact,
          where: f.subject_id == ^ctx.case_triage.id and f.predicate == "poll_interval"
      )

    assert length(facts) == 2
    assert [%Conflict{status: :open} = conflict] = Repo.all(Conflict)
    assert MapSet.new([conflict.fact_a_id, conflict.fact_b_id]) == MapSet.new(facts, & &1.id)
  end

  @tag spec: "ontic.ontology.req.nodes_unique_by_normalized_name"
  test "concurrent creates of one name give one node", ctx do
    results =
      at_once(ctx.repo, 4, fn i ->
        name = if rem(i, 2) == 0, do: "Brendan  Lee", else: "brendan lee"
        Ontology.create_node({:system, :gates}, %{kind: :person, name: name, domain: :work})
      end)

    ids = for {:ok, node} <- results, do: node.id
    assert length(ids) == 4
    assert [_one] = Enum.uniq(ids)
    assert Repo.aggregate(from(n in Node, where: n.name_key == "brendan lee"), :count) == 1
  end

  @tag spec: "ontic.ontology.req.correct_retires_and_keeps_sources"
  test "8 concurrent corrections of one fact retire it once and write one fact", ctx do
    {:ok, %{fact: wrong}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.case_triage.id,
        predicate: "note",
        value: "polls every 45 s"
      })

    results =
      at_once(ctx.repo, 8, fn i ->
        Ontology.correct(:owner, wrong.id, %{value: "polls every #{i} min"})
      end)

    assert [{:ok, %{fact: right}}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert Enum.count(results, &(&1 == {:error, :unknown_fact})) == 7

    corrected =
      Repo.all(
        from f in Fact,
          where:
            f.subject_id == ^ctx.case_triage.id and f.predicate == "note" and
              f.review == :confirmed,
          select: f.id
      )

    assert right.id in corrected
    assert Repo.get!(Fact, wrong.id).retired_at
  end

  @tag spec: "ontic.ontology.req.remember"
  test "decisions recorded in one project at the same moment all land", %{repo: repo} do
    project = Projects.get_by_slug("triage", as: :owner)

    for round <- 1..5 do
      results =
        at_once(repo, 8, fn i ->
          Ontology.remember(:owner, %{
            text: "Round #{round} settles question #{i}.",
            type: "decision",
            project: project
          })
        end)

      assert [] == Enum.reject(results, &match?({:ok, %{outcome: :created}}, &1))
    end
  end

  @tag spec: "ontic.ontology.req.remember"
  test "a decision recorded again while it is revised never deadlocks", %{repo: repo} do
    project = Projects.get_by_slug("triage", as: :owner)

    for round <- 1..5 do
      record =
        &Ontology.capture_agreement(:owner, project, "Interval #{round}", &1, %{"where" => "chat"})

      assert {:ok, _} = record.("Poll every minute.")

      seen =
        Repo.one!(
          from f in Fact,
            join: n in Node,
            on: n.id == f.subject_id,
            where: n.name == ^"Interval #{round}" and f.predicate == "agreement"
        )

      results =
        at_once(repo, 8, fn
          i when rem(i, 2) == 0 -> record.("Poll every #{i} minutes.")
          i -> Ontology.revise_agreement(:owner, seen, "Poll every #{i} hours.")
        end)

      # One wins, and each of the others hears that the decision changed.
      assert [{:ok, _}] = Enum.filter(results, &match?({:ok, _}, &1))

      assert [{:error, :decision_changed}] =
               results |> Enum.reject(&match?({:ok, _}, &1)) |> Enum.uniq()
    end
  end
end
