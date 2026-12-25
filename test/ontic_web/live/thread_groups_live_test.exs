Code.require_file("../../ontic/backfill/backfill_helper.exs", __DIR__)

defmodule OnticWeb.ThreadGroupsLiveTest do
  # Thread groups in the UI (stage TG1): the collapsible tree in #rail and
  # on /threads, its place in its most urgent row's section, the folded
  # heading's roll-up, the open thread's row under a folded heading, the
  # domain focus, Rename and Ungroup, and Session info's Group picker.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]
  import Ontic.ToolsHelpers, only: [ctx: 1, session!: 2]

  alias Ontic.{BackfillHelper, FakeHarness, Repo, ThreadGroups, Tools}
  alias Ontic.Agents.Presence
  alias Ontic.ThreadGroups.Group
  alias OnticWeb.DomainFocus

  setup [:register_and_log_in_owner, :rail_by_attention]

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    working = BackfillHelper.fresh_project!().pm
    stuck = BackfillHelper.fresh_project!().pm
    session!(working, %{status: :running})

    session!(stuck, %{
      status: :ended,
      end_reason: :crashed,
      ended_at: DateTime.utc_now()
    })

    {:ok, group} = ThreadGroups.create("Retry work", [{:agent, working.id}, {:agent, stuck.id}])
    %{working: working, stuck: stuck, group: group}
  end

  defp draft!(agent) do
    session = session!(agent, %{status: :running})

    {:ok, _} =
      Tools.call(ctx(session), "outbox.draft", %{
        "kind" => "slack_reply",
        "to" => "C0CASETRIAGE",
        "thread_ts" => "1764838800.000100",
        "to_label" => "the #support-triage thread",
        "body" => "Zuri, the poller fix ships Thursday."
      })
  end

  defp g(group), do: "#thread-group-" <> group.id

  defp ids(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("id")
  end

  @tag spec: [
         "ontic.web.shell.req.thread_groups",
         "ontic.web.shell.scn.folded_group_keeps_urgency",
         "ontic.thread_groups.broadcasts"
       ]
  test "the rail draws a group in its most urgent section, folding rolls up urgency silently, and keeps the open thread visible",
       %{conn: conn, working: working, stuck: stuck, group: group} do
    draft!(working)
    {:ok, view, _html} = live(conn, ~p"/projects")

    assert has_element?(view, "#rail-needs-you #{g(group)}")
    assert has_element?(view, "#{g(group)} [data-name]", "Retry work")
    assert has_element?(view, "#{g(group)}-count", "2")
    assert has_element?(view, "#{g(group)}-toggle[aria-expanded=true]")
    refute has_element?(view, "#{g(group)} [data-rollup]")

    assert ids(view, "#{g(group)}-rows .o-group-member > .o-triage-row > [id^='thread-row-']") ==
             ["thread-row-" <> stuck.slug, "thread-row-" <> working.slug]

    refute has_element?(view, "#rail-working #thread-row-#{working.slug}")

    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())
    view |> element("#{g(group)}-toggle") |> render_click()

    assert Repo.get!(Group, group.id).collapsed
    refute_receive {:thread_changed, _}, 50
    assert has_element?(view, "#{g(group)}-toggle[aria-expanded=false]")
    refute has_element?(view, "#{g(group)}-rows #thread-row-#{working.slug}")
    assert has_element?(view, "#{g(group)} [data-rollup] [data-ring=stuck]")
    assert has_element?(view, "#{g(group)}-waiting", "1")
    assert has_element?(view, "#rail-needs-you #{g(group)}")

    {:ok, open_view, _html} = live(conn, ~p"/chat/#{working.slug}")

    assert eventually(
             fn -> :sys.get_state(open_view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    assert ids(open_view, "#rail [aria-current=page]") == ["thread-row-" <> working.slug]

    assert has_element?(
             open_view,
             "#{g(group)}-rows #thread-row-#{working.slug}[aria-current=page]"
           )
  end

  @tag spec: "ontic.web.shell.req.thread_groups"
  test "domain focus filters the group, Rename validates and saves, and Ungroup returns rows", %{
    conn: conn,
    working: working,
    group: group
  } do
    DomainFocus.set(:personal)
    {:ok, hidden, _html} = live(conn, ~p"/projects")
    refute has_element?(hidden, g(group))

    DomainFocus.set(:work)
    {:ok, view, _html} = live(conn, ~p"/projects")
    assert has_element?(view, g(group))

    view |> element("#{g(group)}-rename") |> render_click()
    assert has_element?(view, "#{g(group)}-rename-sheet #{g(group)}-name[value='Retry work']")

    view |> form("#{g(group)}-rename-form", group: %{name: "  "}) |> render_submit()
    assert has_element?(view, "#{g(group)}-rename-sheet")
    assert Repo.get!(Group, group.id).name == "Retry work"

    view |> form("#{g(group)}-rename-form", group: %{name: "Retries"}) |> render_submit()
    refute has_element?(view, "#{g(group)}-rename-sheet")
    assert has_element?(view, "#{g(group)} [data-name]", "Retries")

    view |> element("#{g(group)}-ungroup") |> render_click()
    refute has_element?(view, g(group))
    assert has_element?(view, "#rail-working #thread-row-#{working.slug}")
    assert ThreadGroups.get(group.id) == nil
  end

  @tag spec: "ontic.web.threads.req.thread_groups"
  test "/threads draws the same tree and folds it", %{
    conn: conn,
    working: working,
    stuck: stuck,
    group: group
  } do
    {:ok, view, _html} = live(conn, ~p"/threads")
    render_async(view)

    assert has_element?(view, "#threads-needs-you #{g(group)}")
    assert has_element?(view, "#{g(group)}-rows #thread-row-#{stuck.slug}")
    assert has_element?(view, "#{g(group)}-rows #thread-row-#{working.slug}")
    refute has_element?(view, "#rail #{g(group)}")

    view |> element("#{g(group)}-toggle") |> render_click()
    refute has_element?(view, "#{g(group)}-rows #thread-row-#{working.slug}")
    assert has_element?(view, "#{g(group)} [data-rollup] [data-ring=stuck]")
  end

  @tag spec: "ontic.web.threads.req.group_picker"
  test "Session info's Group picker makes, moves and leaves a group", %{
    conn: conn,
    working: working,
    stuck: stuck,
    group: group
  } do
    {:ok, view, _html} = live(conn, ~p"/chat/#{stuck.slug}")
    view |> element("#thread-info") |> render_click()

    assert has_element?(
             view,
             "#session-info #session-info-group-#{group.id}[aria-checked=true]"
           )

    view |> element("#session-info-group-leave") |> render_click()
    assert ThreadGroups.group_of({:agent, stuck.id}) == nil
    refute has_element?(view, "#session-info-group-leave")

    view |> element("#session-info-group-new") |> render_click()
    new = ThreadGroups.group_of({:agent, stuck.id})
    assert new not in [nil, group.id]
    assert ThreadGroups.get(new).name == stuck.name
    assert has_element?(view, "#session-info-group-#{new}[aria-checked=true]")

    view |> element("#session-info-group-#{group.id}") |> render_click()
    assert ThreadGroups.group_of({:agent, stuck.id}) == group.id
    assert ThreadGroups.group_of({:agent, working.id}) == group.id

    # Home joins no group, so its Session info shows no picker.
    {:ok, home, _html} = live(conn, ~p"/chat/chief-of-staff")
    home |> element("#thread-info") |> render_click()
    refute has_element?(home, "#session-info-group")
  end
end
