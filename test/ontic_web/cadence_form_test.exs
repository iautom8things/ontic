defmodule OnticWeb.CadenceFormTest do
  # The When control of both routine forms, as params: a cron and back, Only when
  # started, and what stands under the picks.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  alias Ontic.Stamp
  alias OnticWeb.CadenceForm
  alias OnticWeb.Components.ScheduleComponents

  @now ~U[2026-12-26 09:00:00.000000Z]

  setup do
    Stamp.configure(%{"clock" => "24"})
    :ok
  end

  @tag spec: ["ontic.web.shell.req.schedules_page", "ontic.command_routines.req.page"]
  test "a cron opens on its pick, gives the same cron back and leaves no field empty" do
    for {cron, preset} <- [
          {"47 4 * * *", "daily"},
          {"30 8 * * 1-5", "weekdays"},
          {"0 16 * * 1", "weekly"},
          {"15 * * * *", "hourly"},
          {"*/30 * * * *", "custom"},
          {nil, "started"}
        ] do
      params = CadenceForm.params(cron)
      assert %{"preset" => ^preset} = params
      assert Enum.sort(Map.keys(params)) == Enum.sort(CadenceForm.keys())
      assert Enum.all?(Map.delete(params, "cron"), fn {_key, value} -> value != "" end)
      assert CadenceForm.cron(params) == cron
    end
  end

  @tag spec: ["ontic.web.shell.req.schedules_page", "ontic.command_routines.req.page"]
  test "the preview says the cadence with its next three runs, or why it can't run" do
    weekdays = CadenceForm.params("30 8 * * 1-5")

    assert {:ok, "Weekdays at 08:30", ["Mon 08:30", "Tue 08:30", "Wed 08:30"]} =
             CadenceForm.preview(weekdays, @now)

    assert CadenceForm.preview(%{weekdays | "preset" => "started"}, @now) == :started

    assert {:error, "A routine runs at most once every 5 minutes." <> _advice} =
             CadenceForm.preview(CadenceForm.params("*/2 * * * *"), @now)

    assert {:error, _no_time} = CadenceForm.preview(%{weekdays | "time" => ""}, @now)

    assert {:error, _no_minute} =
             CadenceForm.preview(%{weekdays | "preset" => "hourly", "minute" => "75"}, @now)
  end

  @tag spec: "ontic.command_routines.req.page"
  test "a cadence reads on the reader's clock, and none reads Only when started" do
    assert CadenceForm.phrase("47 16 * * *") == "Daily at 16:47"
    assert CadenceForm.phrase(nil) == "Only when started"
    assert ScheduleComponents.schedule_phrase(nil) == "Only when started"

    Stamp.configure(%{"clock" => "12"})
    assert CadenceForm.phrase("47 16 * * *") =~ "4:47"
  end
end
