defmodule Ontic.Ontology.InvariantsTest do
  # ONT1: node merges that Undo cannot break, Keep separate, alias resolution,
  # Retract with its memory, and why each replaced fact ended.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, session!: 2]

  alias Ontic.{Ledger, Ontology}
  alias Ontic.Ontology.{Conflict, Fact, FactSource, MergeRejection, Node}

  setup :clean_secrets

  setup do
    seeded = seed!()
    session = session!(seeded.pm, %{turn: 2})
    %{pm: {:agent, seeded.pm.id, session.id, 2}, u: System.unique_integer([:positive])}
  end

  defp node!(kind, name, attrs \\ %{}) do
    {:ok, node} =
      Ontology.create_node(:owner, Map.merge(%{kind: kind, name: name, domain: :work}, attrs))

    node
  end

  defp fact!(actor \\ :owner, attrs) do
    {:ok, %{fact: fact}} = Ontology.assert(actor, attrs)
    fact
  end

  defp slack(ts),
    do: %{kind: :slack_message, locator: %{channel: "C07TRIAGE", ts: ts}, excerpt: "said so"}

  defp sources(fact),
    do: Repo.all(from fs in FactSource, where: fs.fact_id == ^fact.id, select: fs.source_id)

  describe "merge_nodes/3" do
    @tag spec: "ontic.ontology.req.merge_nodes"
    test "moves every standing fact onto the survivor without rewriting a row, and refs still resolve",
         %{u: u} do
      zuri = node!(:person, "Zuri Yale #{u}")
      zak = node!(:person, "Zak York #{u}", %{aliases: ["ZY #{u}"]})
      case_triage = node!(:project, "Support triage #{u}")

      both = fact!(%{subject_id: zuri.id, predicate: "works_on", object_id: case_triage.id})

      dup =
        fact!(%{
          subject_id: zak.id,
          predicate: "works_on",
          object_id: case_triage.id,
          sources: [slack("1.1")]
        })

      note = fact!(%{subject_id: zak.id, predicate: "note", value: "on call Tuesdays"})
      self = fact!(%{subject_id: zuri.id, predicate: "relates_to", object_id: zak.id})

      assert {:ok, %{survivor: survivor, loser: loser, change_id: change_id}} =
               Ontology.merge_nodes(:owner, zuri.id, zak.id)

      # The loser is retired and names its survivor, whose aliases take its
      # names.
      assert %Node{retired_at: %DateTime{}, merged_into_id: id} = loser
      assert id == zuri.id
      assert "Zak York #{u}" in survivor.aliases and "ZY #{u}" in survivor.aliases
      assert Node.normalize("Zak York #{u}") in survivor.alias_keys

      # The equal fact gains the loser's sources; the loser's fact points
      # at it, so its ref still explains to the value.
      assert %Fact{status: :replaced, end_reason: :merged, replaced_by_id: by} =
               Repo.get!(Fact, dup.id)

      assert by == both.id
      assert sources(dup) -- sources(Repo.get!(Fact, both.id)) == []
      assert {:ok, %{replaced_by: %Fact{id: ^by}}} = Ontology.explain(dup.ref, as: :owner)

      # A value moves to a new survivor fact; the row itself never changes subject.
      assert %Fact{subject_id: old_subject, status: :replaced, replaced_by_id: moved} =
               Repo.get!(Fact, note.id)

      assert old_subject == zak.id

      assert %Fact{subject_id: new_subject, value: "on call Tuesdays", status: :current} =
               Repo.get!(Fact, moved)

      assert new_subject == zuri.id

      # A link from the survivor to itself is retired.
      assert %Fact{retired_at: %DateTime{}, end_reason: :merged} = Repo.get!(Fact, self.id)

      # Undo refuses a merge by name; Unmerge puts everything back.
      assert {:error, :merge_change} = Ontology.undo(:owner, change_id)
      assert {:ok, _} = Ontology.unmerge(:owner, change_id)

      assert %Node{retired_at: nil, merged_into_id: nil} = Repo.get!(Node, zak.id)
      assert Repo.get!(Node, zuri.id).aliases == []
      assert %Fact{status: :current, end_reason: nil} = Repo.get!(Fact, note.id)
      assert %Fact{status: :current, end_reason: nil} = Repo.get!(Fact, dup.id)
      assert %Fact{retired_at: nil} = Repo.get!(Fact, self.id)
      assert %Fact{retired_at: %DateTime{}} = Repo.get!(Fact, moved)

      # Refuses cross-domain, cross-kind, and same-node merges.
      personal = node!(:person, "Zuri personal #{u}", %{domain: :personal})
      assert {:error, :cross_domain} = Ontology.merge_nodes(:owner, zuri.id, personal.id)
      assert {:error, :cross_kind} = Ontology.merge_nodes(:owner, zuri.id, case_triage.id)
      assert {:error, :same_node} = Ontology.merge_nodes(:owner, zuri.id, zuri.id)
    end
  end

  describe "near matches and Keep separate" do
    @tag spec: "ontic.ontology.req.merge_review_list"
    test "pairs one kind in one domain, and Keep separate takes a pair off for good", %{u: u} do
      zuri = node!(:person, "Zuri Yalee #{u}")
      zak = node!(:person, "Zuri Yalek #{u}")
      _personal = node!(:person, "Zuri Yaley #{u}", %{domain: :personal})

      pairs = fn ->
        for %{a: a, b: b} <- Ontology.near_matches(kind: :person, touched_ids: [zuri.id]),
            do: MapSet.new([a.id, b.id])
      end

      assert pairs.() == [MapSet.new([zuri.id, zak.id])]

      assert MergeRejection.ordered(zak.id, zuri.id) == MergeRejection.ordered(zuri.id, zak.id)
      assert {:ok, %MergeRejection{}} = Ontology.reject_merge(:owner, zak.id, zuri.id)
      assert {:ok, %MergeRejection{}} = Ontology.reject_merge(:owner, zuri.id, zak.id)
      assert Repo.aggregate(MergeRejection, :count) == 1
      assert pairs.() == []
    end

    @tag spec: "ontic.ontology.req.merge_review_list"
    test "different ticket ids, pull request numbers and repositories never pair", %{u: u} do
      ticket = node!(:ticket, "app#{u}-k3v.1")
      node!(:ticket, "app#{u}-k3v.2")
      titled = node!(:ticket, "app#{u}-k3v.1 poll")

      pr = node!(:pull_request, "acme/app#{u}#41")
      node!(:pull_request, "acme/app#{u}#42")
      node!(:pull_request, "acme/api#{u}#41")
      url = node!(:pull_request, "acme/app#{u}#41 (0.2.0)")

      pairs = fn node, opts ->
        for %{a: a, b: b} <- Ontology.near_matches([touched_ids: [node.id]] ++ opts),
            do: MapSet.new([a.id, b.id])
      end

      assert pairs.(ticket, limit: 1) == [MapSet.new([ticket.id, titled.id])]
      assert pairs.(pr, limit: 1) == [MapSet.new([pr.id, url.id])]
      assert pairs.(pr, []) == [MapSet.new([pr.id, url.id])]
    end
  end

  describe "pull request names" do
    @tag spec: "ontic.ontology.req.nodes_unique_by_normalized_name"
    test "one number in two repositories is two nodes, and every spelling of one is one node",
         %{u: u} do
      [app, api, loose] =
        for {name, repo_key} <- [{"App", "acme/app#{u}"}, {"Api", "acme/api#{u}"}, {"Loose", nil}] do
          {:ok, project} =
            Ontic.Projects.create(:owner, %{
              name: "#{name} #{u}",
              slug: "#{String.downcase(name)}-#{u}",
              domain: :work
            })

          {:ok, project} = Ontic.Projects.update(:owner, project, %{repo_key: repo_key})
          project
        end

      pr = &node!(:pull_request, &1, %{project_id: &2.id})

      in_app = pr.("PR #60", app)
      assert in_app.name == "acme/app#{u}#60"

      for name <- [
            "PR 60",
            "#60",
            "pull request 60",
            "App#{u} PR #60",
            "app#{u}#60",
            "https://github.com/acme/app#{u}/pull/60"
          ],
          do: assert(pr.(name, app).id == in_app.id)

      in_api = pr.("PR #60", api)
      assert in_api.name == "acme/api#{u}#60"
      assert pr.("app#{u} PR 60", api).id == in_app.id

      assert pr.("PR #60 #{u}", app).name == "PR #60 #{u}"
      assert pr.("other#{u} PR 60", app).name == "other#{u} PR 60"
      assert pr.("PR #60", loose).name == "PR #60"
      assert node!(:ticket, "PR #60", %{project_id: app.id}).name == "PR #60"
    end
  end

  describe "aliases" do
    @tag spec: "ontic.ontology.req.nodes_unique_by_normalized_name"
    test "a name resolves through one node's alias, and an alias two nodes hold names neither",
         %{u: u} do
      ana = node!(:person, "Ana Diaz #{u}", %{aliases: ["Ana D. #{u}", "AD #{u}"]})
      assert ana.alias_keys == [Node.normalize("Ana D. #{u}"), Node.normalize("AD #{u}")]

      assert {:ok, %Node{id: id}} =
               Ontology.create_node({:system, :extractor}, %{
                 kind: :person,
                 name: "ana  d. #{u}",
                 domain: :work
               })

      assert id == ana.id

      _other = node!(:person, "Alma Dunn #{u}", %{aliases: ["AD #{u}"]})

      assert {:ok, %Node{id: fresh}} =
               Ontology.create_node(:owner, %{kind: :person, name: "AD #{u}", domain: :work})

      refute fresh == ana.id

      personal = node!(:person, "Ana Perez #{u}", %{domain: :personal, aliases: ["Ana #{u}"]})

      assert {:ok, %Node{id: work_id, domain: :work}} =
               Ontology.create_node(:owner, %{kind: :person, name: "Ana #{u}", domain: :work})

      refute work_id == personal.id
    end
  end

  describe "facts" do
    @tag spec: "ontic.ontology.req.merge_facts"
    test "merge_facts/3 folds a near-duplicate value into another with its sources, and Undo reverts it",
         %{u: u} do
      zuri = node!(:person, "Zuri Tull #{u}")
      a = fact!(%{subject_id: zuri.id, predicate: "note", value: "on call Tuesdays"})

      b =
        fact!(%{
          subject_id: zuri.id,
          predicate: "note",
          value: "on-call Tuesdays",
          sources: [slack("2.1")]
        })

      {{:ok, survivor}, [change]} =
        Ledger.collect(fn -> Ontology.merge_facts(:owner, a.id, b.id) end)

      assert survivor.id == a.id
      assert sources(b) -- sources(a) == []

      assert %Fact{status: :replaced, end_reason: :merged, replaced_by_id: by} =
               Repo.get!(Fact, b.id)

      assert by == a.id
      assert {:ok, _} = Ontology.undo(:owner, change.id)
      assert %Fact{status: :current, end_reason: nil} = Repo.get!(Fact, b.id)
    end

    @tag spec: "ontic.ontology.req.end_reason_recorded"
    test "each way a fact stops standing records why, and valid_to never precedes valid_from",
         %{u: u} do
      case_triage = node!(:project, "Ended #{u}")
      at = fn day -> DateTime.new!(Date.new!(2026, 11, day), ~T[00:00:00.000000]) end

      first =
        fact!(%{subject_id: case_triage.id, predicate: "status", value: "a", valid_from: at.(1)})

      {:ok, %{fact: second}} =
        Ontology.replace(:owner, first.id, %{value: "b", valid_from: at.(5)}, nil)

      assert %Fact{end_reason: :superseded} = Repo.get!(Fact, first.id)

      # An older value lands replaced, ending where the value after it starts.
      {:ok, %{fact: older}} =
        Ontology.replace(:owner, second.id, %{value: "c", valid_from: at.(3)}, nil)

      assert %Fact{status: :replaced, end_reason: :superseded, valid_to: to} = older
      assert to == at.(5)

      {:ok, %{conflict: conflict}} =
        Ontology.assert(:owner, %{
          subject_id: case_triage.id,
          predicate: "status",
          value: "d",
          valid_from: at.(5)
        })

      {:ok, _} = Ontology.resolve_conflict(:owner, conflict.id, :a)

      [_a, _b, _c, lost] =
        Repo.all(from f in Fact, where: f.subject_id == ^case_triage.id, order_by: f.inserted_at)

      assert %Fact{end_reason: :conflict_lost} = lost

      assert_raise Ecto.ConstraintError, ~r/facts_valid_range/, fn ->
        Ledger.transact({:system, :test}, "A backwards range", fn _ ->
          {:ok, second |> Ecto.Changeset.change(valid_to: at.(1)) |> Repo.update!()}
        end)
      end
    end
  end

  describe "retract/3" do
    @tag spec: "ontic.ontology.req.retract"
    test "retires the fact, puts back what it replaced, and Undo reverts it", %{pm: pm, u: u} do
      case_triage = node!(:project, "Retract #{u}")

      active =
        fact!(%{
          subject_id: case_triage.id,
          predicate: "status",
          value: "active",
          valid_from: ~U[2026-11-01 00:00:00.000000Z]
        })

      {:ok, %{fact: wrong}} =
        Ontology.replace(
          :owner,
          active.id,
          %{value: "cancelled", valid_from: ~U[2026-11-05 00:00:00.000000Z]},
          nil
        )

      assert {:error, :owner_only} = Ontology.retract(pm, wrong.id, nil)

      {{:ok, %{fact: retracted, restored: [back]}}, [change]} =
        Ledger.collect(fn -> Ontology.retract(:owner, wrong.id, "never cancelled") end)

      assert %Fact{end_reason: :retracted, retired_at: %DateTime{}} = retracted
      assert change.reason =~ "never cancelled"
      assert %Fact{id: id, status: :current, valid_to: nil, end_reason: nil} = back
      assert id == active.id
      assert {:error, :not_found} = Ontology.get(wrong.ref)

      assert {:ok, _} = Ontology.undo(:owner, change.id)
      assert %Fact{retired_at: nil, end_reason: nil} = Repo.get!(Fact, wrong.id)
      assert %Fact{status: :replaced, replaced_by_id: by} = Repo.get!(Fact, active.id)
      assert by == wrong.id
    end

    # January's facts of one single-valued slot: the first stands from the 1st.
    defp slot!(u, name) do
      project = node!(:project, "#{name} #{u}")
      %{subject_id: project.id, predicate: "status"}
    end

    defp on(day), do: DateTime.new!(Date.new!(2026, 1, day), ~T[00:00:00.000000])

    defp replace!(old, value, day) do
      {:ok, %{fact: fact}} =
        Ontology.replace(:owner, old.id, %{value: value, valid_from: on(day)}, nil)

      fact
    end

    # `value` from `day` against `fact`, which the owner resolves for `winner`.
    defp conflict!(slot, fact, value, day, winner) do
      {:ok, %{fact: other, conflict: conflict}} =
        Ontology.assert(:owner, Map.merge(slot, %{value: value, valid_from: on(day)}))

      kept = if winner == :old, do: fact.id, else: other.id
      keep = if hd(Conflict.fact_ids(conflict)) == kept, do: :a, else: :b
      {:ok, _} = Ontology.resolve_conflict(:owner, conflict.id, keep)
      other
    end

    defp history(fact),
      do: Fact |> Repo.get!(fact.id) |> Map.take([:valid_to, :end_reason, :replaced_by_id])

    @tag spec: "ontic.ontology.req.retract"
    test "in the history it leaves the end of what lost a conflict to it alone", %{u: u} do
      slot = slot!(u, "Lost")
      first = fact!(Map.merge(slot, %{value: "active", valid_from: on(1)}))
      lost = conflict!(slot, first, "paused", 3, :old)
      last = replace!(first, "done", 2)
      before = history(lost)
      assert %{valid_to: nil, end_reason: :conflict_lost} = before

      {result, [change]} = Ledger.collect(fn -> Ontology.retract(:owner, first.id) end)
      assert {:ok, %{restored: []}} = result
      assert history(lost) == %{before | replaced_by_id: last.id}
      assert %Fact{status: :current, valid_to: nil} = Repo.get!(Fact, last.id)

      assert {:ok, _} = Ontology.undo(:owner, change.id)
      assert history(lost) == before
    end

    @tag spec: "ontic.ontology.req.retract"
    test "a fact that lost a conflict takes no end from what it replaced", %{u: u} do
      slot = slot!(u, "Kept")
      first = fact!(Map.merge(slot, %{value: "active", valid_from: on(1)}))
      wrong = replace!(first, "paused", 3)
      last = conflict!(slot, wrong, "done", 4, :new)
      assert history(wrong).end_reason == :conflict_lost

      assert {:ok, _} = Ontology.retract(:owner, wrong.id)

      assert history(first) ==
               %{valid_to: on(3), end_reason: :superseded, replaced_by_id: last.id}
    end

    @tag spec: "ontic.ontology.req.retract"
    test "what a history fact replaced runs on to what replaced that", %{u: u} do
      first = u |> slot!("Runs") |> Map.merge(%{value: "active", valid_from: on(1)}) |> fact!()
      wrong = replace!(first, "paused", 3)
      last = replace!(wrong, "done", 5)

      assert {:ok, _} = Ontology.retract(:owner, wrong.id)

      assert history(first) ==
               %{valid_to: on(5), end_reason: :superseded, replaced_by_id: last.id}
    end

    @tag spec: "ontic.ontology.req.retraction_memory"
    test "a retracted value comes back only with a source observed after the retraction",
         %{pm: pm, u: u} do
      zuri = node!(:person, "Zuri Rett #{u}")

      wrong =
        fact!(pm, %{
          subject_id: zuri.id,
          predicate: "note",
          value: "left the team",
          sources: [slack("3.1")]
        })

      {:ok, _} = Ontology.retract(:owner, wrong.id, nil)

      again = %{subject_id: zuri.id, predicate: "note", value: "Left the  team"}

      assert {:error, :retracted} = Ontology.assert(pm, Map.put(again, :sources, [slack("3.1")]))

      stale = Map.put(slack("3.2"), :observed_at, ~U[2026-01-01 00:00:00.000000Z])
      assert {:error, :retracted} = Ontology.assert(pm, Map.put(again, :sources, [stale]))
      assert Ontology.retracted?(zuri.id, "note", %{value: "left the team"}, [stale])

      fresh = Map.put(slack("3.3"), :observed_at, DateTime.add(DateTime.utc_now(), 60))
      assert {:ok, %{outcome: :created}} = Ontology.assert(pm, Map.put(again, :sources, [fresh]))
    end
  end
end
