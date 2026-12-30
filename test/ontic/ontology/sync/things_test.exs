defmodule Ontic.Ontology.Sync.ThingsTest do
  # Merges of two things on machines that each have a database of their own and keep it.
  use Ontic.DataCase, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.ontology.req.merges_travel"

  import ExUnit.CaptureLog

  alias Ontic.{Ontology, Projects, TestEnv}
  alias Ontic.Ontology.{Conflict, Fact, Node, Sync}
  alias Ontic.Ontology.Sync.{ThingMerge, Things}
  alias Ontic.Pending.Item
  alias Ontic.Projects.Project

  @all Enum.to_list(0..255)
  @trials 12

  setup do
    TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Clean)
    :ok
  end

  ## Machines

  defp machine!(names \\ ["Kite shop"]) do
    test = self()

    task =
      Task.async(fn ->
        isolated(fn ->
          for name <- names, do: {:ok, _} = Projects.create(:owner, %{name: name, domain: :work})
          send(test, {:ready, self()})
          serve()
        end)
      end)

    pid = task.pid
    assert_receive {:ready, ^pid}, to_timeout(second: 30)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp serve do
    receive do
      {:run, from, ref, fun} ->
        send(from, {ref, fun.()})
        serve()
    end
  end

  defp on(machine, fun) do
    ref = Process.monitor(machine)
    send(machine, {:run, self(), ref, fun})

    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, _pid, why} ->
        flunk("the machine ended: #{inspect(why, limit: 20)}")
    after
      30_000 -> flunk("the machine did not answer")
    end
  end

  defp project(name \\ "Kite shop"),
    do: Repo.get_by(Project, slug: name) || Repo.get_by!(Project, name: name)

  # One run as `Ontic.Fleet.FactSync.Exchange` does it, for each project both have.
  defp meet(a, b, names \\ ["Kite shop"]) do
    for name <- names do
      states = on(a, fn -> Things.states(project(name)) end)

      states =
        on(b, fn ->
          :ok = Things.take(project(name), states)
          Things.states(project(name))
        end)

      on(a, fn -> :ok = Things.take(project(name), states) end)
      facts(a, b, name, 4)
      for m <- [a, b], do: on(m, fn -> Things.settle(project(name)) end)
    end

    :ok
  end

  defp facts(a, b, name, left) do
    carry(b, a, name)
    carry(a, b, name)
    if left > 0 and marks(a, name) != marks(b, name), do: facts(a, b, name, left - 1)
  end

  defp carry(from, to, name) do
    there = marks(to, name)

    rows =
      on(from, fn ->
        project = project(name)
        Sync.Digests.changed(project.id)
        ids = for {id, mark} <- Sync.ids(project, @all), there[id] != mark, do: id
        Sync.export(project, ids).rows
      end)

    on(to, fn -> {:ok, _} = Sync.import(project(name), "north", rows) end)
  end

  defp marks(machine, name) do
    on(machine, fn ->
      project = project(name)
      Sync.Digests.changed(project.id)
      Sync.ids(project, @all)
    end)
  end

  ## Work on a machine

  defp thing(name, kind \\ "person") do
    Ontology.node_named(kind, name, domain: :work, domain_only: true, aliases: true) ||
      elem(Ontology.create_node(:owner, %{kind: kind, name: name, domain: :work}), 1)
  end

  defp say(name, value, opts \\ []) do
    node = thing(name, opts[:kind] || "person")

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: opts[:predicate] || "note",
        value: value,
        project_id: project(opts[:project] || "Kite shop").id
      })

    fact
  end

  defp merge_in(stays, goes, kind \\ "person"),
    do: Ontology.merge_nodes(:owner, thing(stays, kind).id, thing(goes, kind).id)

  # Each standing fact by its text, with the name of what it is about.
  defp stands(machine) do
    on(machine, fn ->
      Repo.all(
        from f in Fact,
          join: n in Node,
          on: n.id == f.subject_id,
          where: is_nil(f.retired_at) and f.status != :replaced,
          order_by: [f.value_text, n.name_key],
          select: {f.value_text, n.name_key}
      )
    end)
  end

  defp about_ended(machine) do
    on(machine, fn ->
      Repo.all(
        from f in Fact,
          join: n in Node,
          on: n.id == f.subject_id or n.id == f.object_node_id,
          where: is_nil(f.retired_at) and f.status != :replaced and not is_nil(n.retired_at),
          select: f.value_text
      )
    end)
  end

  describe "two machines" do
    # On Postgres two tests of one database are no two machines: they wait for each other's rows.
    @describetag skip: only(:sqlite)

    setup do
      [a, b] = [machine!(), machine!()]

      on(a, fn ->
        say("Robin Vale", "likes wind")
        say("robin", "flies on Sundays")
        say("robin", "sells boats")
      end)

      meet(a, b)
      {:ok, a: a, b: b}
    end

    test "a merge travels, and a new fact about the old name lands on the one that stays", ctx do
      %{a: a, b: b} = ctx
      on(a, fn -> {:ok, _} = merge_in("Robin Vale", "robin") end)
      # Written there before the merge comes.
      on(b, fn -> say("robin", "paints kites") end)
      cards = on(b, fn -> Repo.aggregate(Item, :count) end)
      for _ <- 1..3, do: meet(a, b)

      on(b, fn -> say("robin", "has a dog") end)
      for _ <- 1..3, do: meet(a, b)

      all = ["flies on Sundays", "has a dog", "likes wind", "paints kites", "sells boats"]
      assert stands(a) == for(text <- all, do: {text, "robin vale"})
      assert stands(b) == stands(a)
      assert about_ended(a) ++ about_ended(b) == []

      # No card came with the merge.
      on(b, fn ->
        refute Repo.exists?(from i in Item, where: i.kind in [:conflict, :report])
      end)

      assert cards <= on(b, fn -> Repo.aggregate(Item, :count) end)
    end

    test "a take back on the machine that merged brings each fact back to its own thing", ctx do
      %{a: a, b: b} = ctx
      on(a, fn -> {:ok, _} = merge_in("Robin Vale", "robin") end)
      # It reaches a while only a has the merge.
      on(b, fn -> say("robin", "paints kites") end)
      a |> carry_all(b)
      assert {"paints kites", "robin vale"} in stands(a)

      on(a, fn -> {:ok, _} = Ontology.unmerge(:owner, retired("robin").id) end)
      on(b, fn -> say("robin", "has a dog") end)
      for _ <- 1..3, do: meet(a, b)

      assert stands(a) == [
               {"flies on Sundays", "robin"},
               {"has a dog", "robin"},
               {"likes wind", "robin vale"},
               {"paints kites", "robin"},
               {"sells boats", "robin"}
             ]

      assert stands(b) == stands(a)
      assert about_ended(a) ++ about_ended(b) == []
    end

    test "a take back on the other machine takes both merges apart", ctx do
      %{a: a, b: b} = ctx
      on(a, fn -> {:ok, _} = merge_in("Robin Vale", "robin") end)
      on(b, fn -> say("robin", "paints kites") end)
      for _ <- 1..3, do: meet(a, b)
      assert {"paints kites", "robin vale"} in stands(a)

      # Facts came since, so all or nothing can refuse there. The count still says it.
      on(b, fn ->
        case Ontology.unmerge(:owner, retired("robin").id) do
          {:ok, _} -> :ok
          {:error, :changed_since} -> send(self(), :late)
        end
      end)

      for _ <- 1..3, do: meet(a, b)
      assert stands(a) == stands(b)
      assert about_ended(a) ++ about_ended(b) == []

      assert on(a, fn -> thing("robin").name end) == on(b, fn -> thing("robin").name end)
      assert {"flies on Sundays", "robin"} in stands(a)
      assert {"paints kites", "robin"} in stands(a)
    end

    test "again and again: each merge and take back counts", ctx do
      %{a: a, b: b} = ctx

      for n <- 1..3 do
        on(a, fn -> {:ok, _} = merge_in("Robin Vale", "robin") end)
        meet(a, b)
        assert on(b, fn -> thing("robin").name end) == "Robin Vale"
        assert on(b, fn -> Repo.one!(from(m in ThingMerge, select: m.rev)) end) == 2 * n - 1
        on(a, fn -> {:ok, _} = Ontology.unmerge(:owner, retired("robin").id) end)
        meet(a, b)
        assert on(b, fn -> thing("robin").name end) == "robin"
        assert stands(a) == stands(b)
      end
    end

    test "a machine that never had the thing knows its name, and gets it with a take back", ctx do
      %{a: a, b: b} = ctx
      on(a, fn -> thing("bo") end)
      on(a, fn -> {:ok, _} = merge_in("Robin Vale", "bo") end)
      # No fact names it, so nothing says that it is of this project.
      meet(a, b)
      assert on(b, fn -> Repo.aggregate(ThingMerge, :count) end) == 0

      on(a, fn -> say("lee", "keeps the shop") && merge_in("Robin Vale", "lee") end)
      states = on(a, fn -> Things.states(project()) end)
      # Only the merge comes. The fact is not there yet.
      on(b, fn -> Things.take(project(), states) && Things.settle(project()) end)
      assert on(b, fn -> thing("lee").aliases end) == ["lee"]

      c = machine!()
      on(c, fn -> say("lee", "sings") end)
      carry(c, b, "Kite shop")
      assert {"sings", "robin vale"} in stands(b)

      on(a, fn -> {:ok, _} = Ontology.unmerge(:owner, retired("lee").id) end)
      for _ <- 1..2, do: meet(a, b)
      assert {"sings", "lee"} in stands(b)
      assert on(b, fn -> thing("Robin Vale").aliases end) == []
      assert stands(a) == stands(b)
    end

    test "a merge into the project's own thing finds the own one there, whatever its name", ctx do
      %{a: a, b: b} = ctx
      on(a, fn -> say("kite app", "is quick", kind: "project") end)
      meet(a, b)
      on(b, fn -> {:ok, _} = Projects.update(:owner, project(), %{name: "Kites"}) end)
      # The other way round: the project takes the loose one as its own.
      on(a, fn ->
        {:ok, _} =
          Ontology.merge_nodes(:owner, thing("kite app", "project").id, project().node_id)
      end)

      states = on(a, fn -> Things.states(project()) end)
      assert [%{"goes" => "kite app", "stays" => nil, "rev" => 1}] = states

      on(b, fn ->
        :ok = Things.take(project("Kites"), states)
        :ok = Things.settle(project("Kites"))
        assert Repo.get!(Node, project("Kites").node_id).retired_at == nil
      end)

      assert {"is quick", "kites"} in stands(b)
    end

    test "another project's own thing can have a new name by now, so nothing waits for it", ctx do
      %{a: a, b: b} = ctx

      on(a, fn ->
        {:ok, boats} = Projects.create(:owner, %{name: "Boats", domain: :work})
        say("fleet", "is large", kind: "project")
        {:ok, _} = Ontology.merge_nodes(:owner, boats.node_id, thing("fleet", "project").id)
      end)

      states = on(a, fn -> Things.states(project()) end)
      assert [%{"goes" => "fleet", "stays" => "Boats", "elsewhere" => true}] = states

      # A thing that comes by this name later is not that one.
      on(b, fn ->
        say("fleet", "is small", kind: "project")
        :ok = Things.take(project(), states)
        :ok = Things.settle(project())
        say("Boats", "are wooden", kind: "project")
        :ok = Things.settle(project())
        assert Things.states(project()) == states
      end)

      assert {"are wooden", "boats"} in stands(b)
      assert {"is small", "fleet"} in stands(b)
    end

    test "a fact that an earlier release brought under the other name goes home too", ctx do
      %{a: a, b: b} = ctx
      on(a, fn -> {:ok, _} = merge_in("Robin Vale", "robin") end)
      meet(a, b)

      on(b, fn ->
        ids = Repo.all(from f in Fact, where: f.status == :replaced, select: f.id)
        Repo.delete_all(Ontic.Ontology.Sync.Landed)
        stays = thing("Robin Vale").id

        {:ok, _} =
          Ontic.Ledger.transact(:owner, "As it came before", fn _change ->
            {:ok, Repo.update_all(from(f in Fact, where: f.id in ^ids), set: [subject_id: stays])}
          end)
      end)

      on(a, fn -> {:ok, _} = Ontology.unmerge(:owner, retired("robin").id) end)
      for _ <- 1..2, do: meet(a, b)
      assert {"sells boats", "robin"} in stands(b)
      assert stands(a) == stands(b)
    end

    test "never ends a project's own thing, says so once and passes it on", ctx do
      %{b: b} = ctx

      on(b, fn ->
        {:ok, _} = Projects.create(:owner, %{name: "Boats", domain: :work})
        say("fleet", "is large", kind: "project")
        came = [%{"kind" => "project", "goes" => "Boats", "stays" => "fleet", "rev" => 1}]

        log =
          capture_log(fn ->
            for _ <- 1..2 do
              :ok = Things.take(project(), came)
              :ok = Things.settle(project())
            end
          end)

        assert length(String.split(log, "both stay")) == 2
        refute log =~ "Boats"
        assert Repo.get!(Node, project("Boats").node_id).retired_at == nil
        assert [%{"goes" => "Boats", "rev" => 1}] = Things.states(project())
      end)
    end

    test "says nothing of another project that has facts about the same thing", ctx do
      %{a: a, b: b} = ctx

      on(b, fn ->
        {:ok, _} = Projects.create(:owner, %{name: "Quiet pier", domain: :work})
        say("robin", "has a key", project: "Quiet pier")
      end)

      on(a, fn -> {:ok, _} = merge_in("Robin Vale", "robin") end)

      log = capture_log(fn -> for _ <- 1..2, do: meet(a, b) end)
      assert {"has a key", "robin vale"} in stands(b)
      refute {"has a key", "robin vale"} in stands(a)
      refute log =~ "Quiet"
      refute inspect(on(b, fn -> Things.states(project()) end)) =~ "Quiet"
      # Its other links hear of it.
      assert [%{"goes" => "robin"}] = on(b, fn -> Things.states(project("Quiet pier")) end)
    end

    test "two values that disagree are one conflict on both, with no card from the merge", ctx do
      %{a: a, b: b} = ctx

      on(a, fn ->
        at = ~U[2026-12-01 09:00:00.000000Z]

        for {who, what} <- [{"kite-1", "open"}, {"kite 1", "closed"}] do
          {:ok, %{fact: fact}} =
            Ontology.assert(:owner, %{
              subject_id: thing(who, "ticket").id,
              predicate: "status",
              value: what,
              valid_from: at,
              project_id: project().id
            })

          Ontology.confirm(:owner, fact.id)
        end
      end)

      meet(a, b)
      before = on(b, fn -> Repo.aggregate(Item, :count) end)
      on(a, fn -> {:ok, _} = merge_in("kite-1", "kite 1", "ticket") end)
      for _ <- 1..3, do: meet(a, b)

      open = fn ->
        for c <- Repo.all(from c in Conflict, where: c.status == :open),
            do: Enum.sort([c.fact_a_id, c.fact_b_id])
      end

      assert [_one] = on(a, open)
      assert on(b, open) == on(a, open)
      assert on(b, fn -> Repo.aggregate(Item, :count) end) == before
    end
  end

  defp carry_all(to, from), do: carry(from, to, "Kite shop")

  defp retired(name) do
    Repo.one!(
      from n in Node, where: n.name_key == ^Node.normalize(name) and not is_nil(n.merged_into_id)
    )
  end

  # Each machine has a thing of its own for a project, and can call it by another name.
  describe "a project's own thing with two names" do
    @describetag skip: only(:sqlite)
    @slugs ~w(builder helpdesk)
    @links [
      [{0, 1}, {1, 2}, {0, 2}],
      [{0, 1}, {0, 2}, {1, 2}],
      [{1, 2}, {0, 1}, {0, 2}],
      [{1, 2}, {0, 2}, {0, 1}],
      [{0, 2}, {0, 1}, {1, 2}],
      [{0, 2}, {1, 2}, {0, 1}]
    ]

    # On the first one the short name went into the project's own thing. On the others the own
    # thing has the short name.
    defp named_twice do
      machines = [first | _] = for _ <- 1..3, do: machine!([])

      for {machine, name} <- Enum.zip(machines, ["northwind/builder", "Builder", "Builder"]) do
        on(machine, fn ->
          {:ok, _} = Projects.create(:owner, %{name: name, slug: "builder", domain: :work})
          {:ok, _} = Projects.create(:owner, %{name: "Helpdesk", slug: "helpdesk", domain: :work})
        end)
      end

      on(first, fn ->
        say("Builder", "is quick", kind: "project", project: "builder")
        say("Builder", "asks often", kind: "project", project: "helpdesk")
        into_own!("Builder")
      end)

      machines
    end

    defp into_own!(name) do
      own = project("builder").node_id
      {:ok, _} = Ontology.merge_nodes(:owner, own, thing(name, "project").id)
    end

    defp go_round(machines, links, slugs, times) do
      for _ <- 1..times,
          {x, y} <- links,
          do: meet(Enum.at(machines, x), Enum.at(machines, y), slugs)
    end

    defp counts(machine) do
      on(machine, fn ->
        Repo.all(
          from m in ThingMerge,
            join: p in Project,
            on: p.id == m.project_id,
            order_by: [p.slug, m.goes_key],
            select: {p.slug, m.goes_key, m.rev}
        )
      end)
    end

    defp at(rev), do: [{"builder", "builder", rev}, {"helpdesk", "builder", rev}]

    defp one?(machine, name \\ "Builder"),
      do: on(machine, fn -> retired(name).merged_into_id == project("builder").node_id end)

    defp unmerged(machine) do
      on(machine, fn ->
        Repo.aggregate(from(c in Ontic.Ledger.Change, where: like(c.reason, "Unmerged%")), :count)
      end)
    end

    for {links, n} <- Enum.with_index(@links) do
      test "is no circle, and the merge stays, whoever meets first (#{n + 1})" do
        machines = [first | _] = named_twice()
        before = stands(first)
        slugs = if rem(unquote(n), 2) == 0, do: @slugs, else: Enum.reverse(@slugs)
        go_round(machines, unquote(Macro.escape(links)), slugs, 3)

        for machine <- machines, do: assert({counts(machine), unmerged(machine)} == {at(1), 0})
        assert stands(first) == before
        assert one?(first)

        # Each says the same of it, so a run only compares.
        for slug <- @slugs do
          said = &on(&1, fn -> {Things.states(project(slug)), Things.digest(project(slug))} end)
          assert machines |> Enum.map(said) |> Enum.uniq() |> length() == 1
        end
      end

      test "a merge done again after all took it apart stays (#{n + 1})" do
        machines = [first | _] = named_twice()
        slugs = if rem(unquote(n), 2) == 0, do: @slugs, else: Enum.reverse(@slugs)
        links = unquote(Macro.escape(links))
        on(first, fn -> {:ok, _} = Ontology.unmerge(:owner, retired("Builder").id) end)
        go_round(machines, links, slugs, 2)
        for machine <- machines, do: assert(counts(machine) == at(2))

        on(first, fn -> into_own!("Builder") end)
        go_round(machines, links, slugs, 4)
        for machine <- machines, do: assert(counts(machine) == at(3))
        assert one?(first)
        assert unmerged(first) == 1
      end
    end

    test "is no circle either when each machine merged the other one's name" do
      machines = [a, b, _c] = named_twice()

      on(b, fn ->
        say("northwind/builder", "is slow", kind: "project", project: "helpdesk")
        into_own!("northwind/builder")
      end)

      go_round(machines, hd(@links), @slugs, 3)
      for m <- machines, {_, _, rev} <- counts(m), do: assert(rev == 1)
      for m <- machines, do: assert(about_ended(m) == [])
      assert one?(a)
      assert one?(b, "northwind/builder")
    end

    test "the conflict of the two on a machine where they are one closes with the merge" do
      machines = [a, b, _c] = named_twice()

      state = fn machine, name, value ->
        on(machine, fn ->
          {:ok, %{fact: fact}} =
            Ontology.assert(:owner, %{
              subject_id:
                if(name, do: thing(name, "project").id, else: project("builder").node_id),
              predicate: "status",
              value: value,
              project_id: project("builder").id
            })

          fact
        end)
      end

      open = fn machine ->
        on(machine, fn ->
          Repo.aggregate(from(c in Conflict, where: c.status == :open), :count)
        end)
      end

      on(a, fn -> {:ok, _} = Ontology.unmerge(:owner, retired("Builder").id) end)
      state.(a, "Builder", "paused")
      state.(a, nil, "active")
      go_round(machines, hd(@links), @slugs, 2)
      assert {open.(a), open.(b)} == {0, 1}

      on(a, fn -> into_own!("Builder") end)
      go_round(machines, hd(@links), @slugs, 3)
      assert {open.(a), open.(b)} == {0, 0}
    end

    # Two projects whose own things go by either name, and a loose thing that has the other one.
    for trial <- 1..@trials do
      test "machines at random come to the same, trial #{trial}" do
        :rand.seed(:exsss, 1000 + unquote(trial))

        machines =
          for names <- [
                ["northwind/kites", "Boats"],
                ["Kites", "northwind/boats"],
                ["Kites", "Boats"]
              ] do
            machine = machine!([])

            on(machine, fn ->
              for {name, slug} <- Enum.zip(names, ~w(kites boats)),
                  do: {:ok, _} = Projects.create(:owner, %{name: name, slug: slug, domain: :work})
            end)

            machine
          end

        said =
          for n <- 1..20, reduce: [] do
            said ->
              machine = Enum.random(machines)
              slug = Enum.random(~w(kites boats))
              name = Enum.random([slug, "northwind/" <> slug])

              case :rand.uniform(10) do
                n when n <= 3 ->
                  [a, b] = Enum.take_random(machines, 2)
                  meet(a, b, Enum.shuffle(~w(kites boats)))
                  said

                n when n <= 5 ->
                  on(machine, fn ->
                    own = project(slug).node_id
                    loose = thing(name, "project").id
                    if loose != own, do: {:ok, _} = Ontology.merge_nodes(:owner, own, loose)
                  end)

                  said

                _ ->
                  project = Enum.random(~w(kites boats))
                  on(machine, fn -> say(name, "said #{n}", kind: "project", project: project) end)
                  ["said #{n}" | said]
              end
          end

        for _ <- 1..4, [a, b] <- [[0, 1], [1, 2], [0, 2]] do
          meet(Enum.at(machines, a), Enum.at(machines, b), ~w(kites boats))
        end

        # Nobody took a merge back, so all of them stand, and all machines say the same.
        assert machines |> Enum.map(&counts/1) |> Enum.uniq() |> length() == 1
        for {_, _, rev} <- counts(hd(machines)), do: assert(rev == 1)

        for machine <- machines do
          assert about_ended(machine) == []
          assert Enum.sort(said) == machine |> stands() |> Enum.map(&elem(&1, 0)) |> Enum.sort()
        end
      end
    end
  end

  describe "joining" do
    # The states two machines hold after each took the other's, whoever begins.
    defp joined(ours, theirs) do
      Task.async(fn ->
        isolated(fn ->
          {:ok, project} = Projects.create(:owner, %{name: "Kite shop", domain: :work})
          :ok = Things.take(project, ours)
          :ok = Things.take(project, theirs)
          :ok = Things.take(project, ours)
          {Things.states(project) |> Enum.sort(), Things.digest(project)}
        end)
      end)
      |> Task.await(to_timeout(second: 30))
    end

    defp one(goes, stays, rev),
      do: %{
        "kind" => "person",
        "goes" => goes,
        "stays" => stays,
        "elsewhere" => false,
        "rev" => rev
      }

    test "gives the same in any order, and the higher count wins" do
      for {a, b} <- [
            {[one("bo", "al", 1)], [one("bo", "al", 2)]},
            {[one("bo", "al", 3)], [one("bo", "cy", 2)]},
            {[one("bo", "al", 1)], [one("bo", "cy", 1)]},
            {[one("bo", "al", 1)], [one("bo", nil, 1)]},
            {[one("bo", "al", 1)], [one("al", "bo", 1)]},
            {[one("bo", "al", 1), one("cy", "bo", 1)], [one("al", "cy", 1)]},
            {[one("bo", "al", 1), one("cy", "bo", 1)], [one("al", "cy", 3), one("dee", "al", 1)]}
          ] do
        assert joined(a, b) == joined(b, a)
      end
    end

    test "in a circle the first name stays, and only its own merge is undone" do
      {states, _digest} = joined([one("bo", "al", 1), one("cy", "bo", 1)], [one("al", "cy", 1)])
      assert Map.new(states, &{&1["goes"], &1["rev"]}) == %{"al" => 2, "bo" => 1, "cy" => 1}
    end

    test "leaves out what it cannot read, and a name with a secret stays home" do
      bad = [%{"kind" => "person"}, one("bo", "BO ", 1), one("", "al", 1), one("bo", "al", 0), 7]
      assert {[], _digest} = joined(bad, bad)

      TestEnv.put(Ontic.Secrets, impl: __MODULE__.Found)
      assert {[%{"goes" => "bo"}], _digest} = joined([one("bo", "al", 1)], [one("key", "al", 1)])
    end

    test "scans the names again when another project's word changes the one that stays" do
      TestEnv.put(Ontic.Secrets, impl: __MODULE__.Found)
      {:ok, kites} = Projects.create(:owner, %{name: "Kite shop", domain: :work})
      {:ok, boats} = Projects.create(:owner, %{name: "Boats", domain: :work})

      :ok = Things.take(boats, [one("bo", "al", 1)])
      assert [%{"stays" => "al"}] = Things.states(boats)

      :ok = Things.take(kites, [one("bo", "key", 3)])
      assert Things.states(boats) == []

      # It stays home no longer than the name is there.
      :ok = Things.take(kites, [one("bo", "cy", 5)])
      assert [%{"stays" => "cy", "rev" => 5}] = Things.states(boats)
    end
  end

  defmodule Found do
    @behaviour Ontic.Secrets
    @impl true
    def screen(text, _opts),
      do: if(text =~ "key", do: {:found, [%{start: 0, length: 3}]}, else: :clean)
  end

  describe "what was merged before this release" do
    # The statement of this build's own migration.
    defp backfill! do
      Repo.delete_all(ThingMerge)
      dir = if inspect(Repo.__adapter__()) =~ "Postgres", do: "repo", else: "sqlite"
      [path] = Path.wildcard("priv/#{dir}/migrations/*_let_merges_travel.exs")
      [[sql]] = Regex.scan(~r/INSERT INTO fact_sync_merges.*?(?=""")/s, File.read!(path))
      Repo.query!(sql, [], write: true)
    end

    test "travels too, but for a thing whose name stands again" do
      {:ok, project} = Projects.create(:owner, %{name: "Kite shop", domain: :work})
      {:ok, _} = Projects.create(:owner, %{name: "Boats", domain: :work})

      say("robin", "sells boats")
      say("kite app", "is quick", kind: "project")
      say("bo", "is tall")
      {:ok, _} = merge_in("Robin Vale", "robin")
      {:ok, _} = Ontology.merge_nodes(:owner, project.node_id, thing("kite app", "project").id)
      {:ok, _} = merge_in("Robin Vale", "bo")
      written = Enum.sort(Things.states(project))

      backfill!()
      assert Enum.sort(Things.states(project)) == written

      assert [
               %{"goes" => "bo", "rev" => 1},
               %{"goes" => "kite app", "stays" => nil},
               %{"goes" => "robin", "stays" => "Robin Vale", "elsewhere" => false}
             ] = Enum.sort_by(written, & &1["goes"])

      assert Things.states(project("Boats")) == []

      {:ok, _} =
        Ontic.Ledger.transact(:owner, "Another Bo", fn _change ->
          {:ok,
           Repo.insert!(%Node{
             kind_key: "person",
             name: "Bo",
             name_key: "bo",
             domain: :work,
             home_instance_id: Ontic.Instances.local!().id
           })}
        end)

      backfill!()

      assert ["kite app", "robin"] =
               Things.states(project) |> Enum.map(& &1["goes"]) |> Enum.sort()
    end

    test "an old name makes no second thing" do
      {:ok, _} = Projects.create(:owner, %{name: "Kite shop", domain: :work})
      {:ok, %{survivor: stays}} = merge_in("Robin Vale", "robin")

      {:ok, _} =
        Ontology.create_node(:owner, %{
          kind: "person",
          name: "Lee",
          domain: :work,
          aliases: ["robin"]
        })

      # Two go by the name now, and one of them has it from the merge.
      assert thing("robin").id == stays.id
    end
  end

  # Three machines with two projects that share their things. Each works and meets another one
  # at random. In the end all say the same of each fact, down to the name of what it is about.
  describe "trials" do
    @describetag skip: only(:sqlite)
    @projects ["Kite shop", "Boats"]
    @people ["Robin Vale", "robin", "Kim Sands", "Bo"]

    for trial <- 1..@trials do
      test "three machines end the same, trial #{trial}" do
        :rand.seed(:exsss, unquote(trial))
        machines = for _ <- 1..3, do: machine!(@projects)

        for n <- 1..24 do
          machine = Enum.random(machines)
          work(machine, :rand.uniform(10), n, machines)
        end

        quiet(machines, 12)

        [a, b, c] = for machine <- machines, do: said(machine)
        assert apart(a, b) == []
        assert apart(b, c) == []
        for machine <- machines, do: assert(about_ended(machine) == [])

        # Nobody took a statement back, so each stands.
        texts = MapSet.new(stands(hd(machines)), &elem(&1, 0))
        for n <- Process.get(:said, []), do: assert("statement #{n}" in texts)
      end
    end

    defp work(machine, n, count, _machines) when n <= 4 do
      name = Enum.random(@people)
      project = Enum.random(@projects)
      Process.put(:said, [count | Process.get(:said, [])])
      on(machine, fn -> say(name, "statement #{count}", project: project) end)
    end

    defp work(machine, n, _count, _machines) when n in 5..6 do
      [one, other] = Enum.take_random(@people, 2)
      on(machine, fn -> merge_in(one, other) end)
    end

    defp work(machine, 7, _count, _machines) do
      pick = :rand.uniform(100)

      on(machine, fn ->
        case Repo.all(from n in Node, where: not is_nil(n.merged_into_id), order_by: n.name_key) do
          [] -> nil
          nodes -> Ontology.unmerge(:owner, Enum.at(nodes, rem(pick, length(nodes))).id)
        end
      end)
    end

    defp work(_machine, _n, _count, machines) do
      [a, b] = Enum.take_random(machines, 2)
      meet(a, b, @projects)
    end

    defp quiet(_machines, 0), do: :ok

    defp quiet([a, b, c] = machines, left) do
      before = Enum.map(machines, &said/1)
      meet(b, a, @projects)
      meet(c, b, @projects)
      meet(a, c, @projects)
      if Enum.map(machines, &said/1) != before, do: quiet(machines, left - 1)
    end

    defp apart({facts, merges}, {others, theirs}) do
      ids = Enum.uniq(Map.keys(facts) ++ Map.keys(others))
      differ = for id <- ids, facts[id] != others[id], do: {id, facts[id], others[id]}
      if merges == theirs, do: differ, else: [{merges, theirs} | differ]
    end

    defp goes_by(name, waiting),
      do: if(into = waiting[name], do: goes_by(into, waiting), else: name)

    defp said(machine) do
      on(machine, fn ->
        facts =
          Repo.all(
            from f in Fact,
              join: n in Node,
              on: n.id == f.subject_id,
              where: is_nil(f.retired_at) and f.status != :replaced,
              select: {f.id, {n.name_key, f.value_text, f.life_rev, f.review_rev}}
          )

        # A thing whose merge waits for the other one still goes by its own name here.
        waiting =
          Map.new(
            Repo.all(
              from m in ThingMerge, where: m.acted < m.rev, select: {m.goes_key, m.stays_key}
            )
          )

        facts =
          Map.new(facts, fn {id, fact} ->
            {id, put_elem(fact, 0, goes_by(elem(fact, 0), waiting))}
          end)

        merges = for name <- @projects, do: Enum.sort(Things.states(project(name)))
        {facts, merges}
      end)
    end
  end
end
