defmodule Ontic.Ontology.SyncTest do
  # Two machines are two databases of one test, one after the other: what one hands out as
  # rows, the next takes in.
  use Ontic.DataCase, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.ontology.req.fact_sync"

  alias Ontic.{Context, Instances, Ledger, Ontology, Projects, Settings, TestEnv}

  alias Ontic.Ontology.{
    Conflict,
    Derivation,
    Fact,
    FactSource,
    Kind,
    LinkKind,
    Node,
    Resolver,
    Source,
    Sync
  }

  alias Ontic.Ontology.Sync.{Receipt, Refused, Said, Waiting}
  alias Ontic.Pending.Item
  alias Ontic.Safety.Switches
  alias OnticWeb.MemoryFacts
  alias OnticWeb.ProjectLive.Facts

  @all Enum.to_list(0..255)

  setup do
    TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Clean)
    :ok
  end

  # Runs `fun` on another machine's database, with its own project of the same name.
  defp elsewhere(fun) do
    Task.async(fn -> isolated(fn -> fun.(project()) end) end)
    |> Task.await(to_timeout(second: 30))
  end

  defp project(name \\ "Kite shop") do
    {:ok, project} = Projects.create(:owner, %{name: name, domain: :work})
    project
  end

  defp node(project, kind, name) do
    {:ok, node} = Ontology.create_node(:owner, %{kind: kind, name: name, project_id: project.id})
    node
  end

  defp fact(project, subject, predicate, object, opts \\ []) do
    attrs = %{subject_id: subject.id, predicate: predicate, project_id: project.id}

    attrs =
      if match?(%Node{}, object),
        do: Map.put(attrs, :object_id, object.id),
        else: Map.put(attrs, :value, object)

    {:ok, %{fact: fact}} = Ontology.assert(:owner, Map.merge(attrs, Map.new(opts)))
    fact
  end

  # Marks are kept until a change is announced, and a test's commits are not.
  defp marks(project) do
    Sync.Digests.changed(project.id)
    Sync.ids(project, @all)
  end

  defp all(project) do
    %{rows: rows, held: held} = Sync.export(project, Map.keys(marks(project)))
    assert held == %{}
    rows
  end

  # The rows as they look on the way from a machine with this name.
  defp sent(rows, name), do: rename(rows, Instances.name(), name)
  defp back(rows, name), do: rename(rows, name, Instances.name())

  defp rename(rows, from, to) do
    for row <- rows do
      Map.update!(row, "sources", fn sources ->
        for source <- sources do
          Map.update!(source, "locator", fn
            %{"machine" => ^from} = locator -> %{locator | "machine" => to}
            locator -> locator
          end)
        end
      end)
    end
  end

  defp take!(project, rows) do
    {:ok, done} = Sync.import(project, "north", rows)
    assert done.refused == %{}
    done
  end

  # Both sides say the same of every fact. Answers what differs, by fact and field.
  defp differs(a, b) do
    a = Map.new(a, &{&1["id"], &1})
    b = Map.new(b, &{&1["id"], &1})

    for id <- Enum.uniq(Map.keys(a) ++ Map.keys(b)),
        field <- Map.keys(a[id] || b[id]),
        # When it was last written differs, and a machine's own name is in the mark.
        field not in ~w(updated_at mark),
        a[id][field] != b[id][field],
        do: {id, field, a[id][field], b[id][field]}
  end

  defp count(schema), do: Repo.aggregate(schema, :count)

  defp counters(id),
    do: Repo.one!(from f in Fact, where: f.id == ^id, select: {f.life_rev, f.review_rev})

  # A project with one fact of each shape. Answers the facts by a name.
  defp stock(project) do
    kite = node(project, "person", "Robin Reed")
    shop = node(project, "ticket", "Repair the spools")

    slack = %{
      kind: :slack_message,
      locator: %{"channel" => "C1", "ts" => "1.1"},
      excerpt: "the red one flies best"
    }

    turn = %{kind: :harness_turn, locator: %{"session_id" => Ecto.UUID.generate(), "turn" => 3}}

    plain = fact(project, kite, "note", "flies on Sundays", sources: [slack, turn])
    linked = fact(project, shop, "relates_to", kite)
    old = fact(project, shop, "status", "open", valid_from: ~U[2026-12-01 09:00:00Z])

    {:ok, %{fact: new}} =
      Ontology.replace(:owner, old.id, %{value: "done", valid_from: ~U[2026-12-02 09:00:00Z]}, [])

    wrong = fact(project, kite, "note", "hates wind", qualifiers: %{"role" => "rule"})
    {:ok, %{fact: right}} = Ontology.correct(:owner, wrong.id, %{value: "loves wind"})
    gone = fact(project, kite, "note", "sells boats")
    {:ok, _} = Ontology.retract(:owner, gone.id)
    derived = fact(project, kite, "note", "is free on Mondays", derived_from: [plain.id])

    %{
      plain: plain,
      linked: linked,
      old: old,
      new: new,
      wrong: wrong,
      right: right,
      gone: gone,
      derived: derived
    }
    |> Map.new(fn {name, fact} -> {name, fact.id} end)
  end

  describe "the counters" do
    test "go up with the life and the review, whoever writes, and not with a conflict" do
      project = project()
      ticket = node(project, "ticket", "Repair the spools")
      a = fact(project, ticket, "status", "open")
      assert counters(a.id) == {1, 1}

      b = fact(project, ticket, "status", "done")
      assert Repo.get!(Fact, a.id).status == :conflict
      assert counters(a.id) == {1, 1}

      conflict = Repo.get_by!(Conflict, status: :open)
      {:ok, _} = Ontology.resolve_conflict(:owner, conflict.id, :b)
      assert counters(a.id) == {2, 1}
      assert counters(b.id) == {1, 1}

      {:ok, confirmed} = Ontology.confirm(:owner, b.id)
      assert counters(b.id) == {1, 2}
      assert confirmed.id == b.id

      {:ok, _} =
        Ledger.transact(:owner, "all at once", fn _change ->
          {:ok, Repo.update_all(Fact, set: [retired_at: DateTime.utc_now()])}
        end)

      assert counters(a.id) == {3, 1}
      assert counters(b.id) == {2, 2}
    end

    test "go up with an undo too" do
      project = project()
      robin = node(project, "person", "Robin Reed")
      fact = fact(project, robin, "note", "flies on Sundays")
      {:ok, %{change_id: change}} = retracted(fact)
      assert counters(fact.id) == {2, 1}
      {:ok, _} = Ontology.undo(:owner, change)
      assert counters(fact.id) == {3, 1}
      assert Fact.standing?(Repo.get!(Fact, fact.id))
    end

    test "leave one history row for each write" do
      project = project()
      robin = node(project, "person", "Robin Reed")
      fact = fact(project, robin, "note", "flies on Sundays")
      {:ok, _} = Ontology.confirm(:owner, fact.id)

      assert ["INSERT", "UPDATE"] =
               Repo.all(
                 from r in "change_rows",
                   where: r.table_name == "facts" and r.row_id == ^fact.id,
                   order_by: r.op,
                   select: r.op
               )
    end
  end

  defp retracted(fact) do
    {:ok, _} = Ontology.retract(:owner, fact.id)

    change =
      Repo.one!(
        from c in Ledger.Change,
          where: like(c.reason, "Retracted%"),
          order_by: [desc: c.at],
          limit: 1
      )

    {:ok, %{change_id: change.id}}
  end

  describe "a project on a second machine" do
    test "has every fact with its id, ref, state, links and sources, in any order" do
      {ids, rows, marks, refs} =
        elsewhere(fn project ->
          ids = stock(project)
          refs = Map.new(Repo.all(from f in Fact, select: {f.id, f.ref}))
          {ids, all(project), marks(project), refs}
        end)

      project = project()
      changes = count(Ledger.Change)
      cards = count(Item)

      for row <- Enum.shuffle(sent(rows, "north")), do: take!(project, [row])

      assert Map.keys(marks(project)) == Map.keys(marks)
      assert project |> all() |> back("north") |> differs(rows) == []
      assert Map.new(Repo.all(from f in Fact, select: {f.id, f.ref})) == refs

      assert Repo.get!(Fact, ids.old).replaced_by_id == ids.new
      assert %Fact{status: :replaced, end_reason: :superseded} = Repo.get!(Fact, ids.old)
      assert Repo.get!(Fact, ids.right).corrected_from_id == ids.wrong
      assert Repo.get!(Fact, ids.right).review == :confirmed
      assert Repo.get!(Fact, ids.gone).retired_at
      assert Repo.get_by!(Derivation, derived_fact_id: ids.derived).premise_fact_id == ids.plain
      assert count(Waiting) == 0

      # The turn lies on the other machine, the message anywhere.
      sources =
        Repo.all(
          from s in Source,
            join: fs in FactSource,
            on: fs.source_id == s.id,
            where: fs.fact_id == ^ids.plain
        )

      assert %{locator: %{"machine" => "north"}} = Enum.find(sources, &(&1.kind == :harness_turn))
      slack = Enum.find(sources, &(&1.kind == :slack_message))
      assert slack.locator == %{"channel" => "C1", "ts" => "1.1"}

      assert count(Item) == cards
      assert count(Ledger.Change) == changes + length(rows)
      assert Repo.all(from r in Receipt, select: r.machine, distinct: true) == ["north"]

      # A second time changes nothing and leaves nothing.
      changes = count(Ledger.Change)
      done = take!(project, sent(rows, "north"))
      assert %{new: 0, changed: 0} = done
      assert done.same == length(rows)
      assert count(Ledger.Change) == changes
    end

    test "writes one history row for a whole batch, and says that facts changed" do
      rows = elsewhere(&(stock(&1) && all(&1)))
      project = project()
      assert %{new: new, changed: 0} = take!(project, sent(rows, "north"))
      assert new == length(rows)

      receipt = Repo.one!(Receipt)
      assert Enum.sort(receipt.fact_ids) == rows |> Enum.map(& &1["id"]) |> Enum.sort()

      assert ["fact_sync_receipts"] =
               Repo.all(
                 from r in "change_rows",
                   where: r.change_id == type(^receipt.change_id, Ecto.UUID),
                   select: r.table_name
               )

      notice = Ledger.notice(receipt.change_id)
      assert "facts" in notice.tables
      assert notice.project_ids == [project.id]
      assert "facts:global" in Ledger.Listener.topics(notice, Ledger.Schema.modules())
    end

    test "says who wrote a fact" do
      rows = elsewhere(&(stock(&1) && all(&1)))
      project = project()
      take!(project, for(row <- rows, do: %{row | "by" => "Kestrel"}))
      assert Repo.all(from f in Fact, distinct: true, select: f.written_by) == ["Kestrel"]
      assert %{rows: [%{"by" => "Kestrel"} | _]} = Sync.export(project, [hd(rows)["id"]])
    end
  end

  describe "a change on two sides" do
    test "each machine changed the same fact: both ends say the same" do
      {id, first} =
        elsewhere(fn project ->
          fact = fact(project, node(project, "person", "Robin Reed"), "note", "flies on Sundays")
          {fact.id, all(project)}
        end)

      # The south retracts it.
      {south, south_marks} =
        elsewhere(fn project ->
          take!(project, first)
          {:ok, _} = Ontology.retract(:owner, id)
          {all(project), marks(project)}
        end)

      # The north confirms it, and then hears of the south.
      {north, north_marks} =
        elsewhere(fn project ->
          take!(project, first)
          {:ok, _} = Ontology.confirm(:owner, id)
          assert marks(project) != south_marks
          assert %{changed: 1} = take!(project, south)
          {all(project), marks(project)}
        end)

      project = project()
      take!(project, south)
      assert %{changed: 1} = take!(project, north)
      assert marks(project) == north_marks
      assert %Fact{review: :confirmed, retired_at: %DateTime{}} = Repo.get!(Fact, id)

      # A fact that was here keeps its history.
      assert Repo.exists?(
               from r in "change_rows",
                 where: r.table_name == "facts" and r.row_id == ^id and r.op == "UPDATE"
             )
    end

    test "both machines wrote the same statement: the older id stays, with both sources" do
      say = fn project, ts ->
        source = %{kind: :slack_message, locator: %{"channel" => "C1", "ts" => ts}}
        robin = node(project, "person", "Robin Reed")
        fact(project, robin, "note", "flies on Sundays", sources: [source]).id
      end

      {older, rows} = elsewhere(&{say.(&1, "1"), all(&1)})

      {newer, mine, there} =
        elsewhere(fn project ->
          newer = say.(project, "2")
          {:ok, _} = Ontology.confirm(:owner, newer)
          mine = all(project)
          take!(project, rows)
          {newer, mine, all(project)}
        end)

      project = project()
      take!(project, rows)
      take!(project, mine)
      assert differs(all(project), there) == []

      assert %Fact{status: :current, review: :confirmed} = Repo.get!(Fact, older)

      assert %Fact{status: :replaced, end_reason: :merged, replaced_by_id: ^older} =
               Repo.get!(Fact, newer)

      assert Repo.aggregate(from(fs in FactSource, where: fs.fact_id == ^older), :count) == 2
      assert {:ok, _} = Ontology.explain(newer)
    end

    test "a disagreement opens a conflict without a card, and the answer closes it elsewhere" do
      status = fn project, value ->
        fact(project, node(project, "ticket", "Repair the spools"), "status", value).id
      end

      {open, rows} = elsewhere(&{status.(&1, "open"), all(&1)})
      {done, more} = elsewhere(&{status.(&1, "done"), all(&1)})

      for keep <- [:a, :both] do
        answer =
          elsewhere(fn project ->
            take!(project, rows ++ more)
            conflict = Repo.get_by!(Conflict, status: :open)
            {:ok, _} = Ontology.resolve_conflict(:owner, conflict.id, keep)
            all(project)
          end)

        elsewhere(fn project ->
          cards = count(Item)
          take!(project, rows)
          take!(project, more)
          assert count(Item) == cards
          assert %Conflict{} = Repo.get_by!(Conflict, status: :open)
          assert Repo.all(from f in Fact, select: f.status) == [:conflict, :conflict]

          take!(project, answer)
          refute Repo.get_by(Conflict, status: :open)

          standing = Repo.all(from f in Fact, where: f.status == :current, select: f.id)
          assert length(standing) == if(keep == :both, do: 2, else: 1)
          assert standing -- [open, done] == []

          # What came first tells it nothing new.
          assert %{changed: 0} = take!(project, rows ++ more)
          refute Repo.get_by(Conflict, status: :open)
        end)
      end
    end
  end

  describe "while linked facts do not count as confirmed here" do
    @describetag spec: "ontic.ontology.req.linked_facts_wait"

    @rule %{"applies_to" => "protect:lib/vault"}

    # The two machines share the settings of one test, so the switch is off around each import.
    defp take_off!(project, rows) do
      :ok = Settings.put_now(:owner, "linked_facts_confirmed", false)
      done = take!(project, rows)
      :ok = Settings.put_now(:owner, "linked_facts_confirmed", true)
      done
    end

    defp robin(project), do: node(project, "person", "Robin Reed")
    defp read(id), do: Repo.get!(Fact, id)
    defp standing, do: Enum.filter(Repo.all(Fact), &Fact.standing?/1)
    defp waiting(id), do: Repo.get(Said, id)
    defp asked_by(filter), do: MemoryFacts.page(wanted(filter), nil, Facts.labels()).rows

    defp wanted(filter) do
      %{tab: "facts", review_filter: filter, domain: nil, project_filter: nil, kind_filter: nil}
      |> Map.merge(%{subject_filter: nil, q: nil})
    end

    # A fact that the owner confirmed on the other machine, and what that one hands out.
    defp confirmed_there do
      elsewhere(fn project ->
        fact = fact(project, robin(project), "note", "flies on Sundays")
        {:ok, _} = Ontology.confirm(:owner, fact.id)
        {fact.id, all(project), marks(project)}
      end)
    end

    # The same after `change` there.
    defp then_there(rows, change) do
      elsewhere(fn project ->
        take!(project, rows)
        change.(project)
        {all(project), marks(project)}
      end)
    end

    # Two open transactions cannot hold one fact, so each machine is done before the next starts.
    test "a fact that was confirmed there waits here, and nobody sends it again" do
      {id, rows, there} = confirmed_there()

      {mine, mine_marks} =
        elsewhere(fn project ->
          assert %{new: 1} = take_off!(project, rows)
          assert %Fact{review: :unreviewed, status: :current, written_by: "Owner"} = read(id)
          assert marks(project) == there
          assert %{same: 1, new: 0, changed: 0} = take_off!(project, rows)
          assert project |> all() |> differs(rows) == []
          # An agent may replace it, as any fact that nobody confirmed here.
          refute Ontology.owners_words?(read(id))

          # Their own review counts, and travels once.
          {:ok, _} = Ontology.confirm(:owner, id)
          assert read(id).review == :confirmed
          assert marks(project) != there
          assert %{changed: 0} = take_off!(project, rows)
          assert read(id).review == :confirmed
          {all(project), marks(project)}
        end)

      assert {_rows, ^mine_marks} = then_there(rows, &take!(&1, mine))
    end

    test "a fact that was here unreviewed stays so, and a confirmed one stays confirmed" do
      {id, first} =
        elsewhere(fn project ->
          fact = fact(project, robin(project), "note", "flies on Sundays")
          {fact.id, all(project)}
        end)

      {sure, sure_marks} = then_there(first, fn _ -> {:ok, _} = Ontology.confirm(:owner, id) end)

      here = fn project ->
        take_off!(project, first)
        assert waiting(id) == nil
        assert %{changed: 1} = take_off!(project, sure)
        assert read(id).review == :unreviewed
        assert marks(project) == sure_marks
        {:ok, _} = Ontology.confirm(:owner, id)
        all(project)
      end

      # Confirmed here, and then taken back there.
      {unsure, unsure_marks} =
        here
        |> elsewhere()
        |> then_there(fn _ ->
          {:ok, _} =
            Ledger.transact(:owner, "unsure", fn _ ->
              {:ok, Repo.update_all(Fact, set: [review: :unreviewed])}
            end)
        end)

      project = project()
      here.(project)
      assert %{changed: 1} = take_off!(project, unsure)
      assert read(id).review == :confirmed
      assert marks(project) == unsure_marks
    end

    test "an end of a fact that was confirmed here waits, and the owner keeps it or ends it" do
      {id, rows, _there} = confirmed_there()

      {ended, ended_marks} =
        then_there(rows, fn _ -> {:ok, _} = Ontology.retract(:owner, id) end)

      here = fn project ->
        take!(project, rows)
        assert %{changed: 1} = take_off!(project, ended)
        assert Fact.standing?(read(id))
        assert marks(project) == ended_marks
        assert %{same: 1, changed: 0} = take_off!(project, ended)

        # It waits for the owner, wherever a fact that needs review does.
        assert %{needs_review: true, there: %{what: "ended", machine: "north"}} =
                 Ontology.review_state(read(id))

        assert [%{fact: %{id: ^id, there: %{what: "ended", machine: "north"}}}] =
                 asked_by("needs_review")

        assert MapSet.member?(Ontology.needs_review_for([id]), id)
      end

      elsewhere(fn project ->
        here.(project)
        assert {:error, :owner_only} = Ontology.as_there({:system, :test}, id)
        assert :ok = Ontology.as_there(:owner, id)
        assert %Fact{end_reason: :retracted, retired_at: %DateTime{}} = read(id)
        assert marks(project) == ended_marks
        assert {:error, _} = Ontology.as_there(:owner, id)
      end)

      for keep <- [&Ontology.confirm(:owner, &1), &Ontology.confirm_all(:owner, [&1])] do
        {kept, kept_marks} =
          elsewhere(fn project ->
            here.(project)
            {:ok, _} = keep.(id)
            assert %{needs_review: false, there: %{what: nil}} = Ontology.review_state(read(id))
            assert asked_by("needs_review") == []
            # What the other machine said before tells it nothing new.
            assert %{changed: 0} = take_off!(project, ended)
            assert Fact.standing?(read(id))
            {all(project), marks(project)}
          end)

        then_there(ended, fn there ->
          take!(there, kept)
          assert Fact.standing?(read(id))
          assert marks(there) == kept_marks
        end)
      end
    end

    # A rule that the owner confirmed on both machines.
    defp rule_everywhere do
      elsewhere(fn project ->
        vault = node(project, "decision", "Vault")
        fact = fact(project, vault, "note", "Ask first", qualifiers: @rule)
        {:ok, _} = Ontology.confirm(:owner, fact.id)
        {fact.id, all(project)}
      end)
    end

    defp rewrite!(id, set) do
      {:ok, _} =
        Ledger.transact({:system, :test}, "Rewritten", fn _ ->
          {:ok, Repo.update_all(from(f in Fact, where: f.id == ^id), set: set)}
        end)
    end

    defp protects(project),
      do: for({ref, _at, "protect:lib/vault"} <- Resolver.rules(project.id, :work), do: ref)

    # Both machines hold the same after `mine` comes back, whether the other one runs a release
    # from before the switch, which takes all as it comes, or has it off too.
    defp settled_with(rows, mine, mine_marks) do
      for take <- [&take!/2, &take_off!/2] do
        then_there(rows, fn there ->
          take.(there, mine)
          assert marks(there) == mine_marks
          assert %{changed: 0, new: 0} = take.(there, mine)
        end)
      end
    end

    test "a rule that was confirmed here keeps its dates and qualifiers until the owner decides" do
      {id, rows} = rule_everywhere()
      now = DateTime.utc_now()
      later = DateTime.add(now, 30, :day)

      for set <- [[qualifiers: %{}], [valid_from: later], [valid_to: now]] do
        {changed, there} = then_there(rows, fn _ -> rewrite!(id, set) end)

        here = fn project ->
          take!(project, rows)
          before = Map.take(read(id), [:qualifiers, :valid_from, :valid_to])
          assert %{changed: 1} = take_off!(project, changed)
          assert Map.take(read(id), [:qualifiers, :valid_from, :valid_to]) == before
          assert protects(project) == [read(id).ref]

          assert marks(project) == there
          assert project |> all() |> differs(changed) == []
          assert %{same: 1, changed: 0} = take_off!(project, changed)
          assert [%{fact: %{there: %{what: "changed"}}}] = asked_by("needs_review")
        end

        {kept, kept_marks} =
          elsewhere(fn project ->
            here.(project)
            {:ok, _} = Ontology.confirm(:owner, id)
            assert asked_by("needs_review") == []
            assert %{changed: 0} = take_off!(project, changed)
            assert protects(project) == [read(id).ref]
            {all(project), marks(project)}
          end)

        settled_with(changed, kept, kept_marks)

        elsewhere(fn project ->
          here.(project)
          assert :ok = Ontology.as_there(:owner, id)
          assert protects(project) == []
          assert marks(project) == there
          assert {:ok, _} = Ontology.undo(:owner, Facts.last_change(id))
          assert protects(project) == [read(id).ref]
        end)
      end
    end

    test "a confirmed rule that is written again there without its path keeps it here" do
      {id, rows} = rule_everywhere()

      {again, there} =
        then_there(rows, fn project ->
          {:ok, _} = Ontology.retract(:owner, id)
          source = %{kind: :slack_message, locator: %{"channel" => "C1", "ts" => "9.1"}}
          source = Map.put(source, :observed_at, DateTime.add(DateTime.utc_now(), 60))

          fact(project, node(project, "decision", "Vault"), "note", "Ask first",
            sources: [source]
          )
        end)

      {first, rest} = Enum.split_with(again, &(&1["id"] == id))

      for parts <- [[again], [first, rest]] do
        {kept, kept_marks} =
          elsewhere(fn project ->
            take!(project, rows)
            for part <- parts, do: take_off!(project, part)
            assert [%Fact{review: :confirmed, qualifiers: @rule} = last] = standing()
            assert last.id != id
            assert protects(project) == [last.ref]
            assert marks(project) == there
            assert %{new: 0, changed: 0} = take_off!(project, again)
            assert [%{fact: %{there: %{what: "changed"}}}] = asked_by("needs_review")

            {:ok, _} = Ontology.confirm(:owner, last.id)
            assert asked_by("needs_review") == []
            assert %{changed: 0} = take_off!(project, again)
            {all(project), marks(project)}
          end)

        settled_with(again, kept, kept_marks)
      end
    end

    test "a replacement from there leaves a decision that was confirmed here until the owner agrees" do
      {old, rows} =
        elsewhere(fn project ->
          fact = fact(project, node(project, "decision", "Old queue"), "note", "Use Redis")
          {:ok, _} = Ontology.confirm(:owner, fact.id)
          {fact.id, all(project)}
        end)

      {replaced, there} =
        then_there(rows, fn project ->
          new = node(project, "decision", "New queue")
          {:ok, _} = Ontology.confirm(:owner, fact(project, new, "note", "Use Postgres").id)
          fact(project, new, "supersedes", Repo.get!(Node, read(old).subject_id))
        end)

      project = project()
      take!(project, rows)
      take_off!(project, replaced)
      :ok = Settings.put_now(:owner, "linked_facts_confirmed", false)
      assert marks(project) == there
      link = Repo.get_by!(Fact, predicate: "supersedes")
      now = DateTime.add(DateTime.utc_now(), 60)
      ids = [read(old).subject_id]

      lists = fn ->
        for opts <- [[], [start_list: :in_order]] do
          {lines, _pins} = Context.claims(project, :work, now, %{}, opts)
          Enum.join(lines, "\n")
        end
      end

      for list <- lists.(), do: assert(list =~ "Use Redis")
      refute Enum.join(lists.()) =~ "superseded by"
      assert Resolver.replacing(ids, :work) == %{}

      # It waits with its own words, in both lists of Memory and on the project's page.
      assert %{there: %{what: "replaces"}} = Ontology.review_state(link)
      assert link.id in for(%{fact: fact} <- asked_by("needs_review"), do: fact.id)
      decisions = %{wanted("needs_review") | tab: "decisions"}

      assert link.id in for(
               row <- MemoryFacts.page(decisions, nil, Facts.labels()).rows,
               do: row.fact.id
             )

      assert link.id in for(fact <- Resolver.agreements(project).attention, do: fact.id)

      {:ok, _} = Ontology.confirm(:owner, link.id)
      refute link.id in for(%{fact: fact} <- asked_by("needs_review"), do: fact.id)
      [brief, start] = lists.()
      assert brief =~ "(superseded by New queue)"
      refute start =~ "Use Redis"
      assert [{"New queue", _ref}] = Resolver.replacing(ids, :work)[hd(ids)]
    end

    test "an end of a fact that nobody confirmed here counts at once" do
      {id, rows, _there} = confirmed_there()
      {ended, there} = then_there(rows, fn _ -> {:ok, _} = Ontology.retract(:owner, id) end)
      project = project()
      take_off!(project, rows)
      take_off!(project, ended)
      assert %Fact{retired_at: %DateTime{}} = read(id)
      assert marks(project) == there
    end

    test "a later value from there disagrees with one confirmed here, until the owner picks" do
      {id, rows} =
        elsewhere(fn project ->
          ticket = node(project, "ticket", "Repair the spools")
          fact = fact(project, ticket, "status", "open", valid_from: ~U[2026-12-01 09:00:00Z])
          {:ok, _} = Ontology.confirm(:owner, fact.id)
          {fact.id, all(project)}
        end)

      new = %{value: "done", valid_from: ~U[2026-12-02 09:00:00Z]}

      {later, later_marks} =
        then_there(rows, fn _ -> {:ok, _} = Ontology.replace(:owner, id, new, []) end)

      for here? <- [true, false] do
        {mine, mine_marks} =
          elsewhere(fn project ->
            take!(project, rows)
            take_off!(project, later)
            assert read(id).status == :conflict
            assert marks(project) == later_marks

            conflict = Repo.get_by!(Conflict, status: :open)
            keep = if conflict.fact_a_id == id == here?, do: :a, else: :b
            {:ok, _} = Ontology.resolve_conflict(:owner, conflict.id, keep)
            assert Fact.standing?(read(id)) == here?
            assert Ontology.needs_review_for([id]) == MapSet.new()
            {all(project), marks(project)}
          end)

        # The other machine ends with the same one.
        then_there(later, fn there ->
          take!(there, mine)
          assert [%{status: :current, id: stands}] = standing()
          assert stands == id == here?
          assert marks(there) == mine_marks
        end)
      end
    end

    test "the same statement under another id goes on with the review from here" do
      {older, rows} =
        elsewhere(fn project ->
          fact = fact(project, robin(project), "note", "flies on Sundays")
          {fact.id, all(project)}
        end)

      {newer, mine, mine_marks} =
        elsewhere(fn project ->
          newer = fact(project, robin(project), "note", "flies on Sundays").id
          {:ok, _} = Ontology.confirm(:owner, newer)
          take_off!(project, rows)
          assert %Fact{status: :replaced, end_reason: :merged} = read(newer)
          assert %Fact{status: :current, review: :confirmed} = read(older)
          {newer, all(project), marks(project)}
        end)

      # It ends there, and somebody writes it again.
      {again, there} =
        then_there(mine, fn project ->
          assert marks(project) == mine_marks
          {:ok, _} = Ontology.retract(:owner, older)
          source = %{kind: :slack_message, locator: %{"channel" => "C1", "ts" => "9.1"}}
          source = Map.put(source, :observed_at, DateTime.add(DateTime.utc_now(), 60))
          fact(project, robin(project), "note", "flies on Sundays", sources: [source])
        end)

      {end_first, rest} = Enum.split_with(again, &(&1["id"] == older))
      project = project()
      take!(project, mine)
      take_off!(project, end_first)
      assert Fact.standing?(read(older))
      take_off!(project, rest)
      assert [%Fact{review: :confirmed, id: last}] = standing()
      assert last not in [older, newer]
      assert marks(project) == there
    end

    test "all that waited counts once the owner turns it on, and then facts come as they are" do
      {id, rows, _there} = confirmed_there()
      {ended, there} = then_there(rows, fn _ -> {:ok, _} = Ontology.retract(:owner, id) end)

      elsewhere(fn project ->
        take_off!(project, rows)
        before = marks(project)
        :ok = Switches.switch(:owner, :linked_facts, true)
        assert %Fact{review: :confirmed, written_by: "Owner"} = read(id)
        assert waiting(id) == nil
        assert marks(project) == before

        # Who wrote it is still somebody elsewhere.
        assert Ontic.Memory.writers([id]) == %{}
        take_off!(project, ended)
        assert Fact.standing?(read(id))
        :ok = Switches.switch(:owner, :linked_facts, true)
        assert %Fact{end_reason: :retracted} = read(id)
        assert marks(project) == there
      end)

      project = project()
      take!(project, rows)
      assert read(id).review == :confirmed
      take!(project, ended)
      assert %Fact{end_reason: :retracted} = read(id)
      assert Repo.aggregate(Said, :count) == 0
    end
  end

  test "a link to the corrected fact that was lost on the way comes back by itself" do
    {rows, right, wrong} =
      elsewhere(fn project ->
        kite = node(project, "person", "Robin Reed")
        right = fact(project, kite, "note", "loves wind")
        wrong = fact(project, kite, "note", "hates wind")
        before = all(project)
        {:ok, %{fact: landed}} = Ontology.correct(:owner, wrong.id, %{value: "loves wind"})
        assert landed.id == right.id
        {{before, all(project), marks(project)}, right.id, wrong.id}
      end)

    {before, corrected, there} = rows
    from = fn id -> Repo.get!(Fact, id).corrected_from_id end

    elsewhere(fn project ->
      take!(project, before)
      take!(project, corrected)
      assert from.(right) == wrong
      assert marks(project) == there

      # As an earlier release left it.
      {:ok, _} =
        Ledger.transact({:system, :test}, "Lost", fn _change ->
          {:ok,
           Repo.update_all(from(f in Fact, where: f.id == ^right), set: [corrected_from_id: nil])}
        end)

      assert for({id, mark} <- marks(project), there[id] != mark, do: id) == [right]
      lost = all(project)
      assert %{changed: 1} = take!(project, corrected)
      assert from.(right) == wrong
      assert marks(project) == there

      # The machine that lacks it takes nothing from the one that has it.
      assert %{changed: 0} = take!(project, lost)
      assert from.(right) == wrong
    end)
  end

  test "a merge that somebody makes the other way round than the sync leaves the statement standing" do
    # One machine has it on two things that are one here, so the sync keeps the older fact.
    # Then somebody merges the two there and keeps the newer one.
    {before, later, newer} =
      elsewhere(fn project ->
        {:ok, long} = Projects.create(:owner, %{name: "Spool shop", domain: :work})
        loose = node(project, "project", "Spool")
        fact(project, loose, "note", "is open")
        newer = fact(project, Repo.get!(Node, long.node_id), "note", "is open")
        before = all(project)
        {:ok, _} = Ontology.merge_nodes(:owner, long.node_id, loose.id)
        {before, all(project), newer.id}
      end)

    one = fn rows ->
      for row <- rows,
          do: put_in(row, ["subject", "name"], "Spool") |> put_in(["subject", "own"], false)
    end

    back =
      elsewhere(fn project ->
        take!(project, one.(before))
        assert Repo.get!(Fact, newer).end_reason == :merged
        take!(project, Enum.reverse(one.(later)))
        assert [%Fact{id: ^newer}] = Repo.all(from f in Fact, where: f.status == :current)
        all(project)
      end)

    elsewhere(fn project ->
      take!(project, later)
      take!(project, back)
      assert [%Fact{id: ^newer}] = Repo.all(from f in Fact, where: f.status == :current)
    end)
  end

  describe "two things of one machine" do
    # The names of the things that the facts on them hang on here, by the fact.
    defp things(project) do
      Map.new(
        Repo.all(
          from f in Fact,
            join: n in assoc(f, :subject),
            where: f.project_id == ^project.id,
            select: {f.value, n.name}
        )
      )
    end

    test "never become one because of another name, whichever comes first" do
      rows =
        elsewhere(fn project ->
          other = node(project, "person", "Robin")

          {:ok, robin} =
            Ontology.create_node(:owner, %{
              kind: "person",
              name: "Robin Reed",
              aliases: ["Robin", "R. Reed"],
              project_id: project.id
            })

          fact(project, robin, "note", "flies on Sundays")
          fact(project, other, "note", "sells boats")
          all(project)
        end)

      for rows <- [rows, Enum.reverse(rows)] do
        elsewhere(fn project ->
          for row <- rows, do: take!(project, [row])

          assert things(project) == %{
                   "flies on Sundays" => "Robin Reed",
                   "sells boats" => "Robin"
                 }
        end)
      end

      # Nor when this machine knows one of them by both names.
      elsewhere(fn project ->
        {:ok, _robin} =
          Ontology.create_node(:owner, %{
            kind: "person",
            name: "Robin Reed",
            aliases: ["Robin"],
            project_id: project.id
          })

        take!(project, rows)
        assert things(project) == %{"flies on Sundays" => "Robin Reed", "sells boats" => "Robin"}
      end)
    end

    test "stay two when one is a project's own and goes by the other's name here" do
      row =
        elsewhere(fn project ->
          fact(project, node(project, "project", "Spool"), "status", "active")

          [row] =
            all(project) |> Enum.filter(&(&1["value"] == "active" and is_map(&1["subject"])))

          row
        end)

      elsewhere(fn project ->
        {:ok, shop} = Projects.create(:owner, %{name: "Spool shop", domain: :work})

        {:ok, _} =
          Ledger.transact(:owner, "Another name", fn _change ->
            Repo.get!(Node, shop.node_id)
            |> Ecto.Changeset.change(aliases: ["Spool"], alias_keys: ["spool"])
            |> Repo.update()
          end)

        fact(shop, Repo.get!(Node, shop.node_id), "status", "paused")
        take!(project, [row])

        assert Repo.get!(Fact, row["id"]).subject_id != shop.node_id
        assert count(Conflict) == 0
      end)
    end

    test "are one where somebody merged them, and by a name that only one of them has" do
      {free, plain} =
        elsewhere(fn project ->
          {:ok, robin} =
            Ontology.create_node(:owner, %{
              kind: "person",
              name: "Robin Reed",
              aliases: ["R. Reed"],
              project_id: project.id
            })

          fact(project, robin, "note", "flies on Sundays")
          fact(project, node(project, "person", "Kim"), "note", "sells boats")
          rows = all(project)
          by = &Enum.find(rows, fn row -> row["value"] == &1 end)
          {by.("flies on Sundays"), by.("sells boats")}
        end)

      elsewhere(fn project ->
        node(project, "person", "R. Reed")
        kim = node(project, "person", "Kim")
        sands = node(project, "person", "Kim Marsh")
        {:ok, _} = Ontology.merge_nodes(:owner, sands.id, kim.id)
        take!(project, [free, plain])

        assert things(project) == %{"flies on Sundays" => "R. Reed", "sells boats" => "Kim Marsh"}
      end)

      # An earlier release does not say which names are free.
      elsewhere(fn project ->
        node(project, "person", "R. Reed")
        take!(project, [update_in(free["subject"], &Map.delete(&1, "free"))])
        assert things(project) == %{"flies on Sundays" => "Robin Reed"}
      end)
    end
  end

  test "a third machine gets all through the second, and all three end the same" do
    {plain, first} = elsewhere(&{stock(&1).plain, all(&1)})
    first = sent(first, "north")

    second =
      elsewhere(fn project ->
        take!(project, first)
        robin = node(project, "person", "robin  reed")
        fact(project, robin, "note", "flies on Mondays")
        all(project)
      end)

    third =
      elsewhere(fn project ->
        take!(project, second)
        {:ok, _} = Ontology.confirm(:owner, plain)
        assert Repo.aggregate(from(n in Node, where: n.kind_key == "person"), :count) == 1
        {all(project), marks(project)}
      end)

    {rows, marks} = third

    for known <- [first, second] do
      elsewhere(fn project ->
        take!(project, known)
        take!(project, Enum.shuffle(rows))
        assert marks(project) == marks
      end)
    end
  end

  describe "what stays home" do
    test "a fact about a node of another domain is counted and in no digest" do
      project = project()
      robin = node(project, "person", "Robin Reed")
      goes = fact(project, robin, "note", "flies on Sundays")
      {:ok, sam} = Ontology.create_node(:owner, %{kind: "person", name: "Sam", domain: :personal})

      {:ok, _} =
        Ledger.transact(:owner, "made up", fn _change ->
          {:ok,
           Repo.insert!(%Fact{
             ref: Ontic.Ontology.Ref.generate(),
             subject_id: sam.id,
             predicate: "note",
             value: "a friend",
             value_text: "a friend",
             object_key: Ontology.object_key({:value, "a friend"}),
             project_id: project.id,
             status: :current,
             review: :unreviewed
           })}
        end)

      ids = Repo.all(from f in Fact, select: f.id)
      assert length(ids) == 2
      assert Map.keys(marks(project)) == [goes.id]
      assert %{rows: [%{"id" => id}], held: %{"domain" => 1}} = Sync.export(project, ids)
      assert id == goes.id
    end

    test "a fact with a secret is held, remembered, and scanned again only when it changed" do
      project = project()
      robin = node(project, "person", "Robin Reed")
      goes = fact(project, robin, "note", "flies on Sundays")
      stays = fact(project, robin, "note", "signs in with ghp_made_up")

      find = fn text ->
        case Regex.run(~r/ghp_/, text, return: :index) do
          [{at, 4}] -> {:found, [%{kind: "token", start: at, length: 4}]}
          nil -> :clean
        end
      end

      Ontic.SecretsProbe.use!(find)
      assert map_size(marks(project)) == 2

      assert %{rows: [%{"id" => id}], held: %{"secret" => 1}} =
               Sync.export(project, [goes.id, stays.id])

      assert id == goes.id
      assert_received {:scanned, _text, false}
      assert Map.keys(marks(project)) == [goes.id]

      assert %{rows: [], held: %{"secret" => 1}} = Sync.export(project, [stays.id])
      refute_received {:scanned, _text, _open}

      {:ok, _} = Ontology.confirm(:owner, stays.id)
      assert map_size(marks(project)) == 2
      assert %{held: %{"secret" => 1}} = Sync.export(project, [stays.id])
      assert_received {:scanned, _text, false}

      # Which one and by which rule, with no text.
      assert Sync.kept(project) == [%{ref: stays.ref, rule: "token"}]
      assert Ontic.Fleet.FactSync.at_home(project, "north") == %{"secret" => 1}

      # A release from before the rule was kept stopped it. It is scanned once more.
      Repo.update_all(Sync.Held, set: [rule: nil])
      Sync.Digests.changed(project.id)
      assert Sync.kept(project) == []
      assert Ontic.Fleet.FactSync.at_home(project, "north") == %{}
      assert map_size(marks(project)) == 2
      assert %{rows: [], held: %{"secret" => 1}} = Sync.export(project, [stays.id])
      assert_received {:scanned, _text, false}
      assert %{rows: [], held: %{"secret" => 1}} = Sync.export(project, [stays.id])
      refute_received {:scanned, _text, _open}
      assert [%{rule: "token"}] = Sync.kept(project)

      # The scan lets it pass by now.
      Repo.update_all(Sync.Held, set: [rule: nil])
      Ontic.SecretsProbe.use!(fn _text -> :clean end)
      assert %{rows: [_], held: held} = Sync.export(project, [stays.id])
      assert held == %{}
      assert Sync.kept(project) == []
    end

    test "a scan that never ends holds the facts for this run only" do
      project = project()
      fact = fact(project, node(project, "person", "Robin Reed"), "note", "flies on Sundays")
      Ontic.SecretsProbe.use!(fn _text -> {:error, {:unfinished, "slow"}} end)
      assert %{rows: [], held: %{"unscreened" => 1}} = Sync.export(project, [fact.id])
      assert Map.keys(marks(project)) == [fact.id]
    end
  end

  test "a row that is wrong is refused and counted, and the others come in" do
    rows = elsewhere(&(stock(&1) && all(&1)))
    project = project()
    [a, b, c | rest] = Enum.reject(rows, & &1["corrected_from"])

    bad = [
      Map.put(a, "life", %{}),
      Map.put(b, "predicate", "never_heard_of"),
      Map.put(c, "subject", %{"kind" => "person", "name" => "Sam", "domain" => "personal"}),
      "nonsense"
    ]

    assert {:ok, %{new: new, refused: refused}} = Sync.import(project, "north", bad ++ rest)
    assert new == length(rest)
    assert refused == %{"invalid" => 2, "unknown_kind" => 1, "domain" => 1}
  end

  test "a fact whose ref another fact has here comes in with a new one" do
    rows = elsewhere(&(stock(&1) && all(&1)))
    project = project()
    robin = node(project, "person", "Robin Reed")
    mine = fact(project, robin, "note", "was here first")
    [a, b, c | _rest] = Enum.reject(rows, & &1["corrected_from"])

    # One ref is taken here, and two that come have the same.
    assert %{new: 3} =
             take!(project, [Map.put(a, "ref", mine.ref), b, Map.put(c, "ref", b["ref"])])

    refs = Repo.all(from f in Fact, select: f.ref)
    assert length(Enum.uniq(refs)) == 4
    assert Enum.all?(refs, &Ontic.Ontology.Ref.valid?/1)
    assert Repo.get!(Fact, mine.id).ref == mine.ref
    assert b["ref"] in refs
    # The ref is no part of what is compared.
    assert Map.take(marks(project), [a["id"]]) == %{a["id"] => a["mark"]}
  end

  # SQLite stores such a text.
  @tag skip: only(:postgres)
  test "one row the database refuses does not keep the others out" do
    rows = elsewhere(&(stock(&1) && all(&1)))
    project = project()
    {[bad | more], rest} = Enum.split_with(rows, &is_binary(&1["value"]))
    bad = Map.put(bad, "value", "a \0 in it")

    assert {:ok, %{new: new, refused: %{"failed" => 1}}} =
             Sync.import(project, "north", [bad | more] ++ rest)

    assert new == length(rows) - 1
  end

  describe "a statement that stands here in another project" do
    defp say(project, value \\ "flies on Sundays") do
      source = %{kind: :slack_message, locator: %{"channel" => project.slug, "ts" => "1"}}
      robin = node(project, "person", "Robin Reed")
      fact(project, robin, "note", value, sources: [source])
    end

    test "is not touched, whichever is older, and the fact that comes stays out" do
      {id, rows} =
        elsewhere(fn project ->
          id = say(project).id
          say(project, "sells boats")
          {id, all(project)}
        end)

      for year <- ~w(2020 2030) do
        elsewhere(fn shared ->
          other = project("Boat yard")
          mine = say(other)
          before = {Repo.get!(Fact, mine.id), marks(other), all(other)}
          rows = for row <- rows, do: Map.put(row, "at", "#{year}-12-01T09:00:00.000000Z")

          assert {:ok, %{new: 1, changed: 0, refused: %{"elsewhere" => 1}}} =
                   Sync.import(shared, "north", rows)

          # Nothing of the other project changed, and nothing of either goes back.
          assert {Repo.get!(Fact, mine.id), marks(other), all(other)} == before
          refute Repo.get(Fact, id)
          refute Map.has_key?(marks(shared), id)
          assert Sync.export(shared, [id, mine.id]) == %{rows: [], held: %{}}
        end)
      end
    end

    test "comes in once the other one has ended" do
      {id, rows} = elsewhere(&{say(&1).id, all(&1)})
      shared = project()
      mine = say(project("Boat yard"))
      assert {:ok, %{refused: %{"elsewhere" => 1}}} = Sync.import(shared, "north", rows)
      {:ok, _} = Ontology.retract(:owner, mine.id)
      assert %{new: 1} = take!(shared, rows)
      assert Fact.standing?(Repo.get!(Fact, id))
    end

    test "keeps a fact that ended here from standing again" do
      {id, [stands]} = elsewhere(&{say(&1).id, all(&1)})

      ended =
        update_in(
          stands["life"],
          &Map.merge(&1, %{"ended" => true, "end_reason" => "superseded"})
        )

      stands = put_in(stands["life"]["rev"], 2)

      shared = project()
      take!(shared, [ended])
      mine = say(project("Boat yard"))
      mark = marks(shared)
      assert {:ok, %{refused: %{"elsewhere" => 1}}} = Sync.import(shared, "north", [stands])
      refute Fact.standing?(Repo.get!(Fact, id))
      assert Fact.standing?(Repo.get!(Fact, mine.id))
      assert marks(shared) == mark

      # North sees its own mark, so neither side sends the fact again.
      Sync.Digests.changed(shared.id)
      assert Sync.ids(shared, @all, "north") == %{id => stands["mark"]}
    end
  end

  test "marks that nobody asked for in an hour are forgotten, and read again when asked for" do
    project = project()
    say(project)
    before = marks(project)
    Sync.digests(project)
    key = {project.id, nil}
    now = System.monotonic_time(:millisecond)

    Sync.Digests.sweep(now + :timer.minutes(59))
    assert [_kept] = :ets.lookup(Sync.Digests, key)
    Sync.Digests.sweep(now + :timer.minutes(61))
    assert [] = :ets.lookup(Sync.Digests, key)
    assert marks(project) == before
  end

  test "a refused fact is not asked for again until it changes or a day has passed" do
    {rows, marks} = elsewhere(&(stock(&1) && {all(&1), marks(&1)}))
    project = project()
    {[odd], rest} = Enum.split_with(rows, &(&1["value"] == "sells boats"))
    rows = [Map.put(odd, "predicate", "never_heard_of") | rest]
    marks = Map.take(marks, Enum.map(rows, & &1["id"]))
    assert {:ok, %{refused: %{"unknown_kind" => 1}}} = Sync.import(project, "north", rows)

    towards = fn machine ->
      Sync.Digests.changed(project.id)
      {Sync.digests(project, machine), Sync.ids(project, @all, machine)}
    end

    # North finds nothing that differs. Another machine sees that the fact is not here.
    {digests, ids} = towards.("north")
    assert ids == marks
    {plain, without} = towards.("south")
    assert without == Map.delete(marks, odd["id"])
    assert towards.(nil) == {plain, without}
    assert digests != plain
    assert map_size(digests) >= map_size(plain)

    assert %{fact_id: id, reason: "unknown_kind", here: nil} = Repo.one!(Refused)
    assert id == odd["id"]

    # The kind is known by now, and the fact comes in.
    take!(project, [odd])
    assert elem(towards.("north"), 1) == marks

    # It is refused again, and then changes here: what is here counts.
    assert {:ok, _} = Sync.import(project, "north", [Map.put(odd, "predicate", "nobody_knows")])

    {:ok, _} =
      Ledger.transact(:owner, "made up", fn _change ->
        {:ok,
         Repo.update_all(from(f in Fact, where: f.id == ^odd["id"]), set: [review: :confirmed])}
      end)

    assert elem(towards.("north"), 1)[odd["id"]] == marks(project)[odd["id"]]
    refute marks(project)[odd["id"]] == odd["mark"]

    other = %{hd(rows) | "id" => Ecto.UUID.generate(version: 7)}
    assert {:ok, _} = Sync.import(project, "north", [other])
    assert elem(towards.("north"), 1)[other["id"]] == other["mark"]
    Repo.update_all(Refused, set: [at: DateTime.add(DateTime.utc_now(), -25, :hour)])
    refute Map.has_key?(elem(towards.("north"), 1), other["id"])
  end

  describe "a kind that only one machine knows" do
    # A fact of a new link kind about a node of a new kind.
    defp flown(project) do
      {:ok, _} =
        Ontology.propose_kind(:owner, %{
          key: "kite",
          label: "Kite",
          family: :work,
          glyph: "square"
        })

      {:ok, _} =
        Ontology.propose_link_kind(:owner, %{
          key: "flown_at",
          label: "flown at",
          from_kinds: ["kite"],
          object: :value,
          cardinality: :one
        })

      fact(project, node(project, "kite", "Red one"), "flown_at", "the beach")
    end

    test "comes with the fact, approved and without a card" do
      {id, rows} = elsewhere(&{flown(&1).id, all(&1)})
      plain = elsewhere(&(stock(&1) && all(&1)))
      assert Enum.all?(plain, &(&1["kinds"] == []))

      project = project()
      cards = count(Item)
      assert %{new: 1} = take!(project, rows)
      assert Repo.get!(Fact, id).predicate == "flown_at"
      assert count(Item) == cards

      assert %{label: "Kite", family: :work, glyph: "square", status: :approved} =
               Repo.get_by!(Kind, key: "kite")

      assert %{
               cardinality: :one,
               object: :value,
               from_kinds: ["kite"],
               value_type: :text,
               status: :approved
             } =
               Repo.get_by!(LinkKind, key: "flown_at")

      # History says where they came from, and a second time adds nothing.
      changes = count(Ledger.Change)

      assert Repo.exists?(
               from c in Ledger.Change,
                 where: c.reason == "Took over the kinds flown at, Kite from north"
             )

      take!(project, rows)
      assert count(Ledger.Change) == changes

      # And it goes on from here.
      assert [%{"kinds" => [_, _]}] = all(project)
    end

    test "leaves the definition that is here, and a proposed one refuses the fact" do
      rows = elsewhere(&(flown(&1) && all(&1)))
      project = project()
      agent = {:agent, Ecto.UUID.generate(), Ecto.UUID.generate(), 1}

      {:ok, _} =
        Ontology.propose_kind(agent, %{key: "kite", label: "Paper kite", family: :artifacts})

      assert {:ok, %{new: 0, refused: %{"unknown_kind" => 1}}} =
               Sync.import(project, "north", rows)

      assert %{label: "Paper kite", family: :artifacts, status: :proposed} =
               Repo.get_by!(Kind, key: "kite")

      {:ok, _} = Ontology.approve_kind(:owner, "kite")
      assert %{new: 1} = take!(project, rows)
      assert %{label: "Paper kite", family: :artifacts} = Repo.get_by!(Kind, key: "kite")
    end

    test "does not come with a fact that is refused, nor when it makes no sense" do
      [row] = elsewhere(&(flown(&1) && all(&1)))
      project = project()
      away = put_in(row["subject"]["domain"], "personal")

      odd =
        Map.put(row, "kinds", [
          %{"of" => "node", "key" => "kite", "label" => "Kite", "family" => "toys"},
          "odd"
        ])

      for row <- [away, odd], do: assert({:ok, %{new: 0}} = Sync.import(project, "north", [row]))
      refute Repo.get_by(Kind, key: "kite")
      refute Repo.get_by(LinkKind, key: "flown_at")
    end
  end
end
