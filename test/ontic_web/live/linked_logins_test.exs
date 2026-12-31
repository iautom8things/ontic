defmodule OnticWeb.LinkedLoginsTest do
  # The logins of linked machines on /settings/services. annex is a stub that answers what
  # OnticWeb.Peer.EventsController would.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: ["ontic.web.shell.req.linked_logins", "ontic.web.shell.req.services_page"]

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
    {:ok, on} = Agent.start_link(fn -> nil end)

    FleetStub.online!("annex", %{"capabilities" => capabilities}, fn
      %{method: "GET", request_path: "/peer/v1/operator/event_logins"} = conn ->
        logins =
          case Agent.get(on, & &1) do
            nil -> logins
            on? -> Enum.map(logins, &Map.put(&1, "on", on?))
          end

        Req.Test.json(conn, %{services: [%{provider: "harbor", missing: nil, logins: logins}]})

      %{method: "POST", request_path: "/peer/v1/operator/event_logins"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        tapped = Jason.decode!(body)
        send(test, {:tapped, tapped})
        {status, answer} = Keyword.get(opts, :reply, {200, %{"done" => true}})
        if status == 200, do: Agent.update(on, fn _was -> tapped["on"] end)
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

  defp switch(view, state),
    do: element(view, "#services-on-annex button[role=switch][aria-checked=#{state}]")

  test "without a linked machine the page says nothing of them", %{conn: conn} do
    refute conn |> open() |> has_element?("#services-linked")
  end

  test "each login there has its state and a switch, and the tap goes there", %{conn: conn} do
    # What the link does not serve here stays out, whatever the other side sends.
    diary = login(%{"workspace" => "diary", "domain" => "personal"})
    annex!([login(%{"direct" => false}), diary])
    view = open(conn)
    assert has_element?(view, "#services-on-annex", "southgate, as robin")
    assert has_element?(view, "#services-on-annex", "annex has the switch for it")
    refute render(view) =~ "diary"

    view |> switch(false) |> render_click()

    assert_receive {:tapped,
                    %{"on" => true, "provider" => "harbor", "workspace" => "southgate"} = tapped}

    assert %{"login" => "robin", "domain" => "work"} = tapped
    render_async(view)
    assert view |> switch(true) |> has_element?()
    assert Events.connected() == []
  end

  test "what that machine refuses stands at the login", %{conn: conn} do
    annex!([login(%{})], reply: {422, %{"error" => "annex does not have that login any more."}})
    view = open(conn)
    view |> switch(false) |> render_click()
    render_async(view)
    assert has_element?(view, "#services-on-annex [role=alert]", "does not have that login")
    assert view |> switch(false) |> has_element?()
  end

  test "an older Ontic there is named", %{conn: conn} do
    annex!([], capabilities: %{"subscriptions" => true})
    view = open(conn)
    assert has_element?(view, "#services-note-annex", "annex runs an older Ontic")
    assert has_element?(view, "#services-on-annex a[href='/instances#peer-instance-annex']")
  end
end
