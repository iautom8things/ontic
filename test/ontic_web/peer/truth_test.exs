defmodule OnticWeb.Peer.TruthTest do
  use OnticWeb.ConnCase, async: true
  @moduletag :web_platform
  alias Ontic.{FleetStub, Instances, Paths, Projects, Repo, SecretsProbe}
  alias Ontic.Ontology.{TruthImport, TruthRevision, TruthSnapshot}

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

  defp publisher!(project, grants) do
    {public, seed} = :crypto.generate_key(:eddsa, :ed25519)
    File.write!(Path.join(Paths.config_dir(), "truth.key"), seed)
    grant!(project, grants)
    public
  end

  defp grant!(project, ids) do
    File.write!(
      Path.join(Paths.config_dir(), "truth.json"),
      Jason.encode!(%{
        "receiver" => %{project.slug => %{domain: project.domain, refs: [], withdraw: ids}}
      })
    )
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  test "facts are never asked of a machine that may not call here" do
    FleetStub.use_stub!()
    test = self()
    project = Projects.get_by_slug("triage", as: :owner)
    {public, _seed} = :crypto.generate_key(:eddsa, :ed25519)

    FleetStub.online!("annex", %{}, fn conn ->
      send(test, {:asked, conn.request_path})
      Plug.Conn.send_resp(conn, 404, "")
    end)

    assert {:error, :unavailable} = TruthSnapshot.request("annex", project, public)
    assert_received {:asked, "/peer/v1/projects/triage/truth"}

    File.write!(
      Instances.peers_path(),
      ~s([{"name":"annex","ssh_target":"me@annex","allowed_domains":["work"],"may_call_here":false}])
    )

    File.chmod!(Instances.peers_path(), 0o600)
    assert {:error, :unavailable} = TruthSnapshot.request("annex", project, public)
    refute_received {:asked, _}
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  test "a snapshot is scanned with no transaction open, and only the scanned bytes are issued" do
    FleetStub.use_stub!()
    project = Projects.get_by_slug("triage", as: :owner)
    publisher!(project, [])
    late = Ontic.Ontology.Ref.generate()

    SecretsProbe.use!(fn _ -> {:found, [%{kind: "token", start: 0, length: 1}]} end)
    assert {:error, :forbidden} = TruthSnapshot.for_peer("receiver", project)
    assert_received {:scanned, _, false}
    assert Repo.all(TruthRevision) == []

    # The grant changes while the first body is scanned.
    SecretsProbe.use!(fn body ->
      unless body =~ late, do: grant!(project, [late])
      :clean
    end)

    assert {:ok, bytes} = TruthSnapshot.for_peer("receiver", project)
    [_, body] = :binary.split(bytes, "\n")
    assert_received {:scanned, first, false}
    assert_received {:scanned, ^body, false}
    refute first =~ late
    assert body =~ late
    assert [%{revision: 1}] = Repo.all(TruthRevision)

    # A grant that never settles is refused, and stores no further revision.
    SecretsProbe.use!(fn _ ->
      grant!(project, [Ontic.Ontology.Ref.generate()])
      :clean
    end)

    grant!(project, [])
    assert {:error, :forbidden} = TruthSnapshot.for_peer("receiver", project)
    assert [%{revision: 1}] = Repo.all(TruthRevision)
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  test "a project that changes domain during the scan is not published" do
    FleetStub.use_stub!()
    {:ok, project} = Projects.create(:owner, %{slug: "moving", name: "Moving", domain: :work})
    publisher!(project, [])

    SecretsProbe.use!(fn text ->
      if text =~ ~s("domain":"work") do
        assert {:ok, %{domain: :personal}} =
                 Projects.update(:owner, project, %{domain: :personal})
      end

      :clean
    end)

    assert {:error, :forbidden} = TruthSnapshot.for_peer("receiver", project)
    assert_received {:scanned, _, false}
    assert Repo.all(TruthRevision) == []
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  test "the publisher is asked with nothing imported, and a stale answer or a stop leaves nothing" do
    FleetStub.use_stub!()
    Ontic.TestEnv.put(Instances.Config, name: "receiver")
    project = Projects.get_by_slug("triage", as: :owner)
    # The receipt of a withdrawn claim is the smallest thing an import writes.
    public = publisher!(project, [Ontic.Ontology.Ref.generate()])
    {:ok, bytes} = TruthSnapshot.for_peer("receiver", project)
    revisions = Repo.all(TruthRevision)
    empty = fn -> Repo.all(TruthImport) == [] and Repo.all(TruthRevision) == revisions end

    ask = fn answer ->
      fn ->
        refute Repo.in_transaction?()
        assert empty.()
        answer.()
      end
    end

    stale = ask.(fn -> :error end)
    assert {:error, :stale_revision} = TruthImport.receive_peer(project, bytes, public, stale)
    assert empty.()

    stop = ask.(fn -> exit(:stopped) end)
    assert catch_exit(TruthImport.receive_peer(project, bytes, public, stop)) == :stopped
    assert empty.()

    assert {:ok, _} = TruthImport.receive_peer(project, bytes, public, ask.(fn -> :ok end))
    assert [%{withdrawn: true}] = Repo.all(TruthImport)

    # An import that cannot apply never reaches the publisher.
    grant!(project, [])
    {:ok, next} = TruthSnapshot.for_peer("receiver", project)
    assert {:ok, _} = TruthImport.receive_peer(project, next, public)

    assert {:error, :stale_revision} =
             TruthImport.receive_peer(project, bytes, public, fn -> flunk("asked") end)
  end
end
