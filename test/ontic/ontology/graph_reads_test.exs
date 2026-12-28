defmodule Ontic.Ontology.GraphReadsTest do
  # Whole-graph search, world-time snapshots and filtered neighbors
  # (ontic.ontology.req.search_whole_graph, world_time_snapshots,
  # neighbors_filters), through Ontic.Ontology and the ontology tools.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  @fact_columns if Application.compile_env(:ontic, :db, :postgres) == :sqlite,
                  do: "SELECT name FROM pragma_table_xinfo('facts')",
                  else:
                    "SELECT column_name FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'facts'"

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, session!: 2, ctx: 1]

  alias Ontic.{Ontology, Projects}
  alias Ontic.Ontology.Fact
  alias Ontic.Tools.Ontology, as: Tools

  setup :clean_secrets

  setup do
    %{triage: triage, pm: pm} = seed!()
    %{triage: triage, pm: pm}
  end

  defp node!(triage, kind, name) do
    {:ok, node} = Ontology.create_node(:owner, %{kind: kind, name: name, project_id: triage.id})
    node
  end

  defp assert!(attrs) do
    {:ok, %{fact: fact}} = Ontology.assert(:owner, attrs)
    fact
  end

  defp ids(facts), do: facts |> Enum.map(& &1.id) |> Enum.sort()

  defp at(iso) do
    {:ok, at, 0} = DateTime.from_iso8601(iso)
    at
  end

  describe "search" do
    @tag spec: "ontic.ontology.req.search_whole_graph"
    test "finds facts by the nodes they link and the excerpts they cite, work excerpts only", %{
      triage: triage
    } do
      # The ticket first, as in the other tests: each name stays locked until its test ends.
      ticket = node!(triage, "ticket", "Quokka migration")
      zuri = node!(triage, "person", "Zuri Yale")
      {:ok, home} = Projects.create(:owner, %{name: "Home", domain: :personal})

      link = assert!(%{subject_id: zuri.id, predicate: "works_on", object_id: ticket.id})

      cited =
        assert!(%{
          subject_id: triage.node_id,
          predicate: "note",
          value: "Poller drops events",
          project_id: triage.id,
          sources: [
            %{
              kind: :slack_message,
              locator: %{channel: "C07TRIAGE", ts: "1.1"},
              excerpt: "it happens around midnight"
            }
          ]
        })

      private =
        assert!(%{
          subject_id: triage.node_id,
          predicate: "note",
          value: "Retry storm",
          project_id: triage.id,
          sources: [
            %{
              kind: :slack_message,
              locator: %{channel: "C0HOME", ts: "2.2"},
              excerpt: "after the dentist visit",
              project_id: home.id
            },
            %{
              kind: :manual,
              locator: %{note: "unfiled"},
              excerpt: "before the recital",
              project_id: nil
            }
          ]
        })

      assert %{nodes: [%{id: ticket_id}], facts: [%Fact{id: link_id} = found]} =
               Ontology.search("Quokka", as: {:agent, :work})

      assert {ticket_id, link_id} == {ticket.id, link.id}
      assert found.subject.id == zuri.id and found.object_node.id == ticket.id

      assert ids(Ontology.search("midnight", as: {:agent, :work}).facts) == [cited.id]
      assert Ontology.search("dentist", as: {:agent, :work}).facts == []
      assert ids(Ontology.search("dentist", as: {:agent, :personal}).facts) == [private.id]

      assert Ontology.search("recital", as: {:agent, :work}).facts == []
      assert ids(Ontology.search("recital", as: {:agent, :personal}).facts) == [private.id]

      # The match reads indexes, not a column written onto the audited facts.
      columns = for [column] <- Repo.query!(@fact_columns).rows, do: String.to_atom(column)
      assert columns -- Fact.__schema__(:fields) == []
    end
  end

  describe "valid_at" do
    @tag spec: "ontic.ontology.req.world_time_snapshots"
    test "snapshots hold the values true then, never a conflict's loser", %{
      triage: triage,
      pm: pm
    } do
      ticket = node!(triage, "ticket", "Snapshot ticket")
      nov1 = at("2026-11-01T00:00:00Z")

      open =
        assert!(%{subject_id: ticket.id, predicate: "status", value: "open", valid_from: nov1})

      {:ok, %{fact: review}} =
        Ontology.replace(
          :owner,
          open.id,
          %{value: "review", valid_from: at("2026-11-10T00:00:00Z")},
          []
        )

      # Two values at one time conflict; the owner keeps one, the other lost.
      {:ok, %{fact: done}} =
        Ontology.replace(
          :owner,
          review.id,
          %{value: "done", valid_from: at("2026-11-20T00:00:00Z")},
          []
        )

      {:ok, %{fact: wontfix, conflict: conflict}} =
        Ontology.assert(:owner, %{
          subject_id: ticket.id,
          predicate: "status",
          value: "wontfix",
          valid_from: at("2026-11-20T00:00:00Z")
        })

      {:ok, _} =
        Ontology.resolve_conflict(
          :owner,
          conflict.id,
          if(conflict.fact_a_id == done.id, do: :a, else: :b)
        )

      values = fn at ->
        ticket.id
        |> Ontology.facts_for(valid_at: at)
        |> Enum.filter(&(&1.predicate == "status"))
        |> Enum.map(& &1.value)
      end

      assert values.(at("2026-10-01T00:00:00Z")) == []
      assert values.(at("2026-11-05T00:00:00Z")) == ["open"]
      assert values.(at("2026-11-10T00:00:00Z")) == ["review"]
      assert values.(at("2026-12-01T00:00:00Z")) == ["done"]
      assert Repo.get!(Fact, wontfix.id).end_reason == :conflict_lost

      assert ids(
               Ontology.search("review", subject: ticket.id, valid_at: at("2026-11-12T00:00:00Z")).facts
             ) == [review.id]

      assert Ontology.search("review", subject: ticket.id, valid_at: at("2026-11-25T00:00:00Z")).facts ==
               []

      ctx = ctx(session!(pm, %{project_id: triage.id}))

      assert {:ok, %{facts: [%{ref: ref}]}} =
               Tools.call(
                 "ontology.facts",
                 %{"node_id" => ticket.id, "valid_at" => "2026-11-05T00:00:00Z"},
                 ctx
               )

      assert ref == open.ref
    end
  end

  @tag spec: "ontic.ontology.req.search_whole_graph"
  @tag spec: "ontic.ontology.req.neighbors_capped_at_twelve"
  @tag spec: "ontic.tools.ontology_reads_filter"
  test "explicit limits return more than fifty nodes and neighbors", %{triage: triage, pm: pm} do
    hub = node!(triage, "ticket", "Hub")

    for n <- 1..51 do
      peer = node!(triage, "ticket", "Riverstone #{n}")
      assert!(%{subject_id: hub.id, predicate: "relates_to", object_id: peer.id})
    end

    ctx = ctx(session!(pm, %{project_id: triage.id}))

    for invalid <- [nil, "bad", 2.5] do
      assert length(Ontology.search("Riverstone", limit: invalid).nodes) == 20
      assert [%{fold: "ticket", count: 51}] = Ontology.neighbors(hub.id, limit: invalid)
    end

    assert length(Ontology.search("Riverstone").nodes) == 20
    assert [%{fold: "ticket", count: 51}] = Ontology.neighbors(hub.id)

    assert {:ok, %{nodes: nodes}} =
             Tools.call("ontology.search", %{"q" => "Riverstone", "limit" => 51}, ctx)

    assert length(nodes) == 51

    assert {:ok, %{links: links}} =
             Tools.call("ontology.neighbors", %{"node_id" => hub.id, "limit" => 51}, ctx)

    assert length(links) == 51
  end

  describe "neighbors" do
    @tag spec: "ontic.ontology.req.neighbors_filters"
    @tag spec: "ontic.tools.ontology_reads_filter"
    test "narrows by direction, predicate, kind, time and history, with its own cap", %{
      triage: triage,
      pm: pm
    } do
      [a, b, c, d] = for name <- ~w(NB-1 NB-2 NB-3 NB-4), do: node!(triage, "ticket", name)
      zuri = node!(triage, "person", "Zuri Neighbor")

      out = assert!(%{subject_id: a.id, predicate: "blocked_by", object_id: b.id})
      into = assert!(%{subject_id: c.id, predicate: "blocked_by", object_id: a.id})
      related = assert!(%{subject_id: a.id, predicate: "relates_to", object_id: d.id})
      owner = assert!(%{subject_id: zuri.id, predicate: "works_on", object_id: a.id})

      refs = fn entries -> entries |> Enum.map(& &1.ref) |> Enum.sort() end

      assert refs.(Ontology.neighbors(a.id, direction: :out)) == Enum.sort([out.ref, related.ref])
      assert refs.(Ontology.neighbors(a.id, direction: :in)) == Enum.sort([into.ref, owner.ref])

      assert refs.(Ontology.neighbors(a.id, predicate: "blocked_by")) ==
               Enum.sort([out.ref, into.ref])

      assert refs.(Ontology.neighbors(a.id, kind: "person")) == [owner.ref]

      assert [%{ref: person_ref}, %{fold: "ticket", count: 3}] =
               Ontology.neighbors(a.id, limit: 2)

      assert person_ref == owner.ref

      {:ok, _} = Ontology.retract(:owner, related.id)
      {:ok, %{fact: moved}} = Ontology.replace(:owner, out.id, %{object_id: d.id}, [])

      assert out.ref not in refs.(Ontology.neighbors(a.id))
      assert out.ref in refs.(Ontology.neighbors(a.id, include_history: true))

      assert refs.(
               Ontology.neighbors(a.id,
                 valid_at: out.valid_from,
                 predicate: "blocked_by",
                 direction: :out
               )
             ) == [out.ref]

      assert refs.(Ontology.neighbors(a.id, predicate: "blocked_by", direction: :out)) == [
               moved.ref
             ]

      ctx = ctx(session!(pm, %{project_id: triage.id}))

      assert {:ok, %{links: [%{ref: ref, direction: :in}]}} =
               Tools.call(
                 "ontology.neighbors",
                 %{"node_id" => a.id, "direction" => "in", "kind" => "person"},
                 ctx
               )

      assert ref == owner.ref
    end
  end
end
