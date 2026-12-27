defmodule OnticWeb.RemoteUsageTest do
  # A linked machine's thread shows that machine's numbers for the login it
  # runs on. This machine has the same profile name with other numbers.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias OnticWeb.ThreadLive.{RemoteUsage, Thread}

  @spec_id "ontic.web.threads.req.remote_thread_usage"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    %{s: ToolsHelpers.seed!()}
  end

  # What this machine's agent-usage says.
  defp here!(rows) do
    file = Path.join(Ontic.TestTmp.dir!("agent-usage"), "out.json")
    File.write!(file, Jason.encode!(rows))
    bin = Path.expand("../../support/bin/agent-usage", __DIR__)
    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", file}])
  end

  defp row(harness, profile, used) do
    %{
      "tool" => harness,
      "profile" => profile,
      "window" => "7d",
      "limit" => "default",
      "state" => "ok",
      "used_percent" => used,
      "elapsed_percent" => 50,
      "ends_at" => DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601(),
      "detail" => ""
    }
  end

  defp usage(profile, used) do
    %{
      "harness" => "claude",
      "profile" => profile,
      "domain" => "work",
      "account" => "owner@example.com",
      "windows" => [%{"window" => "7d", "limit" => "default", "state" => "ok", "used" => used}],
      "extra" => []
    }
  end

  defp open!(conn) do
    test = self()

    page = %{
      "thread" => %{
        "slug" => "triage-pm",
        "kind" => "chat",
        "name" => "Triage PM",
        "harness" => "claude",
        "profile" => "default",
        "domain" => "work"
      },
      "entries" => [],
      "status" => "idle"
    }

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      {owner, ref} = conn.private.req_private.ontic_thread
      send(test, {:stream, owner, ref})
      send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

      receive do
        :close_stream -> Plug.Conn.send_resp(conn, 200, "")
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    assert_receive {:stream, owner, ref}
    render_async(view)

    emit = fn event, data ->
      send(owner, {:remote_thread, ref, {:data, sse(event, data)}})
      # The strip's own update follows the page's.
      render(view)
    end

    {view, emit}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  @tag spec: @spec_id
  test "the ring and the panel show the linked machine's login, never this machine's", %{
    conn: conn
  } do
    here!([row("claude", "default", 91), row("claude", "home", 77)])
    {view, emit} = open!(conn)

    # An older machine sends nothing: no ring at all, on either width.
    refute has_element?(view, "[id^=toolbar-ring-]")
    refute has_element?(view, "[id^=more-ring-]")
    view |> element("#thread-info") |> render_click()
    refute has_element?(view, "#usage-rings")

    emit.("usage", usage("default", 12))
    assert has_element?(view, "#usage-rings [aria-label*='owner@example.com, on annex, 7d 12%']")
    refute has_element?(view, "[id^=more-ring-]")

    assert [_one] =
             view
             |> render()
             |> LazyHTML.from_document()
             |> LazyHTML.query("[id^=toolbar-ring-]")
             |> Enum.to_list()

    view |> element("[id^=toolbar-ring-]") |> render_click()
    assert has_element?(view, "#inspector-title", "Usage")
    assert has_element?(view, "#thread-inspector", "owner@example.com")
    assert has_element?(view, "#thread-inspector", "7d 12%")
    refute has_element?(view, "#thread-inspector", "91%")
    refute has_element?(view, "#inspector-usage-link")

    # The thread moves to another login there: the old numbers go at once.
    emit.("thread", %{"harness" => "claude", "profile" => "other", "domain" => "work"})
    refute has_element?(view, "[id^=toolbar-ring-]")

    # Back on this machine's own thread, its own numbers are back.
    render_patch(view, "/chat/triage-pm")
    render_async(view)
    assert has_element?(view, "[id^=toolbar-ring-][aria-label*='7d 91%']")
  end

  @tag spec: "ontic.web.threads.req.linked_header"
  test "the message field warns by the linked login's limit, with no switch from here", %{
    conn: conn
  } do
    here!([row("claude", "default", 5)])
    {view, emit} = open!(conn)
    emit.("usage", usage("default", 12))
    refute has_element?(view, "#composer-quota")

    emit.("usage", usage("default", 97))
    assert has_element?(view, "#composer-quota[aria-label*='7d limit 97% used']")
    assert has_element?(view, "#composer-quota-sheet #composer-quota-7d")
    refute has_element?(view, "#composer-quota-switch")
    refute has_element?(view, "#composer-quota-usage")
  end

  @tag spec: @spec_id
  test "a login goes only to a machine that may see it, with no words of a failed read" do
    failed = %{row("claude", "broken", nil) | "state" => "error", "window" => "-"}
    here!([row("claude", "default", 40), Map.put(failed, "detail", "token abc refused")])
    thread = fn profile -> %Thread{runs: %{harness: :claude, profile: profile}} end

    %{"domain" => domain} = json = RemoteUsage.json(thread.("default"), [:work, :personal])
    assert %{"profile" => "default", "windows" => [%{used: 40, window: "7d"}]} = json

    assert Map.keys(json) |> Enum.sort() ==
             ~w(account domain extra fetched_at harness key profile windows)

    if domain, do: assert(RemoteUsage.json(thread.("default"), [domain]))
    refute RemoteUsage.json(thread.("default"), [:work, :personal] -- [domain || :personal])
    refute RemoteUsage.json(thread.("default"), [])
    broken = RemoteUsage.json(thread.("broken"), [:work, :personal])
    refute Map.has_key?(broken, "windows")
    refute Jason.encode!(broken) =~ "token"
    refute RemoteUsage.json(thread.("missing"), [:work, :personal])
  end
end
