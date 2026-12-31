defmodule OnticWeb.LinkedLoginsTest do
  # The logins of linked machines on /settings/services. annex is a stub that answers what
  # OnticWeb.Peer.EventsController would.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: ["ontic.web.shell.req.linked_logins", "ontic.web.shell.req.services_page"]

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{Events, FleetStub}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    Ontic.EventsStub.offer!(fn _wanted, _cursor -> raise "nobody reads" end)
  end

  defp login(fields) do
    Map.merge(
      %{
        "workspace" => "southgate",
        "login" => "robin",
        "domain" => "work",
        "on" => false,
        "error" => nil,
        "note" => nil,
        "direct" => nil
      },
      fields
    )
  end

  defp annex!(logins, opts \\ []) do
    test = self()
    capabilities = Keyword.get(opts, :capabilities, %{"event_logins" => true})
    {:ok, set} = Agent.start_link(fn -> %{} end)

    FleetStub.online!("annex", %{"capabilities" => capabilities}, fn
      %{method: "GET", request_path: "/peer/v1/operator/event_logins"} = conn ->
        set = Agent.get(set, & &1)
        # A login without direct messages stays without.
        logins = for l <- logins, do: Map.merge(l, Map.reject(set, fn {k, _} -> l[k] == nil end))
        services = [%{provider: "harbor", missing: nil, logins: logins}]

        told =
          for source <- Keyword.get(opts, :told, []),
              do: Map.put(source, "on", Map.get(set, source["id"], source["on"]))

        json = if opts[:told], do: %{services: services, told: told}, else: %{services: services}
        Req.Test.json(conn, json)

      %{method: "POST", request_path: "/peer/v1/operator/event_logins"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        tapped = Jason.decode!(body)
        send(test, {:tapped, tapped})
        {status, answer} = Keyword.get(opts, :reply, {200, %{"done" => true}})

        if status == 200 do
          now =
            case tapped do
              %{"id" => id, "outside_text" => on?} -> %{id => on?}
              login -> Map.take(login, ~w(on direct))
            end

          Agent.update(set, &Map.merge(&1, now))
        end

        conn |> Plug.Conn.put_status(status) |> Req.Test.json(answer)

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings/services")
    render_async(view)
    view
  end

  # After a tap the page reads that machine again, so a switch turns only with the second answer.
  defp switch(view, state),
    do: element(view, "#services-on-annex button[role=switch][aria-checked=#{state}]")

  test "without a linked machine the page says nothing of them", %{conn: conn} do
    refute conn |> open() |> has_element?("#services-linked")
  end

  test "each login there has its state and a switch, and the tap goes there", %{conn: conn} do
    # What the link does not serve here stays out, whatever the other side sends.
    diary = login(%{"workspace" => "diary", "domain" => "personal"})
    annex!([login(%{}), diary])
    view = open(conn)
    assert has_element?(view, "#services-on-annex", "southgate, as robin")
    refute has_element?(view, "#services-on-annex [phx-click=toggle_direct_there]")
    refute render(view) =~ "diary"

    view |> switch(false) |> render_click()

    assert_receive {:tapped,
                    %{"on" => true, "provider" => "harbor", "workspace" => "southgate"} = tapped}

    assert %{"login" => "robin", "domain" => "work"} = tapped
    assert eventually(fn -> view |> switch(true) |> has_element?() end)
    assert Events.connected() == []
  end

  test "Include DMs of a login there goes on and off there, after what it opens", %{conn: conn} do
    annex!(
      [
        login(%{"on" => true, "direct" => false}),
        login(%{"on" => true, "workspace" => "no-dms"}),
        login(%{"on" => true, "direct" => false, "workspace" => "diary", "domain" => "personal"})
      ],
      capabilities: %{"event_logins" => true, "event_direct" => true}
    )

    view = open(conn)
    assert has_element?(view, "#services-on-annex", "all direct and group messages of this login")

    direct =
      &element(view, "#services-on-annex [phx-click=toggle_direct_there][aria-checked=#{&1}]")

    # One switch: a login without direct messages has none, and the personal one is not here.
    for on? <- [true, false] do
      view |> then(fn _ -> direct.(not on?) end) |> render_click()
      assert_receive {:tapped, %{"direct" => ^on?, "workspace" => "southgate"} = tapped}
      refute is_map_key(tapped, "on")
      assert eventually(fn -> has_element?(direct.(on?)) end)
    end

    render_hook(view, "toggle_direct_there", %{
      "machine" => "annex",
      "provider" => "harbor",
      "workspace" => "no-dms",
      "login" => "robin",
      "domain" => "work"
    })

    refute_received {:tapped, _}
  end

  test "text from outside authors goes on and off there for each login its agents hear",
       %{conn: conn} do
    own = %{"id" => "s1", "provider" => "harbor", "workspace" => "southgate", "login" => "robin"}
    own = Map.merge(own, %{"domain" => "work", "on" => false})
    diary = %{own | "id" => "s2", "workspace" => "diary", "domain" => "personal"}
    annex!([login(%{"on" => true})], told: [own, diary])
    view = open(conn)
    assert has_element?(view, "#outside-text-on-annex", "southgate, as robin")
    refute render(view) =~ "diary"

    for on? <- [true, false] do
      view |> element("#outside-text-annex-s1[aria-checked=#{not on?}]") |> render_click()
      assert_receive {:tapped, %{"id" => "s1", "outside_text" => ^on?}}

      assert eventually(fn ->
               has_element?(view, "#outside-text-annex-s1[aria-checked=#{on?}]")
             end)
    end

    render_hook(view, "toggle_outside_text_there", %{"machine" => "annex", "id" => "s2"})
    refute_received {:tapped, _}
  end

  test "an older Ontic there has the switch for text from outside itself", %{conn: conn} do
    annex!([login(%{"on" => true})])
    view = open(conn)
    refute has_element?(view, "#outside-text-on-annex")
    assert has_element?(view, "#services-on-annex", "the switch for text from outside authors")
  end

  test "what that machine refuses stands at the login", %{conn: conn} do
    annex!([login(%{})], reply: {422, %{"error" => "annex does not have that login any more."}})
    view = open(conn)
    view |> switch(false) |> render_click()
    render_async(view)
    assert has_element?(view, "#services-on-annex [role=alert]", "does not have that login")
    assert view |> switch(false) |> has_element?()
  end

  test "a machine that is only read shows what is on, and no switch", %{conn: conn} do
    own = %{"id" => "s1", "provider" => "harbor", "workspace" => "southgate", "login" => "robin"}
    own = Map.merge(own, %{"domain" => "work", "on" => false})
    annex!([login(%{"on" => true, "direct" => false})], told: [own])
    only_read!()
    view = open(conn)
    assert has_element?(view, "#services-on-annex", "southgate, as robin")
    assert has_element?(view, "#services-reads-only-annex", "annex only connects to this machine")
    assert has_element?(view, "#services-on-annex span", ~r/^\s*On\s*$/)
    assert has_element?(view, "#outside-text-on-annex span", ~r/^\s*Off\s*$/)
    refute has_element?(view, "#services-on-annex [role=switch]")
  end

  test "a machine that is only read answers the pages that read, and none that change something",
       %{conn: conn} do
    annex!([])
    only_read!()
    assert {"annex", nil} in OnticWeb.LinkedSchedules.machines()
    assert {"annex", nil} in OnticWeb.LinkedSubscriptions.machines()

    why = "annex only connects to this machine. Do that there."
    assert {"annex", why} in OnticWeb.LinkedScheduleEdits.machines()
    assert OnticWeb.ProjectLive.LinkedUploads.refusal("annex") == why
    assert {:error, ^why} = OnticWeb.LinkedProjectEdit.read("annex", "harbor")
    assert {:error, ^why} = OnticWeb.LinkedAutonomy.read("annex", "harbor")

    {:ok, view, _html} = live(conn, ~p"/usage")
    render_click(view, "refresh")
    assert Ontic.RuntimeCase.eventually(fn -> render(view) =~ why end)
  end

  defp only_read!,
    do: Ontic.Fleet.Store.update("annex", &Map.merge(&1, %{line: true, enabled: true}))

  test "an older Ontic there is named", %{conn: conn} do
    annex!([], capabilities: %{"subscriptions" => true})
    FleetStub.older!("annex")
    view = open(conn)
    assert has_element?(view, "#services-note-annex", "annex runs an older Ontic")
    assert has_element?(view, "#services-on-annex a[href='/instances#peer-instance-annex']")
  end
end
