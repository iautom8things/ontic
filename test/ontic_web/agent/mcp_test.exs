defmodule OnticWeb.Agent.McpTest do
  # /mcp on the agent endpoint, through OnticWeb.AgentEndpoint as the harness
  # MCP clients reach it: the bearer, the tool list as the grant, and the
  # browser endpoint's refusal. Bearers come from Ontic.Tools.Tokens, the
  # issue and revoke functions C1 calls from Runtime.start_session/2.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Ecto.Query
  import ExUnit.CaptureLog
  import Ontic.ToolsHelpers

  alias Ontic.{Agents, Repo}
  alias Ontic.Sessions.McpToken
  alias Ontic.Tools.Tokens

  setup :clean_secrets

  setup do
    seeded = seed!()
    pm = session!(seeded.pm)
    %{seeded: seeded, pm: pm, bearer: bearer!(pm)}
  end

  @tag spec: "ontic.tools.mcp_on_agent_endpoint"
  test "initialize and tools/list answer 200 with JSON-RPC results carrying their ids", %{
    bearer: b
  } do
    init = b |> mcp("initialize", %{"protocolVersion" => "2025-06-18", "capabilities" => %{}}, 7)

    assert %{"id" => 7, "result" => result} = json_response(init, 200)
    assert result["protocolVersion"] == "2025-06-18"
    assert result["serverInfo"]["name"] == "ontic"
    assert result["capabilities"]["tools"]

    assert build_conn()
           |> post_mcp(b, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
           |> response(202) == ""

    assert %{"id" => 8, "result" => %{"tools" => [_ | _]}} =
             b |> mcp("tools/list", %{}, 8) |> json_response(200)
  end

  @tag spec: ["ontic.tools.mcp_on_agent_endpoint", "ontic.access.req.browser_refuses_agent_paths"]
  test "the browser endpoint answers 404 to POST /mcp with a live bearer and a signed-in cookie",
       %{bearer: b} do
    {:ok, %{fact: fact}} = poller_fact!()

    conn =
      signed_in_cookie()
      |> put_req_header("authorization", "Bearer " <> b)
      |> put_req_header("content-type", "application/json")
      |> dispatch(
        OnticWeb.Endpoint,
        :post,
        "/mcp",
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "ontology.search", "arguments" => %{"q" => "poller"}}
        })
      )

    assert conn.status == 404
    refute conn.resp_body =~ fact.ref
    assert count("served_refs") == 0
  end

  @tag spec: "ontic.tools.show_part_html"
  test "a widget's screenshots come back as image blocks after the text, never in its JSON", %{
    bearer: b
  } do
    Ontic.TestEnv.put(:part_snap, Ontic.Parts.SnapStub)
    png = Base.encode64(Ontic.Parts.SnapStub.png())

    args = %{
      "kind" => "html",
      "spec" => %{"title" => "Pricing", "html" => "<p>Hi</p>"},
      "screenshot" => true
    }

    assert %{"result" => %{"isError" => false, "content" => [text | images]}} =
             b
             |> mcp("tools/call", %{"name" => "thread_show_part", "arguments" => args}, 4)
             |> json_response(200)

    assert [
             %{"type" => "image", "mimeType" => "image/png", "data" => ^png},
             %{"type" => "image", "mimeType" => "image/png", "data" => ^png}
           ] = images

    assert %{"type" => "text", "text" => json} = text
    assert %{"part_ref" => "p-" <> _} = decoded = Jason.decode!(json)
    refute Map.has_key?(decoded, "screenshots")
    refute json =~ png
  end

  @tag spec: "ontic.tools.bearer_required"
  test "a revoked bearer gets 401 and writes nothing; a 9-hour-old live bearer still runs",
       %{seeded: seeded, pm: pm, bearer: b} do
    assert Tokens.revoke(pm.id) == 1
    facts = count("facts")
    changes = count("changes")

    conn =
      post_mcp(
        build_conn(),
        b,
        rpc("tools/call", %{
          "name" => "ontology.assert",
          "arguments" => %{
            "subject_kind" => "person",
            "subject_name" => "Zuri Yale",
            "predicate" => "stakeholder_of",
            "object_id" => seeded.triage.node_id
          }
        })
      )

    assert conn.status == 401
    assert count("facts") == facts
    assert count("changes") == changes

    live = session!(seeded.pm)
    long_lived = bearer!(live)
    nine_hours_ago = DateTime.add(DateTime.utc_now(), -9, :hour)
    Repo.update_all(McpToken, set: [inserted_at: nine_hours_ago, updated_at: nine_hours_ago])

    assert {:ok, %{"facts" => _}} = call_tool(long_lived, "ontology.search", %{"q" => "triage"})
  end

  @tag spec: [
         "ontic.tools.bearer_required",
         "ontic.access.req.credentials_stay_on_their_endpoint"
       ]
  test "missing header and the owner's signed-in cookie are refused on the agent endpoint" do
    bare = post_mcp(build_conn(), nil, rpc("tools/call", %{"name" => "status.agents"}))
    assert bare.status == 401
    refute bare.resp_body =~ "triage-pm"
    assert %{status: 401, halted: true} = OnticWeb.Agent.SessionBearer.call(build_conn(), [])

    cookie = signed_in_cookie()
    assert Enum.any?(get_req_header(cookie, "cookie"), &(&1 =~ "_ontic_key="))

    conn = post_mcp(cookie, nil, rpc("tools/call", %{"name" => "status.waiting"}))
    assert conn.status == 401
  end

  @tag spec: "ontic.access.req.credentials_stay_on_their_endpoint"
  test "a session bearer does not open a page on the browser endpoint", %{bearer: b} do
    # A GET / as the browser pipeline's sign-in plugs see it; A3b mounts the
    # route itself.
    conn =
      build_conn(:get, "/")
      |> put_req_header("authorization", "Bearer " <> b)
      |> Map.replace!(:secret_key_base, OnticWeb.Endpoint.config(:secret_key_base))
      |> init_test_session(%{})
      |> OnticWeb.UserAuth.fetch_current_scope_for_user([])
      |> OnticWeb.UserAuth.require_authenticated_user([])

    assert conn.halted
    assert redirected_to(conn) == "/login"
  end

  @tag spec: "ontic.tools.tokens_stored_hashed"
  test "issue returns the token once; mcp_tokens keeps a hash and no log line holds it",
       %{seeded: seeded} do
    session = session!(seeded.pm)

    {token, log} =
      with_log([level: :debug], fn ->
        {:ok, token} = Tokens.issue(session.id)
        {:ok, _} = call_tool(token, "status.agents")
        token
      end)

    [row] = Repo.all(from t in McpToken, where: t.session_id == ^session.id)
    assert row.token_hash == McpToken.hash(token)
    refute row.token_hash == token
    refute inspect(Map.from_struct(row), limit: :infinity) =~ token
    refute log =~ token
  end

  @tag spec: "ontic.tools.list_is_the_grant"
  test "tools/list matches the grant, and an ungranted or unknown tool is a JSON-RPC error",
       %{seeded: seeded} do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "narrow",
        name: "Narrow",
        kind: :chat,
        project_id: seeded.triage.id,
        tools: ["ontology.search", "ontology.get", "status.waiting"],
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    b = agent |> session!() |> bearer!()

    # What it was granted, and what every agent has.
    assert Enum.sort(tool_names(b)) ==
             Enum.sort(
               ~w(look.tokens ontology.get ontology.search recall remember status.waiting
                  swarm.finish swarm.post swarm.read swarm.start swarm.stop) ++
                 Ontic.Tools.starts()
             )

    log = Ontic.TestTmp.dir!("ungranted-bw") |> Path.join("bw.log")
    put_env(Ontic.Bw.CLI, env: [{"PATH", fake_bin()}, {"FAKE_BW_LOG", log}])
    versions = count("agent_versions")
    changes = count("changes")

    for {name, args} <- [
          {"agents.update", %{"agent" => "triage-pm", "permission" => "run_free"}},
          {"bw.list", %{"board" => "/tmp"}},
          {"outbox.send", %{}}
        ] do
      assert {:rpc_error, %{"message" => message}} = call_tool(b, name, args)
      assert message =~ name
    end

    assert count("agent_versions") == versions
    assert count("changes") == changes
    refute File.exists?(log)
  end

  describe "wire names" do
    @tag spec: [
           "ontic.tools.wire_names",
           "ontic.tools.scn.wire_names_listed",
           "ontic.tools.same_tools_every_harness"
         ]
    test "every listed name is one Antigravity accepts, and no description names a tool with a dot",
         %{seeded: seeded} do
      root = Ontic.TestTmp.dir!("mcp-wire-names")
      codex_dir = Path.join(root, "codex-profiles")
      File.mkdir_p!(codex_dir)

      File.write!(
        Path.join(codex_dir, "config.json"),
        Jason.encode!(%{"profiles" => %{"work" => %{"config_dir" => Path.join(root, "codex")}}})
      )

      Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)
      {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:codex, "work"}, :work)

      # The tools for events are listed once there is a service.
      Ontic.EventsStub.install!(fn _wanted, _cursor -> {:error, "not read here"} end)
      dotted = Enum.map(Ontic.Tools.all(), & &1.name)

      {:ok, %{agent: agent}} =
        Agents.create(:owner, %{
          slug: "everything",
          name: "Everything",
          kind: :chat,
          project_id: seeded.triage.id,
          tools: dotted,
          harness: :claude,
          model: "opus",
          profile: "work",
          permission: :ask
        })

      %{"result" => %{"tools" => tools}} =
        agent
        |> session!(%{harness: :antigravity})
        |> bearer!()
        |> mcp("tools/list")
        |> json_response(200)

      all = Ontic.Tools.list(Agents.current_version(agent))
      # Who leads a watched project has this one, and nobody by a grant (ontic.tools.triage).
      assert length(all) == length(dotted -- ["triage.answer"])
      assert tools == Enum.reject(all, &(&1["name"] == "workers_propose"))
      refute Enum.any?(tools, &(&1["name"] == "workers_propose"))
      assert "ontology_search" in Enum.map(tools, & &1["name"])

      for tool <- all do
        assert tool["name"] =~ ~r/^[a-zA-Z0-9_-]{1,64}$/
        assert String.length("mcp_ontic_" <> tool["name"]) <= 64
        text = Jason.encode!(Map.take(tool, ["description", "inputSchema"]))

        for name <- dotted do
          refute text =~ ~r/(?<![\w.])#{Regex.escape(name)}(?!\w)/,
                 "#{tool["name"]} names #{name} with a dot"
        end
      end
    end

    @tag spec: ["ontic.tools.wire_names", "ontic.tools.scn.wire_and_dotted_calls"]
    test "a call by the wire name reaches the dotted tool, and the dotted name still runs it",
         %{bearer: pm} do
      assert {:ok, %{"nodes" => [_ | _]} = by_wire} =
               call_tool(pm, "ontology_search", %{"q" => "triage"})

      assert {:ok, ^by_wire} = call_tool(pm, "ontology.search", %{"q" => "triage"})

      assert {:tool_error, refused} =
               call_tool(pm, "ontology_assert", %{
                 "subject_kind" => "person",
                 "subject_name" => "Rita Okafor",
                 "predicate" => "relates_to",
                 "object_kind" => "spaceship",
                 "object_name" => "Apollo"
               })

      assert refused =~ "spaceship is not a kind. Propose it with ontology_propose_kind."

      assert {:rpc_error, %{"message" => message}} = call_tool(pm, "agents_update", %{})
      assert message =~ "agents_update"
    end
  end

  @tag spec: ["ontic.tools.look_grant", "ontic.look.req.tool_grant"]
  test "the chief lists look.set_tokens, the PM does not, and look.propose is refused",
       %{seeded: seeded, bearer: pm} do
    chief = seeded.chief |> session!() |> bearer!()

    assert "look.set_tokens" in tool_names(chief)
    refute "look.set_tokens" in tool_names(pm)
    assert "look.tokens" in tool_names(pm)
    refute "look.propose" in tool_names(chief)
    refute "look.propose" in tool_names(pm)

    versions = count("look_versions")
    items = count("pending_items")

    assert {:rpc_error, %{"message" => message}} =
             call_tool(pm, "look.propose", %{
               "changes" => [%{"token" => "accent", "light" => "oklch(0.62 0.17 45)"}]
             })

    assert message =~ "look.propose"
    assert count("look_versions") == versions
    assert count("pending_items") == items
  end

  # A conn carrying the session cookie a real sign-in set.
  defp signed_in_cookie do
    Ontic.AccountsFixtures.owner_fixture()

    build_conn()
    |> post(~p"/login",
      user: %{
        email: Ontic.AccountsFixtures.owner_email(),
        password: Ontic.AccountsFixtures.owner_password()
      }
    )
    |> recycle()
  end

  defp rpc(method, params),
    do: %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

  defp fake_bin, do: Path.expand("../../support/bin", __DIR__) <> ":/usr/bin:/bin"

  defp poller_fact! do
    triage = Ontic.Projects.get_by_slug("triage", as: :owner)

    Ontic.Ontology.assert(:owner, %{
      subject_id: triage.node_id,
      predicate: "note",
      value: "The Salesforce poller runs every 5 minutes",
      project_id: triage.id
    })
  end
end
