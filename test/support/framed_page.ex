defmodule OnticWeb.FramedPage do
  @moduledoc "A page of this machine as the linked machine annex shows it in a frame."
  import OnticWeb.ConnCase, only: [build_conn: 0]
  import Phoenix.ConnTest, except: [build_conn: 0]
  import Phoenix.LiveViewTest
  import Plug.Conn, only: [put_req_header: 3]

  alias Ontic.{FleetStub, Instances}
  alias Ontic.Fleet.Peer

  @endpoint OnticWeb.Endpoint

  @doc "Links annex to all of this machine, and attic, which no page in a frame names."
  def link! do
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", Ecto.UUID.generate(), :operator)
    FleetStub.peer!("attic", %{status: :online, snapshot: FleetStub.snapshot()})

    entry = %{
      name: "annex",
      ssh_target: "me@annex",
      allowed_domains: ~w(work personal),
      whole_machine: true
    }

    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  @doc "The live view at `path`, asked for by annex with its key."
  def open(path) do
    {:ok, view, _html} =
      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header(
        "authorization",
        "Bearer " <> File.read!(Peer.key_path("annex", :operator))
      )
      |> put_req_header("x-ontic-domains", "work,personal")
      |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/page" <> path)
      |> live()

    view
  end

  @doc "What stands before each path of a page in the frame."
  def prefix, do: "/peer-ui/" <> Instances.name()
end
