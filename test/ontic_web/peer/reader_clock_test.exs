defmodule OnticWeb.Peer.ReaderClockTest do
  # What a request to a linked machine says of who reads the answer. What that machine makes of
  # it stands in OnticWeb.Peer.OperatorThreadsTest.
  use Ontic.DataCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.shell.req.stamps"

  alias Ontic.{FleetStub, Stamp}
  alias Ontic.Fleet.Peer

  test "a request of a page names its reader's clock, and one of a job names none" do
    FleetStub.use_stub!()
    FleetStub.online!("annex", FleetStub.snapshot(), &Plug.Conn.send_resp(&1, 200, ""))
    asked = fn -> Peer.rpc("annex") |> elem(1) |> Map.fetch!(:headers) end

    Stamp.configure(%{"zone" => "Asia/Tokyo"})
    assert %{"x-ontic-zone" => ["Asia/Tokyo"], "x-ontic-clock" => ["12"]} = asked.()
    # Also from what a page reads beside itself.
    assert %{"x-ontic-zone" => ["Asia/Tokyo"]} = Task.await(Task.async(asked))

    Stamp.configure(%{})
    refute is_map_key(asked.(), "x-ontic-zone")
  end
end
