defmodule OnticWeb.RailSelectTest do
  # Select mode: which rows take a checkbox, one batch over two machines with one Undo,
  # and the same mode in the phone's list.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.Fleet.Remote
  alias Ontic.{Agents, FleetStub, Repo, Threads, ToolsHelpers}
  alias OnticWeb.RailSelect

  @far "0193a0a0-0000-7000-8000-00000000a001"

  setup :register_and_log_in_owner

  setup do
    s = ToolsHelpers.seed!()
    {:ok, login} = Threads.create(s.triage, %{title: "Fix login"}, by: :owner)
    {:ok, export} = Threads.create(s.triage, %{title: "Billing export"}, by: :owner)
    for thread <- [login, export], do: ToolsHelpers.session!(s.pm, ended(thread))
    {:ok, s: s, login: login, export: export}
  end

  defp ended(thread) do
    at = DateTime.add(DateTime.utc_now(), -60)
    %{thread_id: thread.id, status: :ended, end_reason: :idle, turn: 1, ended_at: at}
  end

  defp annex!(status \\ 200) do
    test = self()
    at = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()

    agent = %{
      "key" => "thread:" <> @far,
      "slug" => @far,
      "name" => "Fix the tunnel",
      "presence" => "idle",
      "harness" => "claude",
      "open" => true,
      "pinned" => false,
      "unread_reply" => false,
      "finished_at" => at,
      "last_active_at" => at,
      "domain" => "work"
    }

    snapshot = %{
      "waiting" => [],
      "workers" => [],
      "projects" => [],
      "agents" => [agent],
      "capabilities" => %{"row_acts" => true, "thread_tree" => true}
    }

    FleetStub.use_stub!()

    FleetStub.online!("annex", snapshot, fn conn ->
      if conn.method == "POST",
        do: send(test, {:asked, Path.basename(conn.request_path), self()})

      case if(conn.method == "POST", do: status, else: 200) do
        :hold ->
          receive(do: (:go -> Req.Test.json(conn, %{"record" => %{}})))

        :down ->
          Req.Test.transport_error(conn, :timeout)

        200 ->
          Req.Test.json(conn, %{"record" => %{}})

        422 ->
          conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => "This thread is gone."})
      end
    end)
  end

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  # The ids of the sections with a heading, in their order, and of those that hold Select.
  defp headings(view), do: sections(view, "#rail-scroll section:has(h2)")
  defp selects(view), do: sections(view, "#rail-scroll section:has(#rail-select)")

  defp sections(view, selector),
    do:
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("id")

  defp click(view, id), do: view |> element(id) |> render_click()
  defp settled?(thread), do: Repo.reload!(thread).settled_at != nil

  @tag spec: ["ontic.web.shell.req.row_select", "ontic.web.shell.req.thread_pins"]
  test "Pin takes the picked rows of both machines, with one Undo",
       %{conn: conn, login: login} do
    annex!()
    view = open!(conn, "/projects")
    click(view, "#rail-select")
    click(view, "#thread-row-#{login.id}-pick")
    click(view, "#peer-thread-annex--#{@far}-pick")
    click(view, "#rail-select-bar-pin")
    render_async(view)
    assert_received {:asked, "pin", _there}
    assert Repo.reload!(login).pinned_at
    assert has_element?(view, "#toast-info", "Pinned 2 threads.")

    view |> element("#toast-info-undo") |> render_click()
    assert_receive {:asked, "unpin", _there}
    assert Repo.reload!(login).pinned_at == nil
  end

  @tag spec: "ontic.web.shell.req.row_select"
  test "Select stands on the first heading below the pins, and right below them without one",
       %{conn: conn, s: s, login: login} do
    {:ok, _} = Threads.pin(login)
    view = open!(conn, "/projects")
    [first | _] = headed = headings(view)
    assert headed == Enum.uniq(headed)
    assert selects(view) == [first]
    refute has_element?(view, "#rail-head #rail-select")

    # A question brings Needs you to the top, and Select goes there.
    {:ok, asks} = Threads.create(s.triage, %{title: "Which bank?"}, by: :owner)
    ToolsHelpers.session!(s.pm, %{thread_id: asks.id, status: :waiting})
    view = open!(conn, "/projects")
    assert selects(view) == ["rail-needs-you"]

    # A project with one pinned thread has no heading. The pinned row can still be picked.
    {:ok, cedar} = Ontic.Projects.create(:owner, %{name: "Cedar", slug: "cedar", domain: :work})
    {:ok, pinned} = Threads.create(cedar, %{title: "Plant the hedge"}, by: :owner)
    ToolsHelpers.session!(s.pm, ended(pinned))
    {:ok, _} = Threads.pin(pinned)
    view = open!(conn, "/projects/cedar")
    click(view, "#filter-nav-projects-cedar")
    assert headings(view) == []
    assert has_element?(view, "#rail-pins + div > #rail-select")
    click(view, "#rail-select")
    click(view, "#rail-pins #thread-row-#{pinned.id}-pick")
    assert has_element?(view, "#rail-select-bar-count", "1 picked")
    assert has_element?(view, "#rail-select[aria-pressed=true]")
  end

  @tag spec: ["ontic.web.shell.req.row_select", "ontic.web.shell.req.thread_pins"]
  test "Undo of a mixed pick leaves the older pin alone",
       %{conn: conn, login: login, export: export} do
    {:ok, %{pinned_at: at}} = Threads.pin(login)
    view = open!(conn, "/projects")
    click(view, "#rail-select")
    click(view, "#thread-row-#{login.id}-pick")
    click(view, "#thread-row-#{export.id}-pick")
    click(view, "#rail-select-bar-pin")
    assert Repo.reload!(export).pinned_at
    assert has_element?(view, "#toast-info", "Pinned “Billing export”.")

    click(view, "#toast-info-undo")
    assert Repo.reload!(export).pinned_at == nil
    assert Repo.reload!(login).pinned_at == at
  end

  @tag spec: "ontic.web.shell.req.row_select"
  test "one batch goes to both machines, and one Undo brings all of it back",
       %{conn: conn, login: login, export: export} do
    annex!()
    view = open!(conn, "/projects")
    refute has_element?(view, "#rail .o-row-pick")

    click(view, "#rail-select")
    assert has_element?(view, "#rail-select-bar-settle[disabled]")
    click(view, "#thread-row-#{login.id}-pick")
    click(view, "#thread-row-#{export.id}-pick")
    click(view, "#thread-row-#{export.id}-pick")
    click(view, "#peer-thread-annex--#{@far}-pick")
    assert has_element?(view, "#rail-select-bar-count", "2 picked")

    click(view, "#rail-select-bar-settle")
    render_async(view)
    assert_received {:asked, "settle", _there}
    assert settled?(login)
    refute settled?(export)
    assert has_element?(view, "#toast-info", "Settled 2 threads.")
    assert has_element?(view, "#rail-select-bar-count", "0 picked")

    click(view, "#toast-info-undo")
    refute settled?(login)
    assert_receive {:asked, "unsettle", _there}

    click(view, "#rail-select-bar-done")
    refute has_element?(view, "#rail .o-row-pick")
  end

  @tag spec: "ontic.web.shell.req.row_select"
  test "what a machine refuses stays in the list, by name and with the reason",
       %{conn: conn, login: login} do
    annex!(422)
    view = open!(conn, "/projects")
    click(view, "#rail-select")
    click(view, "#thread-row-#{login.id}-pick")
    click(view, "#peer-thread-annex--#{@far}-pick")
    click(view, "#rail-select-bar-settle")
    render_async(view)

    assert settled?(login)
    assert has_element?(view, "#toast-info", "Settled “Fix login”.")

    assert has_element?(
             view,
             "#toast-error",
             "Not settled: “Fix the tunnel”. This thread is gone."
           )

    assert Enum.find(Remote.agents(), &(&1.slug == @far)).open
  end

  @tag spec: "ontic.web.shell.req.row_select"
  test "a machine that does not answer keeps its row, and the rest is settled",
       %{conn: conn, login: login, export: export} do
    annex!(:down)
    view = open!(conn, "/projects")
    click(view, "#rail-select")
    click(view, "#thread-row-#{export.id}-pick")
    click(view, "#thread-row-#{login.id}-pick")
    click(view, "#peer-thread-annex--#{@far}-pick")
    click(view, "#rail-select-bar-settle")
    render_async(view)
    assert has_element?(view, "#toast-info", "Settled 2 threads.")
    assert has_element?(view, "#toast-error", "“Fix the tunnel”. annex did not answer.")
    assert Enum.find(Remote.agents(), &(&1.slug == @far)).open
  end

  @tag spec: "ontic.web.shell.req.row_select"
  test "a slow machine holds up neither the toast here nor the next picks",
       %{conn: conn, login: login, export: export} do
    annex!(:hold)
    view = open!(conn, "/projects")
    click(view, "#rail-select")
    click(view, "#thread-row-#{login.id}-pick")
    click(view, "#peer-thread-annex--#{@far}-pick")
    click(view, "#rail-select-bar-settle")
    assert_receive {:asked, "settle", there}
    assert has_element?(view, "#toast-info", "Settled “Fix login”.")

    click(view, "#thread-row-#{export.id}-pick")
    click(view, "#rail-select-bar-settle")
    assert has_element?(view, "#rail-select-bar-note", "The last batch is still running.")
    assert has_element?(view, "#rail-select-bar-count", "1 picked")

    send(there, :go)
    render_async(view)
    assert has_element?(view, "#toast-info", "Settled 2 threads.")
  end

  @tag spec: "ontic.web.shell.req.row_select"
  test "the mode starts while one failure stopped three threads", %{conn: conn, s: s} do
    for n <- 1..3 do
      {:ok, thread} = Threads.create(s.triage, %{title: "Stuck #{n}"}, by: :owner)
      ToolsHelpers.session!(s.pm, %{ended(thread) | end_reason: :crashed})
    end

    for {path, prefix} <- [{"/projects", "rail"}, {"/threads", "threads"}] do
      view = open!(conn, path)
      assert has_element?(view, "[data-failures='3']")
      click(view, "##{prefix}-select")
      assert has_element?(view, "##{prefix}-select-bar")
    end
  end

  @tag spec: "ontic.web.shell.req.row_select"
  test "a row that works says why it has no checkbox, and the open thread's page goes to Home",
       %{conn: conn, s: s, login: login, export: export} do
    ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-run"})
    view = open!(conn, "/chat/" <> login.id)
    click(view, "#rail-select")
    refute has_element?(view, "#thread-row-bw-run-pick")
    assert has_element?(view, "#thread-row-bw-run-why[aria-label^='Cannot select ']")
    click(view, "#thread-row-bw-run-why[aria-disabled=true]")
    assert has_element?(view, "#rail-select-bar-note", "A worker cannot be settled.")

    for thread <- [login, export], do: click(view, "#thread-row-#{thread.id}-pick")
    refute has_element?(view, "#rail-select-bar-note")
    click(view, "#rail-select-bar-settle")
    assert_patch(view, "/")
    assert settled?(login) and settled?(export)
    assert eventually(fn -> has_element?(view, "#toast-info", "Settled 2 threads.") end, 1_000)
  end

  @tag spec: ["ontic.web.shell.req.row_select", "ontic.web.threads.req.thread_lists"]
  test "the phone's list has the mode too, and snoozes an agent's chat with a thread",
       %{conn: conn, login: login} do
    view = open!(conn, "/threads")
    click(view, "#threads-select")
    click(view, "#thread-row-#{login.id}-pick")
    click(view, "#thread-row-triage-pm-pick")
    assert has_element?(view, "#thread-row-triage-pm-pick[checked]")
    click(view, "#threads-select-bar-tomorrow")

    assert Repo.reload!(login).snoozed_until
    assert Agents.get("triage-pm").snoozed_until
    assert has_element?(view, "#toast-info", "Snoozed 2 threads.")
    click(view, "#toast-info-undo")
    refute Agents.get("triage-pm").snoozed_until
  end

  @tag spec: "ontic.web.shell.req.row_select"
  test "each row that cannot be put away has a reason" do
    row = &Map.merge(%{slug: "a", ref: nil, presence: :idle}, Map.new(&1))

    for {attrs, words} <- [
          {[presence: :working], "still working"},
          {[presence: :waiting], "waits for you"},
          {[presence: :stuck], "Dismiss or retry"},
          {[works_below?: true], "What it started"},
          {[ref: "w", presence: :off], "worker"},
          {[tuck: :settled], "settled already"},
          {[tuck: :snoozed], "snoozed already"},
          {[instance: "annex", acts?: false], "Open it on annex"},
          {[instance: "annex", acts?: true, offline: true], "out of reach"}
        ],
        do: assert(RailSelect.why_not(row.(attrs)) =~ words)

    for attrs <- [[], [presence: :off], [instance: "annex", acts?: true]],
        do: assert(RailSelect.why_not(row.(attrs)) == nil)
  end
end
