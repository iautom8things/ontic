defmodule Ontic.Ontology.SeedsTest do
  # priv/repo/seeds.exs in the sandbox: the core kinds and link kinds, and a
  # second run that writes nothing.
  # async: false -- truncates baseline seeds inside sandbox to test fresh seeding
  use Ontic.DataCase, async: false

  @moduletag :ontology

  setup do
    truncate_seeds!()
    :ok
  end

  alias Ontic.Ontology
  alias Ontic.Ontology.{Kind, LinkKind}

  @seeds "priv/repo/seeds.exs"

  defp counts do
    for table <- ["kinds", "link_kinds", "agents", "agent_versions", "projects", "changes"],
        into: %{},
        do: {table, Repo.query!("SELECT count(*) FROM #{table}").rows}
  end

  @tag spec: "ontic.ontology.req.agents_apart_from_people"
  test "the seeds keep agents apart from people on repeated runs" do
    assert :ok = Ontology.Seeds.run!()
    count = Repo.aggregate(Kind, :count)
    assert :ok = Ontology.Seeds.run!()

    assert %Kind{family: :agents, glyph: "agent"} = Repo.get_by!(Kind, key: "agent")
    assert %Kind{family: :people} = Repo.get_by!(Kind, key: "person")
    assert Repo.aggregate(Kind, :count) == count
  end

  @tag spec: "ontic.ontology.req.core_kinds_seeded"
  test "seeds approve the 14 core kinds and the link kinds, and a second run adds nothing" do
    Code.eval_file(@seeds)
    after_first = counts()
    Code.eval_file(@seeds)

    assert counts() == after_first

    kinds = Map.new(Ontology.kinds(), &{&1.key, &1})

    for key <-
          ~w(project person decision artifact conversation meeting slack_channel slack_thread note ticket repo pull_request agent domain) do
      assert %Kind{status: :approved} = kinds[key], "no approved kind #{key}"
    end

    assert map_size(kinds) == 14
    assert kinds["slack_channel"].label == "Slack channel"

    assert %LinkKind{
             status: :approved,
             from_kinds: ["person"],
             to_kinds: ["project"],
             cardinality: :many
           } = Repo.get_by!(LinkKind, key: "stakeholder_of")

    for link_kind <- Ontology.link_kinds() do
      assert link_kind.status == :approved
      assert link_kind.cardinality in [:one, :many]
    end
  end

  @tag spec: "ontic.ontology.req.decision_records"
  test "an install seeded before the decision predicates gains them on the next run" do
    {:ok, held} =
      Ontology.propose_link_kind(:owner, %{
        key: "note",
        label: "the install's own note",
        object: :value,
        cardinality: :many
      })

    assert :ok = Ontology.Seeds.run!()

    assert %LinkKind{status: :approved, to_kinds: ["person"], cardinality: :many} =
             Repo.get_by!(LinkKind, key: "decided_by")

    assert %LinkKind{status: :approved, object: :value, value_type: :text} =
             Repo.get_by!(LinkKind, key: "because")

    assert %LinkKind{
             status: :approved,
             from_kinds: ["decision"],
             to_kinds: ["decision"],
             acyclic: true,
             irreflexive: true
           } = Repo.get_by!(LinkKind, key: "supersedes")

    assert Repo.reload!(held).label == held.label
  end
end
