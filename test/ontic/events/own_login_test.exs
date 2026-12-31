defmodule Ontic.Events.OwnLoginTest do
  # Each machine reads its own logins (ontic.events.own_login). Both ends of the link run here:
  # the source with the login has no machine, and the other end's names annex.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  import Ecto.Query, only: [from: 2]
  import Ontic.EventsStub, only: [event: 1, install!: 1]
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers

  alias Ontic.{Events, FleetStub, Instances, Watches}
  alias Ontic.Events.{Match, Source}
  alias Ontic.Fleet.{Line, Peer}

  @moduletag :tools
  @moduletag spec: "ontic.events.own_login"

  setup do
    FleetStub.use_stub!()
    seeded = seed!()
    put_env(Ontic.Instances.Config, name: "homebox")
    Ontic.TestEnv.put(Watches, ready: true)
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
    says([])
    {:ok, session: session!(seeded.pm)}
  end

  defp says(events),
    do: install!(fn _wanted, _cursor -> {:ok, %{events: events, cursor: %{}, more?: false}} end)

  defp here, do: Repo.get_by!(Source, machine: "", workspace: "northstar")
  defp there, do: Repo.get_by!(Source, machine: "annex")

  defp subscribe!(session, wish) do
    {:ok, subscription} = Events.subscribe(session, Map.put(wish, "provider", "harbor"))
    subscription
  end

  defp read!(sources), do: for(source <- sources, do: :ok = Events.read(source.id))

  defp heard(subscription) do
    Repo.all(
      from m in Match,
        join: r in assoc(m, :record),
        where: m.subscription_id == ^subscription.id,
        order_by: r.key,
        select: r.key
    )
  end

  test "what came while the machine with the login slept is told once here and once over the link",
       %{session: session} do
    peer = FleetStub.loop!("annex")
    own = subscribe!(session, %{"workspace" => "northstar"})
    linked = subscribe!(session, %{"machine" => "annex"})
    read!([there(), here(), there()])
    assert %{status: :active} = Repo.reload!(own)
    assert %{status: :active} = Repo.reload!(linked)

    # It sleeps: no read here, and no answer over the link. Nobody else reads the login.
    # Its last read may still use this test's connection, so it ends first.
    assert eventually(fn ->
             match?(%{fetch: nil, drain: nil, pins: nil}, :sys.get_state(peer))
           end)

    stop_supervised!({Peer, "annex"})
    assert eventually(fn -> not Line.open?("annex") end)
    says([event("one"), event("two")])
    assert {:error, "annex is away" <> _} = Events.read(there().id)
    assert heard(own) == [] and heard(linked) == []

    FleetStub.loop!("annex")
    read!([here(), there(), here(), there()])
    assert heard(own) == ["one", "two"]
    assert heard(linked) == ["one", "two"]
    assert there().error == nil
  end

  test "an older Ontic that wants a login kept or read is refused, and nothing changes" do
    key = "work-key"
    FleetStub.write_key!("annex", key, :agent_work)
    before = Repo.all(from s in Source, order_by: s.id)

    offer = %{
      "provider" => "harbor",
      "workspace" => "tidewater",
      "login" => "sam",
      "principal" => "U-sam",
      "cursor" => %{}
    }

    for question <- ~w(offer page ready) do
      answer =
        %{Phoenix.ConnTest.build_conn() | host: "127.0.0.1"}
        |> Plug.Conn.put_req_header("x-ontic-peer", "annex")
        |> Plug.Conn.put_req_header("authorization", "Bearer #{key}")
        |> Phoenix.ConnTest.dispatch(
          OnticWeb.AgentEndpoint,
          :post,
          "/peer/v1/agent/events/" <> question,
          offer
        )

      assert %{"error" => "homebox reads only its own logins" <> _} =
               Phoenix.ConnTest.json_response(answer, 422)

      assert ("events-" <> question) in Line.kinds()
    end

    assert Repo.all(from s in Source, order_by: s.id) == before
  end
end
