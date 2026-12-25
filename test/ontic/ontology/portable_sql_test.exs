defmodule Ontic.Ontology.PortableSqlTest do
  # The values the ontology and ledger reads return where a database can
  # differ without an error: JSON scalars, booleans, ids, letter case, order
  # and nulls.
  use Ontic.DataCase, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.platform.portable_sql"

  import Ecto.Query

  alias Ontic.{Ledger, Ontology, Projects, ToolsHelpers}
  alias Ontic.Ontology.{Fact, ImpactScan, Node, Resolver, RuntimeBinding, Source, Timeline}

  setup {ToolsHelpers, :clean_secrets}

  setup do
    {:ok, project} = Projects.create(:owner, %{name: "Queue plans", domain: :work})
    %{project: project}
  end

  defp ledger!(fun) do
    {:ok, {change, result}} =
      Ledger.transact({:system, :fixture}, "fixture", fn change -> {:ok, fun.(change)} end)

    {change, result}
  end

  defp node!(project, kind, name) do
    {:ok, node} = Ontology.create_node(:owner, %{kind: kind, name: name, project_id: project.id})
    node
  end

  defp fact!(subject, predicate, attrs) do
    attrs =
      Map.merge(attrs, %{
        subject_id: subject.id,
        predicate: predicate,
        project_id: subject.project_id
      })

    {:ok, %{fact: fact}} = Ontology.assert(:owner, attrs)
    fact
  end

  defp set!(fact, changes), do: ledger!(fn _ -> Repo.update_all(row(fact), set: changes) end)
  defp row(fact), do: from(f in Fact, where: f.id == ^fact.id)

  describe "fact values" do
    @values [
      {"123", ~s("123")},
      {"1.50", ~s("1.50")},
      {"true", ~s("true")},
      {"null", ~s("null")},
      {"", ~s("")},
      {~s({"a": 1}), ~S("{\"a\": 1}")},
      {~s(say "hé"\n), ~S("say \"hé\"\n")},
      {123, "123"},
      {1.5, "1.5"},
      {true, "true"},
      {false, "false"},
      {["1", 1, nil], ~s(["1", 1, null])},
      {%{"n" => "1"}, ~s({"n": "1"})}
    ]

    @sqlite Application.compile_env(:ontic, :db, :postgres) == :sqlite

    # Postgres writes a space after each comma and colon of the JSON it stores.
    if @sqlite,
      do: defp(stored(json), do: json |> Jason.decode!() |> Jason.encode!()),
      else: defp(stored(json), do: json)

    @set_value if @sqlite,
                 do: "UPDATE facts SET value = $1 WHERE ref = $2",
                 else: "UPDATE facts SET value = $1::text::jsonb WHERE ref = $2"

    test "each value is stored as its own JSON and reads back with its type", %{project: p} do
      fact = p |> node!(:ticket, "Values") |> fact!("note", %{value: "x"})

      for {value, json} <- @values do
        set!(fact, value: value)

        assert Repo.one(from f in row(fact), select: fragment("CAST(? AS text)", f.value)) ==
                 stored(json)

        assert Repo.reload!(fact).value === value
        assert Repo.exists?(from f in row(fact), where: f.value == ^value)
      end
    end

    test "a value stored by an earlier release reads back the same", %{project: p} do
      fact = p |> node!(:ticket, "Values") |> fact!("note", %{value: "x"})

      for {value, json} <- @values do
        ledger!(fn _ ->
          Repo.query!(@set_value, [json, fact.ref])
        end)

        assert Repo.reload!(fact).value === value
      end
    end
  end

  test "a loop is found in the direction the link runs, and only there", %{project: p} do
    [a, b, c] = for name <- ~w(PS-1 PS-2 PS-3), do: node!(p, :ticket, name)
    fact!(a, "blocked_by", %{object_id: b.id})
    fact!(b, "blocked_by", %{object_id: c.id})

    link =
      &Ontology.assert(:owner, %{subject_id: &1.id, predicate: "blocked_by", object_id: &2.id})

    assert {:error, :cycle} = link.(c, a)
    assert {:ok, _} = link.(a, c)
  end

  test "a notice carries text ids in order, once each, and no null project", %{project: p} do
    {:ok, other} = Projects.create(:owner, %{name: "Other", domain: :work})

    %{home_instance_id: home} = Repo.get!(Node, p.node_id)

    {change, _} =
      ledger!(fn _ ->
        for {project_id, name} <- [{p.id, "a"}, {other.id, "b"}, {p.id, "c"}, {nil, "d"}] do
          Repo.insert!(%Node{
            kind_key: "ticket",
            name: name,
            name_key: "notice " <> name,
            domain: :work,
            home_instance_id: home,
            project_id: project_id
          })
        end

        Repo.insert!(%Source{
          kind: :manual,
          locator: %{},
          locator_key: Ecto.UUID.generate(),
          observed_at: DateTime.utc_now()
        })
      end)

    assert Ledger.notice(change.id) == %{
             change_id: change.id,
             tables: ["nodes", "sources"],
             project_ids: Enum.sort([p.id, other.id])
           }

    unknown = Ecto.UUID.generate()
    assert Ledger.notice(unknown) == %{change_id: unknown, tables: [], project_ids: []}
  end

  test "neighbors read each link's direction, not a truthy number", %{project: p} do
    [a, b, c] = for name <- ~w(PN-1 PN-2 PN-3), do: node!(p, :ticket, name)
    fact!(a, "relates_to", %{object_id: b.id})
    fact!(c, "relates_to", %{object_id: a.id})

    links = fn opts ->
      for n <- Ontology.neighbors(a.id, opts), do: {n.node.name, n.predicate, n.direction}
    end

    assert links.([]) == [{"PN-2", "relates_to", :out}, {"PN-3", "relates_to", :in}]
    assert links.(direction: :out) == [{"PN-2", "relates_to", :out}]
    assert links.(direction: :in) == [{"PN-3", "relates_to", :in}]

    assert [%{node: %{name: "PN-3"}, direction: :in, hop: 2}] =
             b.id |> Ontology.neighbors(depth: 2) |> Enum.filter(&(&1[:hop] == 2))
  end

  test "a timeline page knows whether an older one follows, and what a write did", %{project: p} do
    queue = node!(p, :decision, "Queue")
    first = fact!(queue, "note", %{value: "Trial ends Monday"})
    {:ok, _} = Ontology.confirm(:owner, first.id)

    assert %{entries: entries, before: before} = Timeline.page(p, limit: 1)
    assert [:confirmed] == for(%{action: action} <- entries, do: action)
    assert %DateTime{} = before

    assert %{entries: entries, before: nil} = Timeline.page(p, limit: 50, before: before)
    assert [{:decision, nil}] == for(%{action: action} = e <- entries, do: {e.kind, action})

    # Only the exact word marks a confirmation.
    set!(first, review: :unreviewed)

    {:ok, _} =
      Ledger.transact(:owner, "confirmed by script", fn _ ->
        {:ok, Repo.update_all(row(first), set: [review: :confirmed])}
      end)

    assert %{entries: entries} = Timeline.page(p, limit: 1)
    assert [nil] == for(%{action: action} <- entries, do: action)
  end

  test "a path rule is matched with its case and its whole prefix", %{project: p} do
    # Unreviewed and changed by an agent, so only its text can exempt a note.
    rules =
      for {name, rule} <- [a: "protect:lib", b: "Protect:lib", c: "protect", d: "x protect:lib"] do
        fact = p |> node!(:decision, "Rule #{name}") |> fact!("note", %{value: "Rule #{name}"})

        set!(fact,
          qualifiers: %{"applies_to" => rule},
          review: :unreviewed,
          agent_changed: true
        )

        {rule, fact}
      end

    plain = p |> node!(:decision, "Plain") |> fact!("note", %{value: "Plain"})
    set!(plain, qualifiers: %{}, review: :unreviewed, agent_changed: true)

    read = for {_ref, _at, rule} <- Resolver.rules(p.id, :work), do: rule
    assert Enum.sort(read) == [nil, "Protect:lib", "protect", "x protect:lib"]

    # The owner's own insert proves a rule that no agent changed since.
    set!(rules |> hd() |> elem(1), agent_changed: false)
    assert "protect:lib" in for({_ref, _at, rule} <- Resolver.rules(p.id, :work), do: rule)
  end

  test "reference rows keep the newest fact per item and leave out receipts", %{project: p} do
    project_node = Repo.get!(Node, p.node_id)
    ticket = node!(p, :ticket, "PR-1")
    at = ~U[2026-02-01 09:00:00.000000Z]

    receipt = "SHIPPED LIVE \nfor everyone at abc1234\n"

    [kept, plain, shipped, tie_a, tie_b, old] =
      for {subject, predicate, value, inserted_at} <- [
            {project_node, "note", "Not shipped live at abc1234", DateTime.add(at, -9)},
            {project_node, "note", "Shipped live at some point", at},
            {project_node, "note", receipt, DateTime.add(at, 9)},
            {ticket, "note", "one", at},
            {ticket, "note", "two", at},
            {ticket, "note", "zero", DateTime.add(at, -9)}
          ] do
        fact = fact!(subject, predicate, %{value: value})
        set!(fact, inserted_at: inserted_at)
        fact
      end

    refs = Resolver.read(p).reference |> Enum.map(& &1.ref)
    assert plain.ref in refs
    assert max(tie_a.ref, tie_b.ref) in refs
    for gone <- [kept, shipped, old], do: refute(gone.ref in refs)
    refute min(tie_a.ref, tie_b.ref) in refs
  end

  test "a deploy receipt is known by its whole text, and only live ones are read", %{project: p} do
    project_node = Repo.get!(Node, p.node_id)

    [retired, replaced, live] =
      for at <- 1..3 do
        fact = fact!(project_node, "note", %{value: "note #{at}"})
        set!(fact, inserted_at: DateTime.add(~U[2026-02-01 09:00:00.000000Z], at))
        fact
      end

    set!(retired, value_text: "Shipped live at aaaaaaa", retired_at: DateTime.utc_now())
    set!(replaced, value_text: "Shipped live at bbbbbbb", status: :replaced)

    for {text, receipt?} <- [
          {"Shipped live at abc1234", true},
          {"DEPLOYED TO main, pid 99.", true},
          {"Deploy receipt for deploy abc-1234", true},
          {"live on two hosts\nat abc1234", true},
          {"Batch 12 shipped live at abc1234", true},
          {"batch  #3  Live on main pid 4", true},
          {"batch shipped live at abc1234", false},
          {"Batch 12 is live at abc1234", false},
          {"Shipped live at some point", false},
          {"shipped lively at abc1234", false},
          {" shipped live at abc1234", false},
          {"We shipped live at abc1234", false},
          {"Shipped live at abc1234z", false},
          {nil, false}
        ] do
      set!(live, value_text: text)
      {refs, texts} = read_with_texts(p)
      assert live.ref in refs == not receipt?, inspect(text)
      refute Enum.any?(texts, &(&1 =~ "aaaaaaa" or &1 =~ "bbbbbbb"))
      if receipt?, do: assert(texts == [text])
    end

    set!(live, value_text: "An ordinary note")
    assert {_, []} = read_with_texts(p)
  end

  # The reference refs, and the note texts the receipt check loaded for them.
  defp read_with_texts(project) do
    test = self()
    id = make_ref()

    :telemetry.attach(
      id,
      [:ontic, :repo, :query],
      fn _, _, %{query: sql, result: result}, _ ->
        with true <- self() == test and sql =~ "'deploy receipt '",
             {:ok, %{columns: [_, _], rows: rows}} <- result,
             do: send(test, {id, Enum.map(rows, &List.last/1)})
      end,
      nil
    )

    refs = Resolver.read(project).reference |> Enum.map(& &1.ref)
    :telemetry.detach(id)
    assert_received {^id, texts}
    {refs, texts}
  end

  test "a fact's sources are gone only when it has some and each one is", %{project: p} do
    ticket = node!(p, :ticket, "Gone")
    now = DateTime.utc_now()

    facts =
      for {name, gone} <- [none: [], all: [now, now], some: [now, nil], live: [nil]] do
        fact = fact!(ticket, "note", %{value: "#{name}"})

        ledger!(fn _ ->
          Repo.delete_all(
            from fs in "fact_sources", where: fs.fact_id == type(^fact.id, Ecto.UUID)
          )

          for gone_at <- gone do
            source =
              Repo.insert!(%Source{
                kind: :manual,
                locator: %{},
                locator_key: Ecto.UUID.generate(),
                observed_at: now,
                gone_at: gone_at,
                project_id: p.id
              })

            Repo.insert!(%Ontology.FactSource{fact_id: fact.id, source_id: source.id})
          end
        end)

        {name, fact.id}
      end

    ids = Keyword.values(facts)

    for personal? <- [true, false] do
      assert Ontology.missing_origins_for(ids, personal?) == MapSet.new([facts[:all]])
    end
  end

  test "as_of gives back typed old values, nulls included", %{project: p} do
    ticket = node!(p, :ticket, "As of")
    from = ~U[2026-01-02 03:04:05.000006Z]
    [fact, next] = for v <- ~w(one two), do: fact!(ticket, "note", %{value: v})

    set!(fact, agent_changed: true, valid_from: from, replaced_by_id: next.id)
    held = DateTime.utc_now()
    set!(fact, agent_changed: false, valid_from: nil, replaced_by_id: nil, valid_to: from)

    read = fn opts ->
      ticket.id
      |> Ontology.facts_for([as: {:agent, :work}] ++ opts)
      |> Enum.find(&(&1.id == fact.id))
      |> Map.take([:agent_changed, :valid_from, :valid_to, :replaced_by_id])
    end

    assert read.(as_of: held) ==
             %{agent_changed: true, valid_from: from, valid_to: nil, replaced_by_id: next.id}

    assert read.([]) ==
             %{agent_changed: false, valid_from: nil, valid_to: from, replaced_by_id: nil}
  end

  @tag skip: awaits(:search)
  test "a near match is one pair with the lower id first", %{project: p} do
    nodes = for name <- ["Quokka migration", "Quokka migrations"], do: node!(p, :ticket, name)
    [low, high] = nodes |> Enum.map(& &1.id) |> Enum.sort()

    assert [%{a: %{id: ^low}, b: %{id: ^high}, similarity: near}] =
             Ontology.near_matches(project_id: p.id, kind: :ticket)

    assert is_float(near) and near > 0.5
  end

  test "an alias finds its node only by its whole normalized name", %{project: p} do
    node = node!(p, :ticket, "Primary name")

    ledger!(fn _ ->
      Repo.update_all(from(n in Node, where: n.id == ^node.id),
        set: [alias_keys: ["other", "b_c"]]
      )
    end)

    assert %{id: id} = Ontology.node_named(:ticket, "B_C", domain: :work)
    assert id == node.id
    refute Ontology.node_named(:ticket, "bxc", domain: :work)
  end

  test "a blocked worker is found by a decision its rules hold, whatever the value", %{project: p} do
    {:ok, p} = Projects.update(:owner, p, %{workdir: "/nonexistent"})
    Ontic.Bw.Store.put_for_test(%{path: "/nonexistent", domain: :work}, [])

    {:ok, %{fact: old}} = Ontology.capture_agreement(:owner, p, "Queue", "Use Redis", %{})
    {:ok, %{fact: new}} = Ontology.revise_agreement(:owner, old, "Use Postgres")
    pick = %{harness: nil, profile: nil, model: nil}

    for {id, revisions} <- [{"w1", %{new.ref => "now"}}, {"w2", %{new.ref => nil}}, {"w3", %{}}],
        do: RuntimeBinding.save(:queue, id, p.id, pick, revisions, true)

    assert %{will: will} = ImpactScan.run(p, new.ref)
    assert Enum.sort(will) == ["queue w1 is blocked", "queue w2 is blocked"]
  end
end
