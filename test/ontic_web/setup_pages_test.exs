defmodule OnticWeb.SetupPagesTest do
  use Ontic.DataCase, async: true

  alias Ontic.Fleet.{Protocol, Store}
  alias Ontic.FleetStub
  alias OnticWeb.{LinkedEvals, SetupPages, SweepSetup}

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.setup_page_frame"

  @node System.find_executable("node")

  setup do
    FleetStub.use_stub!()
  end

  defp annex!(more \\ %{}) do
    snapshot = %{
      "protocol_version" => Protocol.version(),
      "capabilities" => %{"setup_pages" => true}
    }

    FleetStub.peer!("annex", Map.merge(%{status: :online, snapshot: snapshot}, more))
  end

  test "a page opens only on a machine that hands it over, and the words say what is wrong" do
    assert SetupPages.why_not("annex") =~ "not linked"

    annex!()
    assert SetupPages.why_not("annex") == nil
    assert SetupPages.path("annex") == "/instances/annex/setup/settings"
    assert LinkedEvals.way("annex", "/e-1") == "/instances/annex/setup/evals/e-1"
    assert LinkedEvals.new_path("annex", "shop") == "/instances/annex/setup/evals/new?agent=shop"
    assert SweepSetup.path("annex", "shop") == "/instances/annex/setup/evals/sweeps/shop"

    annex!(%{status: :offline})
    assert SetupPages.why_not("annex") == :away

    Store.update("annex", &put_in(&1, [:snapshot, "capabilities", "setup_pages"], false))
    assert SetupPages.why_not("annex") =~ "does not manage all of annex"
    assert SetupPages.path("annex") == nil
    assert LinkedEvals.way("annex", "/e-1") == "/instances/annex/evals/e-1"

    FleetStub.older!("annex")
    assert SetupPages.why_not("annex") == "Update annex to open its settings here."

    annex!(%{enabled: false, line: true})
    assert SetupPages.why_not("annex") =~ "annex only connects to this machine"
  end

  test "with the switch off none opens here, and that machine's own address is offered if it is one" do
    annex!()
    :ok = Ontic.Safety.Switches.switch(:owner, :setup_pages, false)
    assert SetupPages.why_not("annex") =~ "You turned that off in Settings, Safety."
    assert SetupPages.path("annex") == nil
    assert LinkedEvals.way("annex", "/e-1") == "/instances/annex/evals/e-1"

    for {address, there} <- [
          {nil, nil},
          {"https://annex.example", "https://annex.example/settings"},
          {"https://annex.example:8443/", "https://annex.example:8443/settings"},
          {"http://annex.example", nil},
          {"https://", nil},
          {"https://me@annex", nil},
          {"https://annex.example/x?y=", nil},
          {"javascript:alert(1)", nil}
        ] do
      Store.update("annex", &put_in(&1, [:snapshot, "address"], address))
      assert {address, SetupPages.there("annex", "/settings")} == {address, there}
    end
  end

  test "a link out of the frame leads to the page here that shows it, or nowhere" do
    for {path, to} <- [
          {"/chat/shop?item=h-1", "/instances/annex/chat/shop?item=h-1"},
          {"/agents/shop", "/instances/annex/agents/shop"},
          {"/projects/garden", "/instances/annex/projects/garden"},
          {"/projects/garden/archive", "/instances/annex/projects/garden/archive"},
          {"/projects/garden/edit", "/instances/annex/projects/garden"},
          {"/sessions/s-1", "/instances/annex/sessions/s-1"},
          {"/schedules/commands/c-1", "/instances/annex/schedules/commands/c-1"},
          {"/evals/e-1/build/2", "/instances/annex/evals/e-1/build/2"},
          {"/workers", "/workers?instance=annex"},
          {"/prs?state=open", "/prs?instance=annex&state=open"},
          {"/memory", "/memory?instance=annex"},
          {"/tickets/shop/shop-12", "/tickets/annex--shop/shop-12"},
          {"/tickets/new?board=shop", "/tickets/new?board=annex--shop"},
          {"/tickets/new", "/tickets/new"},
          {"/workers?start=worker&ticket=shop-12&board=shop",
           "/workers?board=annex--shop&start=worker&ticket=shop-12"},
          {"/agents/new", "/agents"},
          {"/projects/new", "/projects"},
          {"/", "/"},
          {"/agents", "/agents"},
          {"/projects", "/projects"},
          {"/sessions", "/sessions"},
          {"/usage", "/usage"},
          {"/schedules", "/schedules"},
          {"/threads", "/threads"},
          {"/look", nil},
          {"/watches", nil},
          {"/settings/shortcuts", nil},
          {"/instances?tab=mcp", nil},
          {"/domains", nil}
        ],
        do: assert({path, SetupPages.where("annex", path)} == {path, to})
  end

  @tag skip: is_nil(@node) && "needs node"
  test "the frame keeps its own pages and hands on every other path" do
    {out, status} =
      System.cmd(@node, ["--test", "test/browser/frame_links.mjs"], stderr_to_stdout: true)

    assert status == 0, out
  end
end
