defmodule OnticWeb.TelemetryTest do
  use ExUnit.Case, async: true

  @moduletag :web_platform

  @tag spec: "ontic.attention.no_empty_poller"
  @tag spec: "ontic.attention.scn.telemetry_without_measurements"
  test "the supervisor starts without an empty periodic poller" do
    assert {:ok, {_flags, []}} = OnticWeb.Telemetry.init([])
  end
end
