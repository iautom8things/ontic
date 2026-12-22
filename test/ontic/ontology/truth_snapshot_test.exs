defmodule Ontic.Ontology.TruthSnapshotTest do
  use Ontic.DataCase, async: true
  @moduletag :ontology
  @moduletag :tmp_dir
  alias Ecto.Adapters.SQL.Sandbox
  alias Ontic.{Ontology, Projects, Repo}
  alias Ontic.Ontology.{Fact, TruthImport, TruthSnapshot}

  defp workspace(n) do
    {:ok, project} =
      Projects.create(:owner, %{slug: "exchange-#{n}", name: "Exchange #{n}", domain: :work})

    project
  end

  defp person(project) do
    {:ok, person} =
      Ontology.create_node(:owner, %{
        kind: "person",
        name: "Sam #{project.slug}",
        project_id: project.id,
        domain: :work
      })

    person
  end

  defp claim(project, attrs) do
    defaults = %{project_id: project.id, subject_id: project.node_id, predicate: "note"}
    {:ok, %{fact: fact}} = Ontology.assert(:owner, Map.merge(defaults, attrs))
    {:ok, confirmed} = Ontology.confirm(:owner, fact.id)
    confirmed
  end

  defp publish(n, dir, seed) do
    :ok = Sandbox.checkout(Repo)
    project = workspace(n)
    private = claim(project, %{value: "hidden premise", qualifiers: %{"scope" => "private"}})
    middle = claim(project, %{value: "hidden inference", derived_from: [private.id]})
    leaf = claim(project, %{value: "hidden conclusion", derived_from: [middle.id]})

    person =
      claim(project, %{
        subject_id: person(project).id,
        predicate: "owns",
        qualifiers: %{"scope" => "shared"},
        object_id: project.node_id
      })

    state = claim(project, %{predicate: "status", value: "paused", derived_from: [person.id]})
    local = claim(project, %{value: "agreed", derived_from: [person.id]})
    claim(project, %{value: "hidden unrelated", qualifiers: %{"scope" => "shared"}})
    refs = Enum.map([state, local, private, middle, leaf], & &1.ref)
    :ok = TruthSnapshot.write(project, dir, refs, seed)
    {:ok, withdrawal} = TruthSnapshot.export(project, [], seed, [state.ref, local.ref])
    :ok = Sandbox.checkin(Repo)
    {project, state, person, local, withdrawal}
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  test "signed escaped secrets are rejected before any database access" do
    n = System.unique_integer([:positive])
    work = workspace(n)
    sender = %{workspace("sender-#{n}") | slug: work.slug}
    {public, seed} = :crypto.generate_key(:eddsa, :ed25519)
    remote = claim(sender, %{value: "placeholder"})
    {:ok, bytes} = TruthSnapshot.export(sender, [remote.ref], seed)
    [_, body] = :binary.split(bytes, "\n")
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.FoundSecrets)
    id = make_ref()
    :ok = :telemetry.attach(id, [:ontic, :repo, :query], &__MODULE__.record_query/4, {self(), id})

    try do
      for replacement <- [~S("\u0067hp_test"), ~S({"note":["\u0067hp_test"]})] do
        escaped = String.replace(body, ~s("placeholder"), replacement)
        assert :clean = Ontic.Secrets.screen(escaped)
        sig = :crypto.sign(:eddsa, :none, escaped, [seed, :ed25519])
        signed = Jason.encode!(%{signature: Base.encode64(sig)}) <> "\n" <> escaped
        assert {:error, :invalid_snapshot} = TruthImport.receive_snapshot(work, signed, public)
        refute_received ^id
      end
    after
      :telemetry.detach(id)
    end
  end

  def record_query(_, _, _, {owner, id}) do
    if self() == owner, do: send(owner, id)
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  test "Work imports cannot merge with or dispute a hidden Personal statement" do
    {public, seed} = :crypto.generate_key(:eddsa, :ed25519)

    for value <- ["active", "paused"] do
      n = System.unique_integer([:positive])
      work = workspace(n)
      sender = workspace("sender-#{n}")
      {:ok, home} = Projects.create(:owner, %{name: "Home #{n}", domain: :personal})
      hidden = claim(home, %{subject_id: work.node_id, predicate: "status", value: "active"})
      remote = claim(sender, %{predicate: "status", value: value})
      {:ok, bytes} = TruthSnapshot.export(%{sender | slug: work.slug}, [remote.ref], seed)
      assert bytes =~ remote.ref

      assert {:error, :invalid_claim} = TruthImport.receive_snapshot(work, bytes, public)

      assert {:ok, %{fact: %{status: :current}, sources: [], conflict: nil}} =
               Ontology.explain(hidden.ref, as: :owner)

      refute Repo.get_by(TruthImport, project_id: work.id)
      refute Repo.get_by(Ontic.Ontology.Source, project_id: work.id, kind: :truth_snapshot)
    end
  end

  @tag spec: "ontic.ontology.req.project_truth"
  test "current Truth and Health agree when the only visible origin withdraws" do
    n = System.unique_integer([:positive])
    work = workspace(n)
    sender = workspace("sender-#{n}")
    sender = %{sender | slug: work.slug}
    {public, seed} = :crypto.generate_key(:eddsa, :ed25519)
    remote = claim(sender, %{value: "Published"})
    {:ok, bytes} = TruthSnapshot.export(sender, [remote.ref], seed)
    {:ok, ids} = TruthImport.receive_snapshot(work, bytes, public)
    {:ok, fact} = Ontology.confirm(:owner, Map.fetch!(ids, remote.ref))
    assert [%{source_gone: false}] = Ontology.project_truth(work, nil)
    assert OnticWeb.ProjectLive.Facts.stats(work)["gone"] == 0

    {:ok, withdrawal} = TruthSnapshot.export(sender, [], seed, [remote.ref])
    assert {:ok, _} = TruthImport.receive_snapshot(work, withdrawal, public)
    assert [%{review: :confirmed, source_gone: true}] = Ontology.project_truth(work, nil)
    assert OnticWeb.ProjectLive.Facts.stats(work)["gone"] == 1

    {:ok, home} = Projects.create(:owner, %{name: "Home #{n}", domain: :personal})
    source = %{kind: :manual, locator: %{"journal" => home.slug}, project_id: home.id}
    projectless = %{source | project_id: nil, locator: %{"loose" => work.slug}}
    attrs = %{value: "Published", sources: [source, projectless]}
    assert claim(work, attrs).id == fact.id
    assert [%{source_gone: true}] = Ontology.project_truth(work, nil)
    assert OnticWeb.ProjectLive.Facts.stats(work)["gone"] == 1
    assert OnticWeb.ProjectLive.Facts.review_total(work, "gone", nil) == 1

    assert [%{id: id, source_gone: true}] =
             OnticWeb.ProjectLive.Facts.review_page(work, "gone", nil, nil, 10)

    assert id == fact.id
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  test "isolated publisher and receiver keep identities, premise closure, conflicts and withdrawals",
       %{tmp_dir: dir} do
    n = System.unique_integer([:positive])
    {public, seed} = :crypto.generate_key(:eddsa, :ed25519)

    {remote, state, owner, agreed, withdrawal} =
      Task.async(fn -> publish(n, dir, seed) end) |> Task.await(to_timeout(second: 15))

    refute Repo.get(Fact, state.id)
    project = workspace(n)
    assert remote.id != project.id
    sam = person(project)
    current = claim(project, %{predicate: "status", value: "active"})
    local = claim(project, %{value: "agreed"})
    bytes = File.read!(Path.join(dir, ".ontic/truth.jsonl"))
    refute bytes =~ "hidden"

    assert {:error, :invalid_snapshot} =
             TruthImport.receive_snapshot(
               project,
               String.replace(bytes, "paused", "forged"),
               public
             )

    assert {:error, _} =
             TruthImport.receive_snapshot(
               project,
               bytes,
               elem(:crypto.generate_key(:eddsa, :ed25519), 0)
             )

    assert {:error, _} =
             TruthImport.receive_snapshot(%{project | domain: :personal}, bytes, public)

    assert Repo.aggregate(TruthImport, :count) == 0
    assert {:ok, ids} = TruthSnapshot.read(project, dir, public)
    assert map_size(ids) == 3
    assert ids[agreed.ref] == local.id
    imported = Repo.get!(Fact, ids[state.ref])
    assert imported.review == :unreviewed
    assert imported.status == :conflict
    assert Repo.get!(Fact, current.id).status == :conflict
    remote_owner = Repo.get!(Fact, ids[owner.ref])
    assert remote_owner.subject_id != sam.id
    assert remote_owner.object_node_id == project.node_id
    assert Ontology.review_state(imported).derived_from == [remote_owner.ref]
    assert {:ok, ^ids} = TruthSnapshot.read(project, dir, public)
    assert Repo.aggregate(TruthImport, :count) == 3
    assert {:error, _} = TruthImport.receive_snapshot(project, withdrawal <> " ", public)
    assert {:ok, _} = TruthImport.receive_snapshot(project, withdrawal, public)
    assert Repo.get!(Fact, imported.id).retired_at
    assert Repo.get!(Fact, current.id).status == :current
    assert Fact.standing?(Repo.get!(Fact, local.id))
    assert {:ok, replay} = TruthSnapshot.read(project, dir, public)
    assert replay[state.ref] == nil

    {other_public, other_seed} = :crypto.generate_key(:eddsa, :ed25519)
    [_, body] = :binary.split(bytes, "\n")
    other_sig = :crypto.sign(:eddsa, :none, body, [other_seed, :ed25519])
    independent = Jason.encode!(%{signature: Base.encode64(other_sig)}) <> "\n" <> body
    assert {:ok, other} = TruthImport.receive_snapshot(project, independent, other_public)
    assert other[state.ref] != imported.id
    assert Repo.get!(Fact, other[state.ref]).status == :conflict
    assert {:ok, _} = TruthImport.receive_snapshot(project, withdrawal, public)
    assert Fact.standing?(Repo.get!(Fact, other[state.ref]))

    assert {:ok, _} = Ontology.retract(:owner, other[state.ref])

    assert {:error, :retracted} =
             Ontology.assert(:owner, %{
               project_id: project.id,
               subject_id: project.node_id,
               predicate: "status",
               value: "paused"
             })
  end
end
