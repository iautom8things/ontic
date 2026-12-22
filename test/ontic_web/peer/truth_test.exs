defmodule OnticWeb.Peer.TruthTest do
  use OnticWeb.ConnCase, async: true
  @moduletag :web_platform
  alias Ontic.{FleetStub, Instances, Paths, Projects, Repo}
  alias Ontic.Ontology.TruthImport

  defp fetch(project) do
    build_conn()
    |> put_req_header("x-ontic-peer", "receiver")
    |> put_req_header("authorization", "Bearer receiver-test-key")
    |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/projects/#{project.slug}/truth", nil)
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  test "the operator needs both the project grant and the peer domain, and GET writes nothing" do
    FleetStub.use_stub!()
    FleetStub.write_key!("receiver", "receiver-test-key")
    p = Projects.get_by_slug("triage", as: :owner)
    config = Paths.config_dir()
    {_, seed} = :crypto.generate_key(:eddsa, :ed25519)
    File.write!(Path.join(config, "truth.key"), seed)
    assert fetch(p).status == 404

    File.write!(
      Path.join(config, "truth.json"),
      Jason.encode!(%{"receiver" => %{p.slug => %{domain: p.domain, refs: [], withdraw: []}}})
    )

    assert fetch(p).status == 404

    File.write!(
      Instances.peers_path(),
      Jason.encode!([%{name: "receiver", ssh_target: "me@receiver", allowed_domains: [p.domain]}])
    )

    File.chmod!(Instances.peers_path(), 0o600)
    conn = fetch(p)
    assert conn.status == 200
    assert conn.resp_body =~ "signature"
    assert Repo.aggregate(TruthImport, :count) == 0
    File.rm!(Path.join(config, "truth.json"))
    assert fetch(p).status == 404
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  test "an offline peer stays pending and cannot acknowledge or replay a previous revision" do
    FleetStub.use_stub!()
    project = Projects.get_by_slug("triage", as: :owner)
    alias Ontic.Ontology.{TruthSnapshot, TruthRevision}
    {public, seed} = :crypto.generate_key(:eddsa, :ed25519)
    File.write!(Path.join(Paths.config_dir(), "truth.key"), seed)

    grant = fn ids ->
      File.write!(
        Path.join(Paths.config_dir(), "truth.json"),
        Jason.encode!(%{
          "receiver" => %{
            project.slug => %{
              domain: project.domain,
              refs: [],
              withdraw: ids,
              publisher: Base.encode16(public)
            }
          }
        })
      )
    end

    Ontic.TestEnv.put(Instances.Config, name: "receiver")
    grant.([])
    assert [pending] = TruthRevision.pending(project)
    assert pending =~ "offline"
    assert {:error, _} = TruthRevision.authorize("receiver", project)
    assert {:ok, first} = TruthSnapshot.for_peer("receiver", project)
    assert {:ok, _} = TruthImport.receive_peer(project, first, public)
    assert {:ok, _} = TruthRevision.acknowledge(project, "receiver", TruthRevision.digest(first))
    FleetStub.peer!("receiver", %{status: :online, allowed_domains: [project.domain]})
    assert [] = TruthRevision.pending(project)
    grant.([Ontic.Ontology.Ref.generate()])
    assert [behind] = TruthRevision.pending(project)
    assert behind =~ "behind"
    assert {:ok, second} = TruthSnapshot.for_peer("receiver", project)

    assert {:error, _} =
             TruthRevision.acknowledge(project, "receiver", TruthRevision.digest(first))

    assert {:ok, _} = TruthImport.receive_peer(project, second, public)
    [_, body] = :binary.split(second, "\n")
    conflicting_ref = Ontic.Ontology.Ref.generate()
    altered = Jason.decode!(body) |> Map.put("withdraw", [conflicting_ref]) |> Jason.encode!()
    signed = altered <> "\n"
    sig = :crypto.sign(:eddsa, :none, signed, [seed, :ed25519])
    conflicting = Jason.encode!(%{signature: Base.encode64(sig)}) <> "\n" <> signed
    receipts = Repo.all(TruthImport)
    assert {:error, :stale_revision} = TruthImport.receive_peer(project, conflicting, public)
    assert Repo.all(TruthImport) == receipts
    assert {:error, :stale_revision} = TruthImport.receive_peer(project, first, public)
    assert {:ok, %{}} = TruthImport.receive_peer(project, second, public)
    assert Repo.all(TruthImport) == receipts
  end
end
