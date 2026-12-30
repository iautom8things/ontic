defmodule OnticWeb.InstancesWeightTest do
  # The owner says how strong this machine is on /instances, against this
  # test's own config folder.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.platform.machine_weight"

  import Phoenix.LiveViewTest

  alias Ontic.Ops.Capacity.Weight

  setup :register_and_log_in_owner

  setup do
    Ontic.FleetStub.use_stub!()
    :ok
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)
    view
  end

  test "one machine alone has no weight to set", %{conn: conn} do
    refute has_element?(open(conn), "#instance-weight")
  end

  test "a tap keeps the weight, and Automatic takes it away", %{conn: conn} do
    Ontic.FleetStub.peer!("annex")
    view = open(conn)
    lit = &has_element?(view, "#machine-weight-#{&1}[aria-checked=true]")

    assert lit.("automatic")

    view |> element("#machine-weight-beefy") |> render_click()
    assert lit.("beefy")
    assert Weight.saved() == :beefy
    assert has_element?(open(conn), "#machine-weight-beefy[aria-checked=true]")

    view |> element("#machine-weight-automatic") |> render_click()
    assert lit.("automatic")
    assert Weight.saved() == nil
  end
end
