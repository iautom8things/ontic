defmodule Ontic.Mcpd.ClientTest do
  # Ontic.Mcpd.Client against Req.Test stubs replaying mcpd's answers: reads
  # go out as client ontic, anything off the read list sends nothing, the
  # client token never reaches a log line or an error, and port 7425 is
  # refused before any request.
  use ExUnit.Case, async: true

  @moduletag :mcpd

  import ExUnit.CaptureLog

  alias Ontic.Mcpd.{Client, Keys}

  @golden "goldens/slack_unreads.json" |> Path.expand(__DIR__) |> File.read!() |> Jason.decode!()
  @token "mcpd-test-token-QX7"
  @opts [base_url: "http://127.0.0.1:47425", token: @token]

  setup do
    dir = Ontic.TestTmp.dir!("mcpd-client")
    key = Ecto.UUID.generate()
    opts = Keyword.put(@opts, :dir, dir)
    File.write!(Keys.key_path(opts), key)
    {:ok, auth} = Keys.beam_auth(opts)
    %{opts: opts, auth: auth, key: key}
  end

  # A stub that answers initialize, notifications/initialized and
  # tools/call the way mcpd does, and tells the test each request it saw.
  defp stub_mcpd(tools_call_status \\ 200) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      send(test, {:mcpd, request["method"], conn.request_path, Map.new(conn.req_headers)})

      case request["method"] do
        "initialize" ->
          conn
          |> Plug.Conn.put_resp_header("mcp-session-id", "mcpd-session-1")
          |> Req.Test.json(%{
            "jsonrpc" => "2.0",
            "id" => request["id"],
            "result" => %{"protocolVersion" => "2025-11-25", "capabilities" => %{"tools" => %{}}}
          })

        "notifications/initialized" ->
          Plug.Conn.send_resp(conn, 202, "")

        "tools/call" when tools_call_status == 200 ->
          message = put_in(@golden["response"]["message"], ["id"], request["id"])

          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.send_resp(200, "event: message\ndata: #{Jason.encode!(message)}\n\n")

        "tools/call" ->
          Plug.Conn.send_resp(conn, tools_call_status, "mcpd fell over")
      end
    end)
  end

  @tag spec: "ontic.tools.mcpd_client_reads_only"
  @tag spec: "ontic.outbox.goldens_pinned"
  test "a read tool goes out as client ontic and returns the golden's content", %{
    opts: opts,
    auth: auth
  } do
    stub_mcpd()

    assert {:ok, %{"content" => content, "isError" => false}} =
             Client.call("slack_unreads", %{}, opts)

    assert content == @golden["response"]["message"]["result"]["content"]

    assert_received {:mcpd, "tools/call", "/mcp/slack", headers}

    for method <- ["initialize", "notifications/initialized"] do
      assert_received {:mcpd, ^method, "/mcp/slack", %{"x-mcpd-ontic-auth" => ^auth}}
    end

    assert headers["x-mcpd-ontic-auth"] == auth
    refute Map.has_key?(headers, "x-mcpd-client-pid")
    assert headers["x-mcpd-client"] == "ontic"
    assert headers["x-mcpd-token"] == @token
    assert headers["mcp-session-id"] == "mcpd-session-1"
    refute_received {:mcpd, "tools/call", _path, _headers}

    assert {:error, refused} = Client.call("slack_post_message", %{"text" => "hi"}, opts)
    assert refused =~ "slack_post_message"
    refute_received {:mcpd, _method, _path, _headers}
  end

  @tag spec: "ontic.domains.req.jira_work_only"
  test "a Jira read names the ontic-work profile on every request, a Slack read none", %{
    opts: opts
  } do
    stub_mcpd()
    steps = ["initialize", "notifications/initialized", "tools/call"]

    assert {:ok, _} = Client.call("jira_search", %{"jql" => "project = TRI"}, opts)

    for method <- steps do
      assert_received {:mcpd, ^method, "/mcp/jira", %{"x-mcpd-profile" => "ontic-work"}}
    end

    assert {:ok, _} = Client.call("slack_unreads", %{}, opts)

    for method <- steps do
      assert_received {:mcpd, ^method, "/mcp/slack", headers}
      refute Map.has_key?(headers, "x-mcpd-profile")
    end
  end

  @tag spec: "ontic.tools.mcpd_token_never_logged"
  test "a failed call keeps the token out of the error and every log line", %{
    opts: opts,
    auth: auth,
    key: key
  } do
    stub_mcpd(500)

    {result, log} =
      with_log([level: :debug], fn -> Client.call("slack_unreads", %{}, opts) end)

    assert {:error, message} = result
    assert message =~ "500"
    assert_received {:mcpd, "tools/call", _path, %{"x-mcpd-token" => @token}}

    for credential <- [@token, auth, key] do
      refute message =~ credential
      refute log =~ credential
    end
  end

  @tag spec: "ontic.events.mcpd"
  test "an event read tells what the service refused from a refused bearer", %{opts: opts} do
    answers = fn status, body ->
      Req.Test.stub(Ontic.Req, fn conn ->
        assert {conn.method, conn.request_path} == {"POST", "/ontic/events/read"}
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
      end)

      Client.events_read(%{"mount" => "sentry"}, opts)
    end

    assert answers.(200, %{"items" => []}) == {:ok, %{"items" => []}}
    refusal = &%{"error" => "Not now.", "refusal" => &1, "retry_after_s" => &2}
    assert answers.(429, refusal.("rate_limited", 40)) == {:error, {:wait, 40, "Not now."}}

    assert answers.(401, refusal.("auth_failed", nil)) ==
             {:error, {:refused, "auth_failed", "Not now."}}

    assert answers.(503, refusal.("needs_sign_in", nil)) ==
             {:error, {:refused, "needs_sign_in", "Not now."}}

    assert {:error, {:failing, words}} = answers.(403, "forbidden")
    assert words =~ "refused Ontic's bearer"

    Req.Test.stub(Ontic.Req, fn conn ->
      assert {conn.method, conn.request_path} == {"GET", "/ontic/events/probe"}
      Req.Test.json(conn, %{"mounts" => []})
    end)

    assert Client.events_probe(opts) == {:ok, %{"mounts" => []}}

    Req.Test.stub(Ontic.Req, &Req.Test.json(&1, %{"asked" => &1.query_string}))
    assert Client.events_probe([mount: "slack"] ++ opts) == {:ok, %{"asked" => "mount=slack"}}
  end

  @tag spec: "ontic.tools.mcpd_never_live_in_tests"
  @tag spec: "ontic.outbox.goldens_pinned"
  test "a base URL on 7425 is refused before any request" do
    stub_mcpd()

    assert {:error, message} =
             Client.call("slack_unreads", %{}, base_url: "http://127.0.0.1:7425", token: @token)

    assert message =~ "7425"

    assert {:error, _} =
             Ontic.Mcpd.HTTP.call_tool("slack", "slack_unreads", %{},
               base_url: "http://localhost:7425",
               token: @token
             )

    refute_received {:mcpd, _method, _path, _headers}
  end
end
