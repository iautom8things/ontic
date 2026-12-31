defmodule OnticWeb.LinkedRowsTest do
  # The sidebar's actions on another machine's thread: the menu it opens, the row that
  # moves at once, and what it says when that machine refuses.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.{FleetStub, ToolsHelpers}

  @id "0193a0a0-0000-7000-8000-00000000a001"
  @row "peer-thread-annex--" <> @id

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.seed!()
    FleetStub.use_stub!()
    :ok
  end

  defp annex!(answer, opts \\ []) do
    test = self()

    agent = %{
      "key" => "thread:" <> @id,
      "slug" => @id,
      "name" => "Fix the tunnel",
      "presence" => "idle",
      "harness" => "claude",
      "open" => true,
      "pinned" => false,
      "unread_reply" => false,
      "finished_at" => ago(60),
      "last_active_at" => ago(60),
      "domain" => "work"
    }

    snapshot = %{
      "waiting" => [],
      "workers" => [],
      "projects" => [],
      "agents" =>
        for(change <- opts[:agents] || [opts[:agent] || %{}], do: Map.merge(agent, change)),
      "capabilities" => %{"row_acts" => opts[:acts] != false, "thread_tree" => true}
    }

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:asked, conn.request_path, body})

      case answer do
        :hold ->
          receive do: (:go -> Req.Test.json(conn, %{"record" => %{}}))

        {status, body} ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
      end
    end)
  end

  defp ago(minutes),
    do: DateTime.utc_now() |> DateTime.add(-minutes, :minute) |> DateTime.to_iso8601()

  @done {200, %{"record" => %{}, "outcome" => "done"}}

  defp open!(conn) do
    {:ok, view, _html} = live(conn, "/projects")
    view
  end

  defp menu(view) do
    view
    |> with_target("#rail")
    |> render_hook("ctx_open", %{"row" => @row, "x" => 120, "y" => 200})

    view
  end

  defp pick(view, id) do
    view |> menu() |> element("#rail-ctx-" <> id) |> render_click()
    render_async(view)
  end

  # A page reads the fleet again a moment after it changed.
  defp soon(fun), do: eventually(fun, 2_000)

  defp agent, do: Enum.find(Remote.agents(), &(&1.slug == @id))

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "its menu offers what a thread here offers, and each act goes to its machine", %{
    conn: conn
  } do
    annex!(@done)
    view = conn |> open!() |> menu()

    for id <-
          ~w(copy-id copy-link rename pin unread settle hour tomorrow monday snooze-at archive),
        do: assert(has_element?(view, "#rail-ctx-" <> id), id)

    for id <- ~w(suggest-name move group), do: assert(has_element?(view, "#rail-ctx-" <> id), id)

    # No project, no session and no agent of its own, so nothing for those.
    for id <- ~w(new handoff edit-agent read why),
        do: refute(has_element?(view, "#rail-ctx-" <> id), id)

    pick(view, "pin")
    assert_received {:asked, "/peer/v1/operator/rows/" <> _, _}
    assert agent().pinned
    assert soon(fn -> has_element?(menu(view), "#rail-ctx-unpin") end)

    pick(view, "unread")
    assert agent().unread_reply?
    assert soon(fn -> has_element?(menu(view), "#rail-ctx-read") end)
    pick(view, "read")
    refute agent().unread_reply?

    view |> menu() |> element("#rail-ctx-rename") |> render_click()
    view |> form("#rail-ctx-rename-form", %{"title" => "Tunnel is back"}) |> render_submit()
    render_async(view)
    assert agent().name == "Tunnel is back"
    assert soon(fn -> has_element?(view, "#" <> @row, "Tunnel is back") end)

    pick(view, "settle")
    path = "/peer/v1/operator/threads/#{@id}/act/settle"
    assert_received {:asked, ^path, _}
    assert soon(fn -> not has_element?(view, "#" <> @row) end)
    assert has_element?(view, "#toast-info", "Settled “Tunnel is back”.")
    view |> element("#toast-info-undo") |> render_click()
    undone = "/peer/v1/operator/threads/#{@id}/act/unsettle"
    assert_receive {:asked, ^undone, _}
  end

  @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.web.shell.req.context_menus"]
  test "it moves to a project of its machine, gets a name and hands off there", %{conn: conn} do
    projects = [%{"id" => "p1", "name" => "Cedar", "domain" => "work"}]
    was = %{"title" => "Fix the tunnel", "title_source" => "first_message"}

    answer = %{
      "projects" => projects,
      "current" => nil,
      "record" => %{"title" => "Tunnel to the annex"},
      "was" => was,
      "outcome" => "fresh"
    }

    annex!({200, answer},
      agent: %{"session_id" => "s1", "project_slug" => "cedar", "project_name" => "Cedar"}
    )

    view = open!(conn)
    pick(view, "move")
    assert has_element?(view, "#rail-ctx-project-none[aria-checked=true]")
    view |> element("#rail-ctx-project-p1", "Cedar") |> render_click()
    path = "/peer/v1/operator/threads/#{@id}/act/"
    attach = path <> "attach_project"
    assert_receive {:asked, ^attach, body}
    assert %{"id" => "p1"} = Jason.decode!(body)
    render_async(view)
    refute has_element?(view, "#rail-ctx-menu")
    assert has_element?(view, "#toast-info", "Moved “Fix the tunnel” to Cedar.")

    pick(view, "handoff")
    fresh = path <> "fresh"
    assert_received {:asked, ^fresh, _}
    assert has_element?(view, "#toast-info", "Fresh session ready.")

    pick(view, "suggest-name")
    assert soon(fn -> has_element?(view, "#toast-info", "Named it “Tunnel to the annex”.") end)
    assert agent().name == "Tunnel to the annex"
    view |> element("#toast-info-undo") |> render_click()
    back = path <> "restore_name"
    assert_receive {:asked, ^back, body}, 2_000
    assert %{"title" => "Fix the tunnel", "source" => "first_message"} = Jason.decode!(body)
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "no project can be picked before its machine has answered", %{conn: conn} do
    annex!(:hold)
    view = conn |> open!() |> menu()
    view |> element("#rail-ctx-move") |> render_click()
    assert_receive {:asked, "/peer/v1/operator/threads/" <> _, _}
    assert has_element?(view, "#rail-ctx-projects-wait", "Asking annex")
    refute has_element?(view, "#rail-ctx-project-none")
  end

  @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.web.shell.req.context_menus"]
  test "groups are this machine's own, and an older Ontic there says so for a move", %{
    conn: conn
  } do
    annex!({404, %{}})
    view = open!(conn)
    pick(view, "move")
    assert has_element?(view, "#rail-ctx-refusal", "annex runs an older Ontic")
    refute has_element?(view, "#rail-ctx-project-none")

    target = {:peer, "annex", "thread:" <> @id}
    {:ok, group} = Ontic.ThreadGroups.create("Tunnels", [])
    view |> menu() |> element("#rail-ctx-group") |> render_click()
    view |> element("#rail-ctx-group-" <> group.id) |> render_click()
    assert Ontic.ThreadGroups.group_of(target) == group.id

    # Also while it is away.
    Store.update("annex", &%{&1 | status: :offline})
    view = conn |> open!() |> menu()
    assert has_element?(view, "#rail-ctx-group", "Change group")
    view |> element("#rail-ctx-group") |> render_click()
    view |> element("#rail-ctx-group-leave") |> render_click()
    assert Ontic.ThreadGroups.group_of(target) == nil
  end

  @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.web.threads.req.linked_agent"]
  test "Edit agent opens an agent's own chat there with its sheet", %{conn: conn} do
    annex!(@done, agent: %{"key" => "chat:0193a0a0-0000-7000-8000-00000000a002"})
    path = "/instances/annex/chat/#{@id}"
    view = conn |> open!() |> menu()
    assert has_element?(view, "#rail-ctx-edit-agent[href='#{path}?edit=agent']")
    {:ok, view, _html} = live(conn, path <> "?edit=agent")
    assert has_element?(view, "#linked-agent")
    # The address has lost it, so a reload does not open it again.
    send(view.pid, :edit_agent_closed)
    refute has_element?(view, "#linked-agent")
  end

  @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.agents.linked_pages"]
  test "New thread with an agent opens one there", %{
    conn: conn
  } do
    chat = %{"key" => "chat:0193a0a0-0000-7000-8000-00000000a002", "slug" => "tide-keeper"}
    chat = Map.merge(chat, %{"name" => "Tide keeper", "lead" => false})
    annex!({200, %{"slug" => @id}}, agent: chat)
    view = open!(conn)

    view
    |> with_target("#rail")
    |> render_hook("ctx_open", %{"row" => "peer-thread-annex--tide-keeper", "x" => 1, "y" => 1})

    view |> element("#rail-ctx-new", "New thread with Tide keeper") |> render_click()
    assert_receive {:asked, "/peer/v1/operator/agents/tide-keeper/threads", _body}, 5_000
    assert_redirect(view, "/instances/annex/chat/" <> @id, 5_000)
  end

  @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.web.shell.req.thread_pins"]
  test "a worker there is pinned from here, and an Undo keeps its place" do
    worker = %{"key" => "worker:bw-far", "slug" => "bw-far", "name" => "Nightly import"}
    row = fn -> Enum.find(Remote.agents(), &(&1.slug == "bw-far")) end
    pin = "/peer/v1/operator/rows/bw-far/pin"

    annex!(@done, agent: worker)
    assert %{pinned: false, pins?: false} = row.()
    assert {:info, toast} = OnticWeb.LinkedRows.run("annex", "bw-far", "pin")
    assert %{undo: "shell_linked_undo", undo_value: %{act: "unpin", slug: "bw-far"}} = toast
    assert_received {:asked, ^pin, _}
    assert %{ref: "bw-far", pinned: true, pinned_at: %DateTime{}} = row.()

    at = ago(90)
    body = %{"at" => at}
    was = DateTime.to_iso8601(row.().pinned_at)
    assert {:info, toast} = OnticWeb.LinkedRows.run("annex", "bw-far", "unpin")
    assert %{act: "pin", at: ^was} = toast.undo_value
    assert %{pinned: false, pinned_at: nil} = row.()
    assert {:info, _toast} = OnticWeb.LinkedRows.run("annex", "bw-far", "pin", body)
    assert_received {:asked, ^pin, sent}
    assert Jason.decode!(sent) == body
    assert DateTime.to_iso8601(row.().pinned_at) == at

    # A finished worker's row goes with its pin, and Undo still reaches it.
    Store.update("annex", &put_in(&1, [:snapshot, "agents"], []))
    assert row.() == nil
    assert [] = OnticWeb.LinkedRows.run("annex", "bw-far", "pin", body)
    assert_received {:asked, ^pin, _}
    assert {:error, _gone} = OnticWeb.LinkedRows.run("annex", "bw-far", "settle")
  end

  @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.web.shell.req.thread_pins"]
  test "a pin that a machine refuses is taken back" do
    worker = %{"key" => "worker:bw-far", "slug" => "bw-far", "name" => "Nightly import"}
    refusal = "Ontic could not save that. Try again."
    annex!({409, %{"error" => refusal}}, agent: worker)
    assert {:error, ^refusal} = OnticWeb.LinkedRows.run("annex", "bw-far", "pin")
    row = Enum.find(Remote.agents(), &(&1.slug == "bw-far"))
    assert %{pinned: false, pinned_at: nil} = row
  end

  describe "stuck chats there" do
    @describetag spec: ["ontic.web.shell.req.row_triage", "ontic.web.shell.req.attention_flow"]

    defp stuck(n, kind, more \\ %{}) do
      id = "0193a0a0-0000-7000-8000-00000000b00#{n}"
      slug = if kind == "chat", do: "helper-#{n}", else: id
      why = %{"presence" => "stuck", "end_reason" => "quota"}

      Map.merge(%{"key" => "#{kind}:#{id}", "slug" => slug, "name" => "Job #{n}"}, why)
      |> Map.merge(more)
    end

    test "Dismiss all covers them, and an agent's own chat is brought back first", %{conn: conn} do
      agents = [stuck(1, "thread"), stuck(2, "thread"), stuck(3, "chat")]
      annex!(@done, agents: agents)
      view = open!(conn)
      line = "#rail-needs-you [data-failures='3']"
      assert has_element?(view, line, "3 stuck, quota ran out")

      view |> element("#rail-needs-you [id^=failures-][id$=-dismiss]") |> render_click()
      render_async(view)
      asked = fn slug, act -> "/peer/v1/operator/threads/#{slug}/act/#{act}" end

      for %{"slug" => slug, "key" => "thread:" <> _} <- agents do
        path = asked.(slug, "settle")
        assert_receive {:asked, ^path, _}
      end

      back = asked.("helper-3", "chat_unsettle")
      settle = asked.("helper-3", "chat_settle")
      assert_receive {:asked, path, _} when path in [back, settle]
      assert path == back
      assert_receive {:asked, ^settle, _}
      assert soon(fn -> not has_element?(view, "#rail-needs-you") end)
    end

    test "one is dismissed from its row, and comes back when its machine refuses", %{conn: conn} do
      annex!({422, %{error: "This thread is gone."}}, agents: [stuck(1, "thread")])
      view = open!(conn)
      row = "#peer-thread-annex--0193a0a0-0000-7000-8000-00000000b001"
      view |> element(row <> "-dismiss") |> render_click()
      render_async(view)
      assert has_element?(view, "#toast-error", "This thread is gone.")
      assert soon(fn -> has_element?(view, row <> "-dismiss") end)
    end

    test "Retry runs it again there on the thread's own login", %{conn: conn} do
      session = "0193a0a0-0000-7000-8000-00000000c001"
      agents = [stuck(1, "thread", %{"session_id" => session})]
      annex!({200, %{"on" => "Codex, home"}}, agents: agents)
      view = open!(conn)
      id = "0193a0a0-0000-7000-8000-00000000b001"
      view |> element("#peer-thread-annex--#{id}-retry") |> render_click()
      render_async(view)

      retry = "/peer/v1/operator/threads/#{id}/act/retry"
      assert_receive {:asked, ^retry, body}
      assert Jason.decode!(body) == %{"session_id" => session}
      assert has_element?(view, "#toast-info-text", "Running it again on Codex, home, on annex.")
    end

    test "Retry on an older machine says to update it", %{conn: conn} do
      annex!({404, %{}}, agents: [stuck(1, "thread")])
      view = open!(conn)
      row = "#peer-thread-annex--0193a0a0-0000-7000-8000-00000000b001"
      view |> element(row <> "-retry") |> render_click()
      render_async(view)
      assert has_element?(view, "#toast-error", "annex runs an older Ontic")
    end

    test "what cannot be dismissed from here stays out of the line", %{conn: conn} do
      shared = stuck(3, "thread", %{"shared" => true})
      cut = stuck(4, "worker")
      annex!(@done, agents: [stuck(1, "thread"), stuck(2, "thread"), shared, cut])
      view = open!(conn)
      refute has_element?(view, "#rail-needs-you [data-failures]")
      row = "#peer-thread-annex--0193a0a0-0000-7000-8000-00000000b00"
      assert has_element?(view, row <> "1-dismiss")
      for n <- [3, 4], do: refute(has_element?(view, "#{row}#{n}-dismiss, #{row}#{n}-retry"))
    end

    test "an older machine gives no reason, and each has its own Dismiss", %{conn: conn} do
      agents = for n <- 1..3, do: Map.delete(stuck(n, "thread"), "end_reason")
      annex!(@done, agents: agents)
      view = open!(conn)
      refute has_element?(view, "#rail-needs-you [data-failures]")
      assert has_element?(view, "#rail-needs-you [id$='b001-dismiss']")
    end
  end

  @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.web.shell.req.row_quick"]
  test "Archive on its row asks first, and Undo brings it back", %{conn: conn} do
    annex!(@done)
    view = open!(conn)
    act = &"/peer/v1/operator/threads/#{@id}/act/#{&1}"
    {archive, unarchive} = {act.("archive"), act.("unarchive")}

    view
    |> with_target("#rail")
    |> render_hook("ctx_row", %{"row" => @row, "do" => "archive"})

    assert has_element?(view, "#rail-ctx-archive-form", "Archive “Fix the tunnel”?")
    refute_received {:asked, ^archive, _}

    view |> element("#rail-ctx-archive-form") |> render_submit()
    render_async(view)
    assert_received {:asked, ^archive, _}
    assert soon(fn -> not has_element?(view, "#" <> @row) end)
    view |> element("#toast-info-undo") |> render_click()
    assert_receive {:asked, ^unarchive, _}
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "a refusal puts the row back and says why", %{conn: conn} do
    annex!({422, %{error: "This thread is gone."}})
    view = open!(conn)
    pick(view, "archive")
    assert has_element?(view, "#toast-error", "This thread is gone.")
    assert soon(fn -> has_element?(view, "#" <> @row) end)
    assert agent().open
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "Settle moves its row before its machine answered", %{conn: conn} do
    annex!(:hold)
    view = open!(conn)
    view |> menu() |> element("#rail-ctx-settle") |> render_click()
    assert_receive {:asked, _path, _body}
    refute agent().open
  end

  @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.web.threads.req.row_dots"]
  test "on the phone its dots open the same menu, and it says why when it offers nothing", %{
    conn: conn
  } do
    annex!(@done)
    {:ok, view, _html} = live(conn, "/threads")
    render_async(view)
    assert has_element?(view, "##{@row}-menu[data-row-menu='#{@row}']")

    open = fn ->
      view |> with_target("#threads-menus") |> render_hook("ctx_open", %{"row" => @row})
    end

    Store.update("annex", &%{&1 | status: :offline})
    send(view.pid, :fleet_refreshed)
    open.()
    assert has_element?(view, "#rail-ctx-why", "annex is out of reach.")
    refute has_element?(view, "#rail-ctx-settle")

    Store.update("annex", &%{&1 | status: :online})
    send(view.pid, :fleet_refreshed)
    open.()
    view |> element("#rail-ctx-settle") |> render_click()
    render_async(view)
    path = "/peer/v1/operator/threads/#{@id}/act/settle"
    assert_received {:asked, ^path, _}
    assert soon(fn -> not has_element?(view, "#" <> @row) end)
    view |> element("#toast-info-undo") |> render_click()
    undone = "/peer/v1/operator/threads/#{@id}/act/unsettle"
    assert_receive {:asked, ^undone, _}
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "an older machine and one out of reach say so and offer nothing", %{conn: conn} do
    annex!(@done, acts: false)
    view = conn |> open!() |> menu()
    assert has_element?(view, "#rail-ctx-why", "annex runs an older Ontic.")
    refute has_element?(view, "#rail-ctx-settle")

    Store.update("annex", &%{&1 | status: :offline})
    view = conn |> open!() |> menu()
    assert has_element?(view, "#rail-ctx-why", "annex is out of reach.")
    refute has_element?(view, "#rail-ctx-settle")
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "opening a thread clears the mark they left on it", %{conn: conn} do
    annex!(@done, agent: %{"unread_reply" => true})
    {:ok, view, _html} = live(conn, "/instances/annex/chat/" <> @id)
    path = "/peer/v1/operator/threads/#{@id}/act/read"

    # A window in the background reads nothing, as when it connects again by itself.
    render_hook(view, "visibility", %{"hidden" => true})
    refute_receive {:asked, ^path, _}, 50
    render_hook(view, "visibility", %{"hidden" => false})
    assert_receive {:asked, ^path, _}, 2_000
  end

  @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.web.shell.req.thread_pins"]
  test "the palette pins the open thread there", %{conn: conn} do
    annex!(@done)
    {:ok, view, _html} = live(conn, "/instances/annex/chat/" <> @id)
    assert has_element?(view, "#palette button", "Pin to top")

    view |> element("#rail-pin-open") |> render_click()
    pin = "/peer/v1/operator/rows/#{@id}/pin"
    assert_receive {:asked, ^pin, _}, 2_000
    assert soon(fn -> has_element?(view, "#palette button", "Unpin") end)

    Store.update("annex", &%{&1 | status: :offline})
    {:ok, view, _html} = live(conn, "/instances/annex/chat/" <> @id)
    refute has_element?(view, "#rail-pin-open")
    refute has_element?(view, "#palette button", "Unpin")
  end

  @tag spec: "ontic.web.shell.req.palette"
  test "the palette has the commands of a thread here for one there", %{conn: conn} do
    annex!(@done, agent: %{"project_slug" => "garden"})

    Store.update(
      "annex",
      # Nothing runs or waits in it, so only the list of leads has it.
      &put_in(&1.snapshot["leads"], [
        %{"slug" => "garden", "name" => "Garden", "domain" => "work"}
      ])
    )

    {:ok, view, _html} = live(conn, "/instances/annex/chat/" <> @id)

    for label <- ["Find in this thread", "Jump to a message", "Last turn"],
        do: assert(has_element?(view, "#palette button", label), label)

    assert soon(fn -> has_element?(view, "#palette button", "New thread here") end)
    # Its machine did not say that it sends artifacts.
    refute has_element?(view, "#palette button", "Open Artifacts")

    view |> element("#palette button", "New thread here") |> render_click()
    assert_receive {:asked, "/peer/v1/operator/threads", body}, 2_000
    assert %{"project" => "garden"} = Jason.decode!(body)
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "an agent's own chat has no Rename or Archive, and settles under its own name", %{
    conn: conn
  } do
    annex!(@done, agent: %{"key" => "chat:0193a0a0-0000-7000-8000-00000000a002"})
    view = conn |> open!() |> menu()
    for id <- ~w(pin unread settle hour), do: assert(has_element?(view, "#rail-ctx-" <> id), id)
    for id <- ~w(rename archive), do: refute(has_element?(view, "#rail-ctx-" <> id), id)

    pick(view, "settle")
    path = "/peer/v1/operator/threads/#{@id}/act/chat_settle"
    assert_received {:asked, ^path, _}
    view |> element("#toast-info-undo") |> render_click()
    undone = "/peer/v1/operator/threads/#{@id}/act/chat_unsettle"
    assert_receive {:asked, ^undone, _}
  end

  # What annex has put away: `rows` as `OnticWeb.Peer.PutAway` answers them.
  defp away!(rows, counts, answer \\ :rows) do
    test = self()

    snapshot = %{
      "waiting" => [],
      "workers" => [],
      "projects" => [],
      "agents" => [],
      "put_away" => counts,
      "capabilities" => %{"row_acts" => true, "thread_tree" => true}
    }

    FleetStub.online!("annex", snapshot, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      send(test, {:asked, conn.request_path, conn.query_params["count"]})

      if conn.method == "GET" and answer == :rows,
        do: Req.Test.json(conn, %{"rows" => rows, "counts" => counts}),
        else: conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{error: "It is busy."})
    end)
  end

  defp away(slug, name, tuck) do
    %{
      "key" => "thread:" <> slug,
      "slug" => slug,
      "name" => name,
      "domain" => "work",
      "presence" => "off",
      "harness" => "claude",
      "open" => false,
      "last_active_at" => ago(300),
      "settled_at" => if(tuck == "settled", do: ago(200)),
      "snoozed_until" => if(tuck == "snoozed", do: ago(-60)),
      "tuck" => tuck
    }
  end

  @tag spec: "ontic.web.shell.req.linked_put_away"
  test "what is put away there stands in the folds, read only once one is open", %{conn: conn} do
    other = String.replace(@id, "a001", "a009")
    rows = [away(@id, "Fix the tunnel", "settled"), away(other, "Order the cable", "snoozed")]
    away!(rows, %{"settled" => 3, "snoozed" => 1})
    view = open!(conn)

    assert soon(fn -> has_element?(view, "#rail-older-count", "3") end)
    assert has_element?(view, "#rail-snoozed-count", "1")
    refute_received {:asked, "/peer/v1/operator/rows", _}

    view |> element("#rail-older-toggle") |> render_click()
    assert_receive {:asked, "/peer/v1/operator/rows", "50"}, 2_000
    assert soon(fn -> has_element?(view, "#rail-older-rows ##{@row}", "Fix the tunnel") end)
    assert has_element?(view, "#rail-older-rows ##{@row}", "annex")
    refute has_element?(view, "#rail-older-rows", "Order the cable")

    view |> element("#rail-older-annex-more") |> render_click()
    assert_receive {:asked, "/peer/v1/operator/rows", "100"}, 2_000

    # It is not back on that machine, so it stays, with the reason.
    view |> menu() |> element("#rail-ctx-unsettle") |> render_click()
    render_async(view)
    path = "/peer/v1/operator/threads/#{@id}/act/unsettle"
    assert_received {:asked, ^path, _}
    assert has_element?(view, "#toast-error", "It is busy.")
    assert soon(fn -> has_element?(view, "#rail-older-rows ##{@row}") end)
  end

  @tag spec: "ontic.web.shell.req.linked_put_away"
  test "a machine that does not answer or is out of reach says so in the fold", %{conn: conn} do
    away!([], %{"settled" => 2, "snoozed" => 0}, :busy)
    view = open!(conn)
    assert soon(fn -> has_element?(view, "#rail-older-toggle") end)
    view |> element("#rail-older-toggle") |> render_click()
    assert soon(fn -> has_element?(view, "#rail-older-annex-words", "annex did not answer.") end)
    refute has_element?(view, "#rail-older-annex-more")

    Store.update("annex", &%{&1 | status: :offline})
    view = open!(conn)
    assert soon(fn -> has_element?(view, "#rail-older-toggle") end)
    view |> element("#rail-older-toggle") |> render_click()
    assert has_element?(view, "#rail-older-annex-words", "annex is out of reach.")
  end

  @tag spec: "ontic.web.shell.req.linked_put_away"
  test "rows brought back at the same moment all leave the fold" do
    slugs = for n <- 1..60, do: "row-#{n}"
    rows = for slug <- slugs, do: away(slug, "Fix the tunnel", "settled")
    away!(rows, %{"settled" => 60, "snoozed" => 0})
    Remote.ask_put_away("annex")

    slugs
    |> Enum.map(&Task.async(fn -> Remote.move_put_away("annex", &1, nil) end))
    |> Task.await_many()

    assert [%{rows: []}] = Remote.put_away()
  end

  @tag spec: "ontic.web.shell.req.linked_put_away"
  test "a refused Bring back puts its own row back in its place, and no other" do
    rows = for slug <- ~w(one two three four), do: away(slug, slug, "settled")
    away!(rows, %{"settled" => 4, "snoozed" => 0})
    Remote.ask_put_away("annex")

    was = Remote.move_put_away("annex", "three", nil)
    Remote.move_put_away("annex", "one", nil)
    Remote.put_away_again("annex", "three", was)
    assert [%{rows: rows}] = Remote.put_away()
    assert Enum.map(rows, & &1.slug) == ~w(two three four)

    # A new name that was refused leaves too.
    was = Remote.move_put_away("annex", "two", %{"name" => "2"})
    Remote.put_away_again("annex", "two", was)
    assert [%{rows: rows}] = Remote.put_away()
    assert Enum.map(rows, & &1.label) == ~w(two three four)
  end

  @tag spec: "ontic.web.shell.req.linked_put_away"
  test "Bring back takes the row out of the fold before that machine answered" do
    rows = [away(@id, "Fix the tunnel", "settled")]
    away!(rows, %{"settled" => 1, "snoozed" => 0})
    Remote.ask_put_away("annex")
    assert [%{rows: [%{tuck: :settled, label: "Fix the tunnel"}]}] = Remote.put_away()

    was = Remote.move_put_away("annex", @id, nil)
    assert [%{rows: []}] = Remote.put_away()
    Remote.put_away_again("annex", @id, was)
    assert [%{rows: [_back]}] = Remote.put_away()

    # Once it is back, the snapshot lists it and the fold does not.
    Store.update("annex", &put_in(&1.snapshot["agents"], [%{"slug" => @id, "open" => true}]))
    assert [%{rows: []}] = Remote.put_away()
  end
end
