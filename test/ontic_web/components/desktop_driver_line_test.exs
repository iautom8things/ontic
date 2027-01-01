defmodule OnticWeb.Components.DesktopDriverLineTest do
  # Session info says when the desktop driver is there but gives the session no tool.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  @moduletag :web_threads

  alias Ontic.Desktop
  alias OnticWeb.SessionComponents
  alias OnticWeb.ThreadLive.RemoteHealth

  @tag spec: "ontic.web.threads.req.session_mcp"
  test "the line shows only for a driver no server of the session gives" do
    Ontic.TestEnv.mark_async()
    ontic = %{name: "ontic", status: :connected}
    driver = %{name: "cua-driver", status: :connected}

    Ontic.TestEnv.put(Desktop, driver: "/opt/demo/cua-driver")
    assert Desktop.by_command?([ontic])
    assert Desktop.by_command?([ontic, Map.put(driver, :foreign?, true)])
    refute Desktop.by_command?([ontic, driver])
    refute Desktop.by_command?([%{driver | name: "kit-tools_cua-driver"}])

    Ontic.TestEnv.put(Desktop, driver: nil)
    refute Desktop.by_command?([ontic])

    show = &render_component(fn a -> SessionComponents.mcp_servers(a) end, id: "s", status: &1)
    line = "not loaded as a tool here"
    assert show.(%{servers: [ontic], desktop?: true}) =~ line
    refute show.(%{servers: [ontic]}) =~ line

    # The same from a linked machine, and nothing from one that does not say.
    linked = &RemoteHealth.decode(%{"mcp" => Map.put(&1, "servers", [%{"name" => "ontic"}])}).mcp
    assert show.(linked.(%{"desktop" => true})) =~ line
    refute show.(linked.(%{})) =~ line
  end
end
