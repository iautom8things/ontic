defmodule OnticWeb.LinkedWatchesTest do
  # /watches with the subscriptions of a linked machine. annex is a stub that answers what
  # OnticWeb.Peer.EventsController would.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_watches"

  import Ontic.EventsStub, only: [install!: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{Events, FleetStub, ToolsHelpers}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    install!(fn _wanted, _cursor -> {:ok, %{events: [], cursor: %{}, more?: false}} end)
    seeded
  end

  @id "0197a000-0000-7000-8000-000000000001"
  @row "annex--" <> @id

  defp json(fields \\ %{}) do
    Map.merge(
      %{
        id: @id,
        subscription: %{status: "active", inserted_at: DateTime.utc_now(), echoes: 0},
        filter: %{resources: ["release-ops"], later_field: ["x"], kinds: "broken"},
        source: %{
          provider: "harbor",
          workspace: "northstar",
          login: "robin",
          domain: "work",
          machine: "",
          connected: true
        },
        heard: %{last: nil, since: 0, delivery: nil},
        title: "Release",
        name: "Garden PM",
        agent: %{slug: "garden-pm", name: "Garden PM"},
        mark: %{shape: 2, hue: 3},
        thread: "garden-pm"
      },
      fields
    )
  end

  defp annex!(rows, opts \\ []) do
    test = self()

    capabilities =
      Keyword.get(opts, :capabilities, %{"subscriptions" => true, "event_logins" => true})

    FleetStub.online!("annex", %{"capabilities" => capabilities}, fn
      %{method: "GET", request_path: "/peer/v1/operator/events"} = conn ->
        Req.Test.json(conn, %{subscriptions: rows})

      %{method: "GET", request_path: "/peer/v1/operator/events/" <> @id} = conn ->
        Req.Test.json(conn, %{
          matches: [
            %{
              id: "0197a000-0000-7000-8000-000000000002",
              record: %{
                at: DateTime.utc_now(),
                kind: "message.created",
                actor: "Sam",
                text: "<b>slow</b>",
                url: "https://harbor.test/1"
              },
              turn: %{session_id: "0197a000-0000-7000-8000-000000000003", seq: 4}
            }
          ]
        })

      %{method: "POST", request_path: "/peer/v1/operator/events"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:tapped, Jason.decode!(body)})
        {status, answer} = Keyword.get(opts, :reply, {200, %{"done" => true}})
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(answer)

      %{method: "GET", request_path: "/peer/v1/operator/event_choices"} = conn ->
        send(test, {:asked, Plug.Conn.fetch_query_params(conn).query_params})

        Req.Test.json(conn, %{
          "fields" => ["kinds", "resources", "text_any", "later_field"],
          "kinds" => ["message.created"],
          "asked_kinds" => %{},
          "resources" => ["annex-ops", "release-ops"],
          "direct?" => false,
          "places_help" => "With none, every place counts.",
          "left_out" => nil
        })

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/watches")
    render_async(view)
    view
  end

  test "a subscription there stands in the list, with its machine and what it heard",
       %{conn: conn, pm: pm} do
    {:ok, here} = Events.subscribe({:agent, pm.id}, :owner, %{"provider" => "harbor"})

    diary =
      json(%{id: Ecto.UUID.generate(), title: "Diary"}) |> put_in([:source, :domain], "personal")

    annex!([json(), diary, %{id: "x"}, "y"])
    view = open(conn)

    assert has_element?(view, "#subscription-" <> here.id)
    assert has_element?(view, "#subscription-" <> @row, "release-ops")
    assert has_element?(view, "#subscription-" <> @row, "annex")
    assert has_element?(view, "#watches-tab-subscriptions", "2")
    refute render(view) =~ "Diary"

    view |> element("#subscription-open-" <> @row) |> render_click()
    render_async(view)
    assert has_element?(view, "#subscription-instance", "annex")
    assert has_element?(view, "#subscription-matches", "<b>slow</b>")

    assert has_element?(
             view,
             "#subscription-matches a[href='/instances/annex/sessions/0197a000-0000-7000-8000-000000000003#t-4']"
           )

    assert has_element?(view, "#subscription-change")
  end

  test "a tap goes to that machine, and Undo resumes", %{conn: conn} do
    annex!([json()])
    view = open(conn)
    view |> element("#subscription-switch-" <> @row) |> render_click()
    assert_receive {:tapped, %{"id" => @id, "action" => "pause"}}
    render_async(view)
    assert has_element?(view, "#watches-toast", "Paused release-ops on annex.")

    render_click(view, "resume", %{"id" => @row})
    assert_receive {:tapped, %{"action" => "resume"}}

    render_async(view)
  end

  test "what that machine refuses stands in the toast", %{conn: conn} do
    annex!([json()], reply: {422, %{"error" => "That is not there any more."}})
    view = open(conn)
    render_click(view, "unsubscribe", %{"id" => @row})
    assert_receive {:tapped, %{"action" => "end"}}
    render_async(view)
    assert has_element?(view, "#watches-toast", "That is not there any more.")
  end

  test "an older Ontic there is named, and the page works as before", %{conn: conn, pm: pm} do
    {:ok, here} = Events.subscribe({:agent, pm.id}, :owner, %{"provider" => "harbor"})
    annex!([], capabilities: %{"schedules" => true})
    view = open(conn)
    assert has_element?(view, "#watches-linked-annex", "annex runs an older Ontic")
    assert has_element?(view, "#subscription-" <> here.id)
  end

  test "Change opens with the names of that machine, and saves there", %{conn: conn} do
    annex!([json()], reply: {200, %{"done" => true, "filter" => %{"resources" => ["annex-ops"]}}})
    view = open(conn)
    render_click(view, "change", %{"id" => @row})
    render_async(view)
    assert_receive {:asked, %{"workspace" => "northstar", "login" => "robin", "domain" => "work"}}
    assert has_element?(view, "#subscribe-sheet", "Wakes Release, on annex")
    assert has_element?(view, "#subscribe-resources", "annex-ops")
    assert has_element?(view, "#subscribe-resources input[value=release-ops][checked]")

    view
    |> element("#subscribe-form")
    |> render_submit(%{subscribe: %{resources: ["annex-ops"], mute: "1", ends: ""}})

    assert_receive {:tapped, %{"id" => @id, "action" => "change"} = sent}
    assert %{"filter" => %{"resources" => ["annex-ops"], "kinds" => []}} = sent
    assert is_binary(sent["muted_until"]) and not is_map_key(sent, "expires_at")
    render_async(view)
    assert has_element?(view, "#watches-toast", "Changed to annex-ops")
  end

  test "a change that the machine refuses stays in the drawer", %{conn: conn} do
    annex!([json()], reply: {422, %{"error" => "That is not there any more."}})
    view = open(conn)
    render_click(view, "change", %{"id" => @row})
    render_async(view)
    view |> element("#subscribe-form") |> render_submit(%{subscribe: %{resources: []}})
    render_async(view)
    assert has_element?(view, "#subscribe-refusal", "That is not there any more.")
  end

  test "an older Ontic there still changes one, and says why it lists no names", %{conn: conn} do
    annex!([json()], capabilities: %{"subscriptions" => true})
    view = open(conn)
    render_click(view, "change", %{"id" => @row})
    render_async(view)
    assert has_element?(view, "#subscribe-unlisted", "annex runs an older Ontic")
    refute has_element?(view, "#subscribe-resources")
    assert has_element?(view, "#subscribe-more-resources[value=release-ops]")
  end
end
