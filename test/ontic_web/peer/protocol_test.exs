defmodule OnticWeb.Peer.ProtocolTest do
  # Stops a change that another machine has to know about from landing without a new number.
  use OnticWeb.ConnCase, async: true

  alias Ontic.Fleet.Protocol
  alias Ontic.FleetStub
  alias OnticWeb.AgentRouter
  alias OnticWeb.Peer.ReadController

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.peer_protocol_version"

  @file_name "test/support/peer_protocol.txt"
  @told "Add a step to Ontic.Fleet.Protocol and a line with its number to #{@file_name}"

  # What a link may do and how this machine is set up. These are no question of its release.
  @kept ~w(backfill_harnesses chief_here eval_changes eval_runs eval_sweeps fact_sync harnesses
           machine_check mcpd_cards memory_kinds memory_things mounts operator profiles settings
           setup_pages shared_starts shared_tickets skills updates worker_cap)

  setup do
    FleetStub.use_stub!()
    %{snapshot: ReadController.build_snapshot(DateTime.utc_now(), :all, :all)}
  end

  # Each line as what it names and its number.
  defp listed do
    for line <- File.stream!(@file_name, :line),
        line = String.trim(line),
        line != "" and not String.starts_with?(line, "#") do
      [number, what] = String.split(line, " ", parts: 2)
      {what, String.to_integer(number)}
    end
  end

  test "the snapshot says the number", %{snapshot: snapshot} do
    assert snapshot["protocol_version"] == Protocol.version()
  end

  test "every route and every field of the snapshot stands in the list", %{snapshot: snapshot} do
    routes =
      for %{verb: verb, path: "/peer/v1" <> _ = path} <- Phoenix.Router.routes(AgentRouter),
          do: "#{verb |> to_string() |> String.upcase()} #{path}"

    # The pages of what did not fit are named after the snapshot is built.
    fields = for field <- ["rest" | Map.keys(snapshot)], do: "snapshot #{field}"
    there = Enum.uniq(routes ++ fields)
    listed = Enum.map(listed(), &elem(&1, 0))

    assert there -- listed == [], "Not in the list: #{inspect(there -- listed)}. #{@told}."
    assert listed -- there == [], "Listed, but gone or twice: #{inspect(listed -- there)}."
  end

  test "each number in the list is a step" do
    for {what, number} <- listed(),
        do: assert(number in 1..Protocol.version(), "#{what} has #{number}. #{@told}.")
  end

  test "no capability says what a release can do", %{snapshot: snapshot} do
    new = Map.keys(snapshot["capabilities"]) -- @kept
    assert new == [], "New: #{inspect(new)}. For what a release can do: #{@told}."
  end
end
