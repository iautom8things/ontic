defmodule OnticWeb.InstancesWeightTest do
  # The owner says how strong this machine is on /instances, against this
  # test's own config folder.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.platform.machine_weight"

  import Phoenix.LiveViewTest

  alias Ontic.Ops.Capacity
  alias Ontic.Ops.Capacity.Weight
  alias OnticWeb.InstancesComponents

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

  test "a tap keeps the weight, and Automatic goes back to what Ontic measured", %{conn: conn} do
    Ontic.FleetStub.peer!("annex")
    view = open(conn)
    lit = &has_element?(view, "#machine-weight-#{&1}[aria-checked=true]")

    assert lit.("automatic")
    assert has_element?(view, "#machine-weight-measured", "Not measured yet")

    view |> element("#machine-weight-beefy") |> render_click()
    assert lit.("beefy")
    assert Weight.saved() == :beefy
    # What Ontic measured stays in sight beside the owner's word.
    assert has_element?(view, "#machine-weight-measured")
    assert has_element?(open(conn), "#machine-weight-beefy[aria-checked=true]")

    view |> element("#machine-weight-automatic") |> render_click()
    assert lit.("automatic")
    assert Weight.saved() == nil
  end

  test "it says what Ontic measured, and leaves out what it does not know" do
    known = &Map.merge(Capacity.unknown(), &1)
    line = &InstancesComponents.measured_line(known.(&1))

    assert line.(%{}) == "Not measured yet"
    assert line.(%{cores: 1}) == "Measured: 1 core"

    assert line.(%{
             cores: 10,
             fast_cores: 8,
             slow_cores: 2,
             memory_total: 32 * 2 ** 30,
             disk_free: 210_000_000_000
           }) == "Measured: 10 cores (8 fast, 2 slow), 32 GB memory, 210 GB free disk"
  end
end
