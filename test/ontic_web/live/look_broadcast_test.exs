defmodule OnticWeb.LookBroadcastTest do
  # async: false -- mutates the global Look.Cache persistent_term table
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.Ledger.Listener
  alias Ontic.Look
  alias Ontic.Look.{Cache, Version}

  setup :register_and_log_in_owner

  setup do
    # The cache is global; put back the committed look once the sandbox is gone.
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.unboxed_run(Ontic.Repo, &Cache.refresh/0) end)
    :ok
  end

  # Ontic.Ledger.Listener hears of a commit through pg_notify, which never
  # fires inside the SQL sandbox. This hands the running listener the notice
  # a commit of `version` sends, so the production path runs from there: the
  # cache refresh and the look_changed broadcast.
  defp deliver_commit(%Version{change_id: change_id}) do
    payload = Jason.encode!(%{change_id: change_id, tables: ["look_tokens", "look_versions"]})
    send(Listener, {:notification, self(), make_ref(), "ontic_changes", payload})
    _ = :sys.get_state(Listener)
    :ok
  end

  defp styles(view) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("style#ontic-look")
  end

  @tag spec: [
         "ontic.look.req.live_style_element",
         "ontic.look.req.css_compile",
         "ontic.look.req.undo_toast",
         "ontic.web.shell.req.plain_copy"
       ]
  test "commits broadcast style#ontic-look with quoted fonts, plain agent names, and working Undo toast",
       %{conn: conn} do
    Ontic.Ontology.Seeds.run!()
    pm = Ontic.Agents.get("triage-pm")
    page = conn |> get(~p"/look") |> html_response(200)
    {boot, _} = :binary.match(page, ~s(id="ontic-look-boot"))
    {live, _} = :binary.match(page, ~s(id="ontic-look"))
    assert boot < live

    for id <- ["ontic-look-boot", "ontic-look"] do
      [_, css] = Regex.run(~r/<style id="#{id}"[^>]*>(.*?)<\/style>/s, page)
      assert css =~ ~s(--o-font-sans:system-ui, -apple-system, "SF Pro Text")
      refute css =~ "&quot;"
    end

    {:ok, home, _html} = live(conn, ~p"/")
    {:ok, look, _html} = live(conn, ~p"/look")

    {:ok, %{version: v2}} =
      Look.set(
        {:agent, pm.id, Ecto.UUID.generate(), 1},
        [%{token: "canvas", light: "#FBFAF8"}],
        "Warmer canvas",
        1
      )

    deliver_commit(v2)

    for view <- [home, look] do
      assert Enum.count(styles(view)) == 1
      assert styles(view) |> LazyHTML.text() =~ "--o-canvas:#FBFAF8;"
      assert has_element?(view, "#look-toast-text", "Triage PM changed the look: Warmer canvas")
      refute view |> element("#look-toast-text") |> render() =~ pm.id
      assert has_element?(view, "#look-toast-undo", "Undo")
    end

    row = look |> element("#version-2") |> render()
    assert row =~ "Triage PM"
    refute row =~ pm.id

    home |> element("#look-toast-undo") |> render_click()
    assert %Version{n: 3, undoes: 2, via: "toast"} = Look.get_version(3)
    assert has_element?(home, "#toast-info", "Undid v2.")
    refute has_element?(home, "#look-toast")

    deliver_commit(Look.get_version(3))
    assert has_element?(look, "#look-toast-text", "You undid Warmer canvas")
    assert OnticWeb.Live.Look.toast_ms() == 30_000

    send(
      look.pid,
      {:look_toast_expired, :sys.get_state(look.pid).socket.assigns.look.toast.timer}
    )

    refute has_element?(look, "#look-toast")
  end

  @tag spec: ["ontic.look.req.presets", "ontic.look.req.default_look_recovery"]
  test "returning to the starting preset leaves no net change, and ?look=default ignores broadcasts",
       %{conn: conn} do
    {:ok, recovery, _html} = live(conn, ~p"/look?look=default")
    {:ok, home, _html} = live(conn, ~p"/")
    {:ok, look, _html} = live(conn, ~p"/look")

    render_hook(look, "look-preset", %{"preset" => "tokyo_night"})
    deliver_commit(Look.get_version(2))
    assert has_element?(look, "#look-toast-undo")
    assert has_element?(home, "#look-toast-undo")
    assert styles(recovery) |> LazyHTML.text() =~ "--o-canvas:#FFFFFF;"
    assert has_element?(recovery, "#look-default-banner")

    render_hook(look, "look-preset", %{"preset" => "ontic"})
    assert %Version{n: 2, revision: 1, diff: []} = version = Look.get_version(2)
    deliver_commit(version)

    for view <- [home, look] do
      assert has_element?(view, "#look-toast-text", "You changed the night look to Ontic")
      refute has_element?(view, "#look-toast-undo")
    end

    assert has_element?(look, "#version-2-status", "No net change")
    refute has_element?(look, "#undo-2")
    refute has_element?(look, "#version-3")
  end
end
