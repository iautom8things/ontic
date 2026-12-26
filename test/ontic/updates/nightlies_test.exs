defmodule Ontic.Updates.NightliesTest do
  use ExUnit.Case, async: true

  alias Ontic.Updates.Nightlies

  @moduletag :ops
  @moduletag spec: "ontic.web.shell.req.nightly_changes"

  setup do
    dir = Ontic.TestTmp.dir!("nightlies")
    Ontic.TestEnv.put(:nightlies_file, Path.join(dir, "nightlies.json"))
    :ok
  end

  defp status(runs, back, waiting) do
    build = &(&1 && %{version: &1, commit: "c"})
    %{runs: build.(runs), back: build.(back), waiting: build.(waiting)}
  end

  test "groups the changes since the build before, and keeps them for offline" do
    Ontic.NightliesStub.github!()
    status = status("0.2.51", "0.2.49", "0.2.52")
    shown = status |> Nightlies.refresh() |> Nightlies.shown(status)

    assert [{:waiting, %{version: "0.2.52"}}, {:installed, %{version: "0.2.51"} = build}] = shown

    assert build.changes == [
             %{
               group: "New",
               text: "Open a preview",
               url: "https://github.com/iautom8things/ontic/pull/50"
             },
             %{
               group: "Other",
               text: "Tidy up",
               url: "https://github.com/iautom8things/ontic/commit/d4"
             }
           ]

    # GitHub is out of reach. A build the file knows needs no request.
    Req.Test.stub(Ontic.Req, &Req.Test.transport_error(&1, :econnrefused))
    assert Nightlies.shown(Nightlies.refresh(status), status) == shown

    # One it does not know leaves the old list standing.
    later = status("0.2.53", "0.2.51", nil)

    assert later |> Nightlies.refresh() |> Nightlies.shown(later) |> Enum.map(&elem(&1, 0)) ==
             [:installed]
  end

  test "a type decides the group, and a title without one stays whole" do
    change = &Nightlies.change(%{"sha" => "a", "commit" => %{"message" => &1}})
    assert %{group: "Fixed", text: "Keep it"} = change.("fix(home)!: keep it (#7)\n\nbody")
    assert %{group: "Fixed"} = change.("perf: faster (#8)")
    assert %{group: "Other", text: "Settle chats: now"} = change.("Settle chats: now (#9)")
  end
end
