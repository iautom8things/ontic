defmodule Ontic.Fleet.CopiesTest do
  # Which linked machines keep the copies of a temporary one, and how the two tell each other.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.temporary_machine"

  alias Ontic.{FleetStub, Instances, TestEnv}
  alias Ontic.Fleet.{AgentRpc, Copies, Served}

  @both [:work, :personal]

  # Its own list of linked machines. Without it the other tests here see them too.
  setup do
    FleetStub.use_stub!()
    :ok
  end

  defp temporary!, do: TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)

  defp accept!(name, accepts \\ true) do
    path = Instances.peers_path()
    [entry] = path |> File.read!() |> Jason.decode!()
    File.write!(path, Jason.encode!([Map.put(entry, "accepts_offload", accepts)]))
    name
  end

  test "both settings are off until the owner sets them" do
    FleetStub.link!("annex")
    refute Instances.temporary?()
    refute Instances.accepts_offload?("annex")
    refute Instances.accepts_offload?("unlisted")

    assert Instances.accepts_offload?(accept!("annex"))
    temporary!()
    refute Instances.accepts_offload?("annex")
  end

  test "a temporary machine names who keeps each domain and which nobody keeps" do
    for {name, fields} <- [
          {"annex", %{allowed_domains: @both, enabled: false, they_connect: true}},
          {"homebox", %{allowed_domains: [:work]}},
          {"quiet", %{allowed_domains: @both}},
          {"off", %{allowed_domains: @both, enabled: false}}
        ],
        do: FleetStub.peer!(name, fields)

    for name <- ~w(annex homebox off), do: Served.learn_keeps(name, ["yes"])
    assert Copies.keepers() == %{}

    temporary!()
    assert Copies.keepers() == %{work: ["annex", "homebox"], personal: ["annex"]}
    assert Copies.uncovered() == []

    # annex lets this machine see work alone, so it keeps nothing personal of it.
    Served.learn("annex", ["work"])
    assert Copies.uncovered() == [:personal]

    Served.learn_keeps("annex", ["no"])
    assert Copies.keepers() == %{work: ["homebox"], personal: []}
  end

  test "a request and its answer both say whether the machine keeps copies" do
    Ontic.ToolsHelpers.clean_secrets(%{})
    FleetStub.link!("annex")
    FleetStub.peer!("annex", %{allowed_domains: @both, status: :online})
    accept!("annex")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      answer =
        conn
        |> put_req_header("x-ontic-peer", "annex")
        |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))

      send(test, {:sent, get_req_header(conn, "x-ontic-keeps-copies")})
      send(test, {:answered, get_resp_header(answer, "x-ontic-keeps-copies")})
      answer
    end)

    {:ok, peer} = AgentRpc.peer("annex")
    from = %{agent: "coordinator", session_id: Ecto.UUID.generate()}
    refute Served.keeps_copies?("annex")
    AgentRpc.request(peer, :work, :get, "/threads", %{}, from)

    assert_received {:sent, ["yes"]}
    assert_received {:answered, ["yes"]}
    assert Served.keeps_copies?("annex")

    accept!("annex", false)
    AgentRpc.request(peer, :work, :get, "/threads", %{}, from)
    refute Served.keeps_copies?("annex")
  end
end
