defmodule OnticWeb.Peer.FactsControllerTest do
  # What a linked machine may ask here to keep facts the same on both.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.fact_sync"

  alias Ontic.{FleetStub, Instances, Projects}
  alias Ontic.Fleet.FactSync
  alias OnticWeb.Peer.ReadController

  setup do
    FleetStub.use_stub!()
    Ontic.TestEnv.put(FactSync, on: true)
    FleetStub.write_key!("annex", "operator-key")
    FleetStub.write_key!("annex", "agent-key", :agent_work)
    link!()
    u = System.unique_integer([:positive])

    {:ok, birch} =
      Projects.create(:owner, %{
        name: "Birch #{u}",
        domain: :work,
        repo_key: "northwind/birch-#{u}"
      })

    {:ok, fern} =
      Projects.create(:owner, %{
        name: "Fern #{u}",
        domain: :personal,
        repo_key: "northwind/fern-#{u}"
      })

    {:ok, u: u, birch: birch, fern: fern}
  end

  defp link!(entry \\ %{}) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = Map.merge(%{name: "annex", ssh_target: "me@annex", allowed_domains: [:work]}, entry)
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp ask(act, body, key \\ "operator-key") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/json")
    |> dispatch(
      OnticWeb.AgentEndpoint,
      :post,
      "/peer/v1/operator/facts/#{act}",
      Jason.encode!(body)
    )
  end

  defp identity(project, domain),
    do: %{"domain" => domain, "repo" => project.repo_key, "slug" => project.slug}

  test "a project of the other domain reads as one that is not here", ctx do
    fern = identity(ctx.fern, "personal")

    assert %{"projects" => [%{"reason" => "none"}]} =
             json_response(ask("compare", %{projects: [fern]}), 200)

    for act <- ~w(digests ids fetch push things) do
      body = %{project: fern, buckets: [0], ids: [], rows: [], things: []}

      assert json_response(ask(act, body), 404)["error"] ==
               "That project is not shared with your machine."
    end
  end

  test "a link with one domain exchanges the merges of a project it serves", ctx do
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Clean)

    # It took in facts before, so it writes no first backup now.
    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Took in facts", fn change ->
        Ontic.Repo.insert(%Ontic.Ontology.Sync.Receipt{
          project_id: ctx.birch.id,
          machine: "attic",
          change_id: change.id,
          fact_ids: [],
          changed: 0
        })
      end)

    merge = %{kind: "person", goes: "robin", stays: "Robin Vale", elsewhere: false, rev: 1}
    body = %{project: identity(ctx.birch, "work"), things: [merge]}

    assert %{"things" => [%{"goes" => "robin", "stays" => "Robin Vale", "rev" => 1}]} =
             json_response(ask("things", body), 200)
  end

  test "compare names the domains shared here, also with no project" do
    assert json_response(ask("compare", %{projects: []}), 200) ==
             %{"domains" => ["work"], "projects" => []}

    link!(%{allowed_domains: [:work, :personal]})

    assert %{"domains" => ["work", "personal"]} =
             json_response(ask("compare", %{projects: []}), 200)
  end

  test "nothing is answered to a machine that may not ask or call here, or to an agent's key",
       ctx do
    body = %{project: identity(ctx.birch, "work")}
    assert ask("digests", body, "agent-key").status == 403

    link!(%{may_ask_here: false})

    assert json_response(ask("digests", body), 403)["error"] ==
             "This machine shares no facts with yours."

    # The sync asks for less than a call does, and a call stays refused.
    link!(%{may_call_here: false, may_ask_here: true})
    assert FactSync.domains("annex") == [:work]
    assert ask("digests", body).status == 401
  end

  test "while it is off no route answers and the snapshot does not name it", ctx do
    Ontic.TestEnv.put(FactSync, on: false)
    assert ask("compare", %{projects: [identity(ctx.birch, "work")]}).status == 404
    refute ReadController.build_snapshot()["capabilities"]["fact_sync"]
  end

  test "what cannot be read is refused in words", ctx do
    project = identity(ctx.birch, "work")
    assert json_response(ask("compare", %{}), 422)["error"] == "Send projects."

    assert json_response(ask("ids", %{project: project, buckets: [256]}), 422)["error"] =~
             "0 to 255"

    assert json_response(ask("fetch", %{project: project, ids: ["x"]}), 422)["error"] =~
             "Send ids"

    assert json_response(ask("push", %{project: project, rows: "x"}), 422)["error"] =~
             "at most 500"
  end
end
