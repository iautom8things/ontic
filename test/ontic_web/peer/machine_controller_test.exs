Code.require_file("../../ontic/attention/attention_helper.exs", __DIR__)

defmodule OnticWeb.Peer.MachineControllerTest do
  # What a linked machine sees and starts of this one as a whole. An agent's key and a link for
  # one domain get nothing, also no word that there is something.
  # async: false -- the poller of mcpd and the host catalog are one for all.
  use OnticWeb.ConnCase, async: false

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.linked_machine"

  import Ontic.AttentionFakes, only: [mcpd!: 1]

  alias Ontic.{Domains, FleetStub, Instances, ToolsHelpers}
  alias OnticWeb.Peer.ReadController

  @outside %{"error" => "Nothing by that name is shared with your machine."}
  @check "/peer/v1/operator/machine/check"
  @measure "/peer/v1/operator/usage/measure"

  setup do
    ToolsHelpers.use_secrets(impl: Ontic.ToolsHelpers)
    ToolsHelpers.seed!()
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    on_exit(&Ontic.HostCatalog.reset!/0)
    :ok
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp ask(path, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :post, path, %{})
  end

  defp snapshot(link), do: ReadController.build_snapshot(DateTime.utc_now(), :all, link)

  test "a link with both domains sees mcpd and has it checked" do
    mcpd!(fn -> [] end)
    link!(["work", "personal"])

    assert %{"mcpd" => %{"state" => "connected", "checked_at" => at}} =
             @check |> ask() |> json_response(200)

    assert at
    assert %{"mcpd" => %{"state" => "connected"}, "capabilities" => can} = snapshot(:all)
    assert can["machine_check"]
  end

  test "a link for one domain, one with none and an agent's key get nothing" do
    mcpd!(fn -> [] end)

    # This machine has work too, so a link for one domain does not see all of it.
    for domains <- [["work"], ["personal"]] do
      link!(domains)
      assert @check |> ask() |> json_response(403) == @outside
    end

    File.write!(Instances.peers_path(), "[]")
    assert (@check |> ask() |> json_response(403))["error"] =~ "no domain is ticked"

    link!(["work", "personal"])
    for path <- [@check, @measure], do: assert(ask(path, "agent_work").status in [401, 403])

    for link <- [:work, :personal, :none] do
      assert %{"mcpd" => nil, "capabilities" => %{"machine_check" => false}} = snapshot(link)
    end
  end

  test "a measured login crosses only to a link of its domain" do
    Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)

    for {domains, others} <- [{["work"], ["personal"]}, {["personal"], ["work"]}] do
      link!(domains)
      assert %{"logins" => logins} = @measure |> ask() |> json_response(200)
      assert Enum.all?(logins, &(&1["domain"] not in others))
    end

    File.write!(Instances.peers_path(), "[]")
    assert @measure |> ask() |> json_response(403)
  end
end
