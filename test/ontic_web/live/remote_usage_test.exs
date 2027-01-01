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
      if conn.request_path =~ ~r{/stream\z} do
        {owner, ref} = conn.private.req_private.ontic_thread
        send(test, {:stream, owner, ref})
        send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

        receive do
          :close_stream -> Plug.Conn.send_resp(conn, 200, "")
        end
      else
        Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    assert_receive {:stream, owner, ref}
    render_async(view)

    emit = fn event, data ->
      told = if event == :closed, do: {:closed, {:status, data}}, else: {:data, sse(event, data)}
      send(owner, {:remote_thread, ref, told})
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
    assert has_element?(view, "#inspector-usage-link[href^='/usage?tab=spend']")

    # The thread moves to another login there: the old numbers go at once.
    emit.("thread", %{"harness" => "claude", "profile" => "other", "domain" => "work"})
    refute has_element?(view, "[id^=toolbar-ring-]")

    # Back on this machine's own thread, its own numbers are back.
    render_patch(view, "/chat/triage-pm")
    render_async(view)
    assert has_element?(view, "[id^=toolbar-ring-][aria-label*='7d 91%']")
  end

  # What the linked machine's snapshot names.
  defp logins!(logins) do
    Ontic.Fleet.Store.update("annex", &put_in(&1, [:snapshot, "logins"], logins))
  end

  defp rings(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("#toolbar-rings [id^=toolbar-ring-]")
    |> LazyHTML.attribute("title")
  end

  @tag spec: ["ontic.web.shell.req.ring_machine", @spec_id]
  test "a linked thread's page draws all its machine's logins, its own first, under that machine's name",
       %{conn: conn} do
    here!([row("claude", "default", 91)])
    {view, emit} = open!(conn)
    assert has_element?(view, "#toolbar-machine[data-machine-cap=annex]", "annex")
    refute has_element?(view, "#toolbar-machine", "login")

    logins!([usage("other", 40), usage("default", 12)])
    emit.("usage", usage("default", 13))
    assert has_element?(view, "#toolbar-machine[title='annex, 2 logins']", "2 logins")
    assert [own, other] = rings(view)
    assert own =~ "13%"
    assert other =~ "40%"
    assert has_element?(view, "#toolbar-rings [aria-current=true][title*='13%']")

    # Another login's ring opens it in the panel. The phone's one ring stays the thread's.
    view |> element("#toolbar-rings [title*='40%']") |> render_click()
    assert has_element?(view, "#thread-inspector section[aria-current=true]", "7d 40%")
    # The linked thread's own login leads there too.
    assert has_element?(view, "section[aria-labelledby=usage-own-title]", "7d 13%")
    assert has_element?(view, "section[aria-labelledby=usage-others-title]", "7d 40%")
    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#usage-rings [aria-label*='13%']")

    render_patch(view, "/chat/triage-pm")
    render_async(view)
    assert has_element?(view, "#toolbar-machine[title='#{Ontic.Instances.name()}, 1 login']")
    assert [mine] = rings(view)
    assert mine =~ "91%"
  end

  @tag spec: @spec_id
  test "the logins of a program without any numbers are left out, as on that machine", %{
    conn: conn
  } do
    bare = &(usage(&1, 0) |> Map.drop(["windows"]) |> Map.put("harness", &2))
    {view, emit} = open!(conn)
    logins!([usage("default", 12), bare.("other", "claude"), bare.("spare", "codex")])
    emit.("usage", usage("default", 13))
    view |> element("#toolbar-rings [title*='13%']") |> render_click()
    others = "section[aria-labelledby=usage-others-title]"
    assert has_element?(view, "#{others} h4", "other")
    refute has_element?(view, "#{others} h4", "spare")
  end

  @tag spec: @spec_id
  test "a thread that the linked machine did not list opens beside its logins", %{conn: conn} do
    {_view, _emit} = open!(conn)
    logins!([usage("default", 12)])
    {:ok, view, _html} = live(conn, "/instances/annex/chat/a-helper")
    assert has_element?(view, "#thread-header")
  end

  @tag spec: "ontic.web.shell.req.ring_machine"
  test "a picked machine puts its logins in the toolbar, and with no linked machine there is no cap",
       %{conn: conn} do
    here!([row("claude", "default", 91)])
    {:ok, alone, _html} = live(conn, "/projects")
    render_async(alone)
    assert [_mine] = rings(alone)
    refute has_element?(alone, "#toolbar-machine")

    FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "logins", [usage("default", 12)]))
    {:ok, view, _html} = live(conn, "/projects")
    render_async(view)
    assert has_element?(view, "#toolbar-machine", Ontic.Instances.name())
    view |> element("#rail-machines-pick-annex") |> render_click()
    assert has_element?(view, "#toolbar-machine", "annex")
    assert [theirs] = rings(view)
    assert theirs =~ "on annex, 7d 12%"

    assert has_element?(view, "#toolbar-rings a[href='/instances?tab=machines&item=annex']")
    view |> element("#rail-machines-pick-annex") |> render_click()
    assert [mine] = rings(view)
    assert mine =~ "91%"
  end

  @tag spec: "ontic.web.shell.req.ring_machine"
  test "a linked machine's login with no mark counts as work", %{conn: conn} do
    here!([])
    unmarked = Map.put(usage("default", 12), "domain", nil)
    personal = Map.put(usage("home", 40), "domain", "personal")
    FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "logins", [unmarked, personal]))
    {:ok, view, _html} = live(conn, "/projects")
    render_async(view)
    view |> element("#rail-machines-pick-annex") |> render_click()
    assert length(rings(view)) == 2

    OnticWeb.DomainFocus.set(:work)
    render(view)
    assert [work] = rings(view)
    assert work =~ "12%"

    OnticWeb.DomainFocus.set(:personal)
    render(view)
    assert [personal] = rings(view)
    assert personal =~ "40%"
  end

  @tag spec: "ontic.web.shell.req.ring_machine"
  test "a picked machine's ring on a page with no Inspector opens that machine", %{conn: conn} do
    here!([row("claude", "default", 91)])
    FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "logins", [usage("default", 12)]))

    for path <- ["/prs", "/chat/triage-pm"] do
      {:ok, view, _html} = live(conn, path)
      render_async(view)
      view |> element("#rail-machines-pick-annex") |> render_click()
      refute has_element?(view, "#toolbar-rings [phx-click]")
      view |> element("#toolbar-rings [id^=toolbar-ring-]") |> render_click()
      assert_redirect(view, "/instances?tab=machines&item=annex")
    end
  end

  @tag spec: "ontic.web.shell.req.ring_machine"
  test "an open linked thread whose machine names no logins shows the one it sends", %{conn: conn} do
    here!([row("claude", "default", 91)])
    {view, emit} = open!(conn)
    assert rings(view) == []
    # With no ring to tap, the icon opens the thread's Inspector and not this machine's page.
    refute has_element?(view, "#toolbar-usage[href]")
    view |> element("#toolbar-usage") |> render_click()
    assert has_element?(view, "#thread-inspector")

    emit.("usage", usage("default", 13))
    assert [own] = rings(view)
    assert own =~ "on annex, 7d 13%"
    assert has_element?(view, "#toolbar-machine", "1 login")
    refute has_element?(view, "#toolbar-usage")
  end

  @tag spec: ["ontic.web.shell.req.ring_machine", "ontic.web.threads.req.linked_first_line"]
  test "when access ends the thread's page holds no login of that machine", %{conn: conn} do
    here!([row("claude", "default", 91)])

    {view, emit} = open!(conn)
    logins!([usage("default", 12)])
    emit.("usage", usage("default", 13))
    assert [_own] = rings(view)
    render_click(view, "inspect_tab", %{"tab" => "usage"})
    assert view |> element("#thread-inspector") |> render() =~ "13%"

    emit.(:closed, 403)
    assert rings(view) == []
    refute has_element?(view, "#toolbar-usage")
    refute has_element?(view, "#thread-inspector")

    # The next word of that machine's logins brings none back.
    OnticWeb.Rail.refresh_fleet(view.pid)
    Ontic.Fleet.Store.update("annex", & &1)
    render_async(view)
    assert rings(view) == []
    render_click(view, "inspect_tab", %{"tab" => "usage"})
    refute view |> element("#thread-inspector") |> render() =~ "%"
  end

  @tag spec: "ontic.web.shell.req.ring_machine"
  test "the open thread's machine and the picked one never undo each other", %{conn: conn} do
    here!([row("claude", "default", 91)])
    depot = Map.put(FleetStub.snapshot(), "logins", [usage("default", 55)])
    {view, emit} = open!(conn)
    FleetStub.peer!("depot", %{status: :online, snapshot: depot})
    logins!([usage("default", 12)])
    OnticWeb.Rail.refresh_fleet(view.pid)
    view |> element("#rail-machines-pick-depot") |> render_click()
    emit.("usage", usage("default", 13))
    assert has_element?(view, "#toolbar-machine[data-machine-cap=annex]")
    assert [own] = rings(view)
    assert own =~ "13%"

    # The pick stands in a thread of this machine too, and the rings follow it.
    render_patch(view, "/chat/triage-pm")
    render_async(view)
    assert has_element?(view, "#rail-machines-pick-depot[aria-pressed=true]")
    assert has_element?(view, "#toolbar-machine[data-machine-cap=depot]")
    assert [theirs] = rings(view)
    assert theirs =~ "on depot, 7d 55%"

    # The picked machine leaves: the pick ends, and this machine's rings are back.
    Ontic.Fleet.Store.update("depot", &%{&1 | status: :offline})
    OnticWeb.Rail.refresh_fleet(view.pid)
    render(view)
    assert has_element?(view, "#toolbar-machine[data-machine-cap='#{Ontic.Instances.name()}']")
    assert [mine] = rings(view)
    assert mine =~ "91%"
  end

  @tag spec: "ontic.web.shell.req.ring_machine"
  test "a machine out of reach says when it was last heard", %{conn: conn} do
    {view, _emit} = open!(conn)
    heard = ~U[2026-11-02 20:55:00Z]
    Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline, last_seen_at: heard})
    OnticWeb.Rail.refresh_fleet(view.pid)
    render(view)
    said = Ontic.Stamp.stamp(heard)
    assert has_element?(view, "#toolbar-machine[title='annex, last heard #{said}']")
  end

  @tag spec: "ontic.web.shell.req.machine_tag"
  test "a row's machine is a pill with its exact name, however long" do
    name = "annex-with-a-very-long-machine-name.example"

    html =
      render_component(&OnticWeb.Components.Marks.instance_tag/1, name: name, variant: :pill)

    doc = LazyHTML.from_fragment(html)

    assert doc
           |> LazyHTML.query(".rounded-full.bg-well[title='#{name}'] .truncate")
           |> LazyHTML.text() == name
  end

  @tag spec: "ontic.web.shell.req.machine_tag"
  test "a row never cuts its machine's name or its time, and says who started it below them" do
    name = "annex-with-a-very-long-machine-name.example"

    row = %{
      slug: "checks",
      label: "Build checks",
      sub: "Working",
      mark: :unknown,
      presence: :working,
      say_working?: true,
      last_active_at: DateTime.utc_now(),
      by: %{name: "Juniper", path: nil, instance: nil}
    }

    for row <- [row, %{row | presence: :idle, sub: "Idle"}] do
      html =
        render_component(&OnticWeb.ShellComponents.thread_row/1,
          row: row,
          link: [navigate: "/chat/checks"],
          size: 32,
          instance: name
        )

      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query("[data-instance]") |> LazyHTML.text() =~ name
      assert Enum.empty?(LazyHTML.query(doc, "[data-instance] .truncate"))
      assert [_line] = Enum.to_list(LazyHTML.query(doc, ".flex-wrap:has(> [data-by])"))
    end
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
