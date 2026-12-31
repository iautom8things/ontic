defmodule OnticWeb.ShortcutsLiveTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias OnticWeb.Shortcuts

  setup :register_and_log_in_owner

  defp press(view, id, key) do
    view |> element("#shortcut-change-#{id}") |> render_click()
    view |> element("#shortcut-recorder-#{id}") |> render_hook("pressed", %{"key" => key})
  end

  @tag spec: "ontic.web.shell.req.shortcuts_page"
  test "every action has a row, a new key holds on open pages at once, and reset takes it back",
       %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings/shortcuts")
    {:ok, other, _} = live(conn, ~p"/projects")

    assert has_element?(view, "#settings-nav-shortcuts[aria-current=page]")
    for %{id: id} <- Shortcuts.actions(), do: assert(has_element?(view, "#shortcut-#{id} kbd"))
    refute has_element?(view, "#shortcuts-reset-all")
    refute has_element?(view, "#shortcut-reset-annotate")

    press(view, "annotate", "mod+j")
    refute has_element?(view, "#shortcut-recorder-annotate")
    assert has_element?(view, "#shortcut-annotate kbd", "⌘ J")
    assert has_element?(other, "#shortcuts [data-action=annotate] kbd", "⌘ J")
    assert has_element?(other, ~s(#shortcut-keys[data-keys*='"mod+j"']))
    refute has_element?(other, ~s(#shortcut-keys[data-keys*='"mod+shift+s"']))

    view |> element("#shortcut-reset-annotate") |> render_click()
    assert has_element?(view, "#shortcut-annotate kbd", "⌘ ⇧ S")

    press(view, "pin", "x")
    view |> element("#shortcuts-reset-all") |> render_click()
    assert Shortcuts.key("pin") == "p"
  end

  @tag spec: "ontic.web.shell.req.shortcuts_page"
  test "a taken key names its owner and offers a swap, and a kept one says why", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings/shortcuts")

    press(view, "annotate", "mod+shift+d")
    assert has_element?(view, "#shortcut-annotate [role=alert]", "Toggle diff")
    view |> element("#shortcut-cancel") |> render_click()
    assert Shortcuts.key("annotate") == "mod+shift+s"

    press(view, "annotate", "mod+shift+d")
    view |> element("#shortcut-swap") |> render_click()
    assert has_element?(view, "#shortcut-diff kbd", "⌘ ⇧ S")

    press(view, "tickets", "mod+q")
    assert has_element?(view, "#shortcut-tickets [role=alert]", "quits the app")
    # It listens on.
    assert has_element?(view, "#shortcut-recorder-tickets")

    press(view, "pin", "mod+k")
    assert has_element?(view, "#shortcut-pin [role=alert]", "must work while you type")
    refute has_element?(view, "#shortcut-swap")

    # What a page sends after the change ended does nothing.
    view |> element("#shortcut-cancel") |> render_click()
    render_hook(view, "pressed", %{"key" => "x"})
    assert Shortcuts.key("pin") == "p"
  end
end
