Code.require_file("../../ontic/backfill/harness_sessions_helper.exs", __DIR__)

defmodule OnticWeb.Peer.BackfillControllerTest do
  # The peer routes a repo backfill on another machine calls: only the
  # operator key, only an allowed domain, only a file the matcher lists,
  # and whole JSONL lines with the digest of exactly the bytes sent.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  alias Ontic.{Domains, FleetStub}
  alias Ontic.Backfill.SessionDiscovery
  alias Ontic.Harness.History.Claude
  alias Ontic.Repos.Catalog
  alias OnticWeb.Peer.{BackfillController, ReadController}

  setup do
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "operator-key")
    FleetStub.write_key!("annex", "work-key", :agent_work)

    File.write!(
      Path.join(Ontic.Paths.config_dir(), "peers.json"),
      Jason.encode!([
        %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
      ])
    )

    File.chmod!(Path.join(Ontic.Paths.config_dir(), "peers.json"), 0o600)

    u = System.unique_integer([:positive])
    root = Ontic.TestTmp.dir!("peer-backfill")
    paths = Ontic.Env.fetch!(Ontic.Paths)
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(paths, :state, Path.join(root, "state")))
    Ontic.TestEnv.put(SessionDiscovery, catalog_wait_ms: 0)

    profile = "wk-#{u}"
    home = Path.join(root, "home")
    registry = Path.join([root, "registry", "claude-profiles"])
    File.mkdir_p!(registry)

    File.write!(
      Path.join(registry, "config.json"),
      Jason.encode!(%{"profiles" => %{profile => %{"config_dir" => home}}})
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: Path.dirname(registry))
    Ontic.TestEnv.put(Ontic.Harness.Antigravity, home: Path.join(root, "gemini"))
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, profile}, :work)

    repo = Path.join(root, "harbor")
    File.mkdir_p!(repo)

    :ok =
      Catalog.put_for_test(%{
        repo_key: "acme/harbor",
        remote_owner: "acme",
        basename: "harbor",
        display_name: "harbor",
        path: repo,
        alternate_paths: [],
        domain: :work,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    dir = Path.join([home, "projects", Claude.project_dir(repo)])
    File.mkdir_p!(dir)
    %{repo: repo, dir: dir, profile: profile, root: root}
  end

  defp session!(ctx, body \\ nil) do
    id = Ecto.UUID.generate()

    line =
      Jason.encode!(%{"type" => "user", "cwd" => ctx.repo, "timestamp" => "2026-12-01T09:00:00Z"})

    File.write!(Path.join(ctx.dir, id <> ".jsonl"), body || line <> "\n")
    id
  end

  defp peer_post(key, path, body) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("content-type", "application/json")
    |> dispatch(OnticWeb.AgentEndpoint, :post, path, Jason.encode!(body))
  end

  defp fetch(ctx, attrs) do
    body =
      Map.merge(
        %{"repo_key" => "acme/harbor", "profile" => ctx.profile, "domain" => "work"},
        attrs
      )

    peer_post("operator-key", "/peer/v1/operator/backfill/sessions/fetch", body)
  end

  @tag spec: "ontic.repo_backfill.peer_routes"
  test "auth, domain, path injection and matcher boundaries hold on backfill routes", ctx do
    id = session!(ctx)
    body = %{"repo_key" => "acme/harbor", "domain" => "work"}

    assert peer_post("work-key", "/peer/v1/operator/backfill/sessions", body).status == 403

    assert peer_post("operator-key", "/peer/v1/operator/backfill/sessions", %{
             body
             | "domain" => "personal"
           }).status ==
             403

    assert fetch(ctx, %{"session_id" => id, "domain" => "personal"}).status == 403

    conn = peer_post("operator-key", "/peer/v1/operator/backfill/sessions", body)
    assert %{"status" => "ok", "sessions" => [listed]} = json_response(conn, 200)
    assert listed["session_id"] == id
    refute Map.has_key?(listed, "text")

    assert fetch(ctx, %{"session_id" => id, "project_dir" => ctx.dir}).status == 400

    path_conn =
      BackfillController.fetch(
        Plug.Conn.assign(build_conn(), :peer_domains, [:work]),
        %{
          "repo_key" => "acme/harbor",
          "profile" => ctx.profile,
          "session_id" => id,
          "domain" => "work",
          "path" => "/etc/passwd"
        }
      )

    assert json_response(path_conn, 400)["error"] =~ "not path"
    assert fetch(ctx, %{"session_id" => "../../etc/passwd"}).status == 404
    assert fetch(ctx, %{"session_id" => Ecto.UUID.generate()}).status == 404

    stray =
      session!(ctx, Jason.encode!(%{"cwd" => Path.join(ctx.root, "harbor_client")}) <> "\n")

    assert fetch(ctx, %{"session_id" => stray}).status == 404
    assert ReadController.build_snapshot()["capabilities"]["backfill_sessions"] == true
  end

  @tag spec: "ontic.repo_backfill.peer_compat"
  test "a caller that sends no harnesses gets Claude alone, and a fetch names a harness only when it is not Claude",
       ctx do
    claude = session!(ctx)

    home =
      Ontic.HarnessSessionsHelper.profile!(
        Path.join(ctx.root, "registry"),
        :codex,
        "cx-peer",
        Path.join(ctx.root, "codex"),
        :work
      )

    {codex, _path} = Ontic.HarnessSessionsHelper.codex_rollout!(home, ctx.repo)
    body = %{"repo_key" => "acme/harbor", "domain" => "work"}
    path = "/peer/v1/operator/backfill/sessions"

    listed = fn conn ->
      conn
      |> json_response(200)
      |> Map.fetch!("sessions")
      |> Enum.map(&{&1["harness"], &1["session_id"]})
    end

    assert listed.(peer_post("operator-key", path, body)) == [{"claude", claude}]

    assert Enum.sort(
             listed.(
               peer_post("operator-key", path, Map.put(body, "harnesses", ["claude", "codex"]))
             )
           ) ==
             Enum.sort([{"claude", claude}, {"codex", codex}])

    assert peer_post("operator-key", path, Map.put(body, "harnesses", ["zed"])).status == 400
    assert peer_post("operator-key", path, Map.put(body, "harnesses", "codex")).status == 400

    assert fetch(ctx, %{"session_id" => claude}).status == 200

    assert fetch(ctx, %{"session_id" => codex, "profile" => "cx-peer", "harness" => "codex"}).status ==
             200

    assert fetch(ctx, %{"session_id" => codex, "profile" => "cx-peer"}).status == 404

    assert fetch(ctx, %{"session_id" => codex, "profile" => "cx-peer", "harness" => "zed"}).status ==
             400

    assert ReadController.build_snapshot()["capabilities"]["backfill_harnesses"] ==
             ~w(claude codex antigravity grok)
  end

  @tag spec: "ontic.repo_backfill.tail_peer"
  test "with an offset and the prefix's digest a fetch sends only the new whole lines, else 409",
       ctx do
    first = ~s({"type":"user","cwd":"#{ctx.repo}","timestamp":"2026-12-01T09:00:00Z"}\n)
    id = session!(ctx, first <> ~s({"n":2}\n{"n":3,"half))
    sha = &(:sha256 |> :crypto.hash(&1) |> Base.encode16(case: :lower))
    tail = %{"session_id" => id, "offset" => byte_size(first), "prefix_sha256" => sha.(first)}

    conn = fetch(ctx, tail)
    assert conn.status == 200
    assert conn.resp_body == ~s({"n":2}\n)
    assert get_resp_header(conn, "x-ontic-sha256") == [sha.(~s({"n":2}\n))]
    assert fetch(ctx, %{tail | "offset" => "#{byte_size(first)}"}).status == 200

    # Earlier bytes that differ, or nothing whole past the offset, is a
    # conflict, never the 404 that means gone or out of date.
    changed = json_response(fetch(ctx, %{tail | "prefix_sha256" => sha.("other")}), 409)
    assert changed["reason"] == "changed"
    assert changed["error"] =~ "Earlier bytes of this session changed"

    at_end = %{
      tail
      | "offset" => byte_size(first) + 8,
        "prefix_sha256" => sha.(first <> ~s({"n":2}\n))
    }

    assert json_response(fetch(ctx, at_end), 409)["reason"] == "nothing_new"

    assert fetch(ctx, Map.delete(tail, "prefix_sha256")).status == 400
    assert fetch(ctx, %{tail | "offset" => "-4"}).status == 400
    assert ReadController.build_snapshot()["capabilities"]["backfill_tail"] == true
  end

  @tag spec: "ontic.access.req.one_domain_link"
  test "a session of a personal login in a work repository names it to no work-only link", ctx do
    id = session!(ctx)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, ctx.profile}, :personal)
    body = %{"repo_key" => "acme/harbor", "domain" => "work"}
    list = fn -> peer_post("operator-key", "/peer/v1/operator/backfill/sessions", body) end

    assert %{"sessions" => []} = json_response(list.(), 200)
    assert fetch(ctx, %{"session_id" => id}).status == 404

    path = Path.join(Ontic.Paths.config_dir(), "peers.json")
    [entry] = path |> File.read!() |> Jason.decode!()
    File.write!(path, Jason.encode!([%{entry | "allowed_domains" => ["work", "personal"]}]))
    assert %{"sessions" => [%{"session_id" => ^id}]} = json_response(list.(), 200)
    assert fetch(ctx, %{"session_id" => id}).status == 200
  end
end
