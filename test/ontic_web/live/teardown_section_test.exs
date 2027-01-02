defmodule OnticWeb.TeardownSectionTest do
  # How a temporary machine stands before its end, in its sheet on the machine that keeps its
  # copies, and on its own page.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.teardown"

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias OnticWeb.FramedPage
  alias Ontic.{ExternalSessions, FleetStub, HostCatalog, Instances, Paths, TestEnv}
  alias Ontic.Fleet.{Copies, Links, Peer, Protocol, Served, Store}
  alias Ontic.Fleet.Copies.{Check, Kept, Preparing, Retire}
  alias Ontic.Harness.Antigravity
  alias OnticWeb.LinkedTeardown

  setup :register_and_log_in_owner

  @both [:work, :personal]
  @off %{
    "name" => "buildbox",
    "state" => "off",
    "at" => "2027-01-01T18:04:00Z",
    "to" => ["studio"],
    "left" => %{"files" => 0, "bytes" => 0, "records" => 0},
    "read" => %{"done" => 0, "bytes" => 0},
    "waits" => [],
    "lost" => [],
    "gone" => 0,
    "kept" => %{"conversations" => 0, "artifacts" => 0}
  }

  setup do
    root = Ontic.TestTmp.dir!("teardown-section")
    TestEnv.put(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, Path.join(root, "state")))
    HostCatalog.put_for_test(%{profiles: %{}, skills: [], mounts: []})
    {:ok, root: root}
  end

  # The other machine answers what this test keeps, and says what it was asked.
  defp linked!(answer) do
    told = start_supervised!({Agent, fn -> answer end})
    FleetStub.use_stub!()
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    entry = %{
      name: "buildbox",
      ssh_target: "me@buildbox",
      allowed_domains: @both,
      accepts_offload: true
    }

    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)

    FleetStub.online!("buildbox", %{"protocol_version" => Protocol.version()}, answers(told))
    Store.update("buildbox", &%{&1 | allowed_domains: @both})
    told
  end

  defp answers(told) do
    test = self()

    fn conn ->
      if conn.request_path == "/peer/v1/operator/settings/teardown" do
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        params = Jason.decode!(body)
        if params["set"] != "look", do: send(test, {:asked, params})
        Req.Test.json(conn, Agent.get(told, & &1))
      else
        Plug.Conn.send_resp(conn, 404, "{}")
      end
    end
  end

  defp open!(conn) do
    {:ok, view, _html} = live(conn, "/instances?tab=machines&item=buildbox")
    render_async(view)
    view
  end

  defp words(view, selector),
    do: view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

  test "the machine that keeps the copies prepares it and sees how far it is", %{conn: conn} do
    told = linked!(@off)
    view = open!(conn)
    assert words(view, "#teardown-summary") =~ "copies to studio"
    # Online is enough, and when it was last seen stands there once it is away.
    assert has_element?(view, "#peer-sheet-lamp", "Online")
    refute has_element?(view, "#peer-sheet-state")
    assert has_element?(view, "#peer-instance-buildbox-temporary", "Temporary")
    assert has_element?(view, "#instance-copies", "0 MB from temporary machines")

    copying = %{
      @off
      | "state" => "copying",
        "left" => %{"files" => 41, "bytes" => 1_288_490_189, "records" => 2},
        "read" => %{"done" => 0, "bytes" => 2_576_980_378},
        "waits" => [line("running-1", "1 session still busy.")]
    }

    Agent.update(told, fn _off -> copying end)
    view |> element("#teardown-prepare") |> render_click()
    assert_receive {:asked, %{"set" => "prepare"}}
    render_async(view)
    assert words(view, "#teardown-left") =~ "41 files left, 1.2 GB"
    assert has_element?(view, "#teardown-meter[aria-valuenow='50']")
    assert has_element?(view, "#teardown-waits", "1 session still busy.")

    Agent.update(told, fn _copying -> @off end)
    view |> element("#teardown-stop", "Stop preparing") |> render_click()
    assert_receive {:asked, %{"set" => "stop"}}
    render_async(view)
    assert has_element?(view, "#teardown-prepare")
  end

  defp line(id, words, more \\ %{}),
    do: Map.merge(%{"id" => id, "words" => words, "names" => [], "more" => 0}, more)

  test "what would be lost stands with what the owner can do about it", %{conn: conn} do
    branches = ~w(tides moon reef kelp)

    linked!(%{
      @off
      | "state" => "would_lose",
        "gone" => 12,
        "lost" => [
          line("branch-1", "4 branches of ~/harbour have commits that are only here.", %{
            "fix" => "push",
            "about" => "/srv/harbour",
            "names" => branches
          }),
          line("unknown-1", "8 conversations in ~/notes from outside Ontic.", %{
            "fix" => "pick",
            "about" => "/srv/notes"
          }),
          line("uncovered-1", "3 Personal files.", %{"fix" => "keep", "about" => "personal"}),
          line("large-1", "1 file too large to be copied.", %{"names" => ["survey.mov"]}),
          line("changes-1", "Changes that are not committed in ~/harbour-moon.", %{
            "names" => ["~/harbour-moon"]
          })
        ]
    })

    view = open!(conn)
    assert words(view, "#teardown-count") =~ "5 things would be lost"
    assert has_element?(view, "#teardown-gone", "12 files were already deleted")

    assert has_element?(view, "#teardown-branch-1-all", "Show all 4")
    assert has_element?(view, "#teardown-branch-1-names.hidden", "kelp")
    assert has_element?(view, "#teardown-large-1-all", "Show it")
    assert has_element?(view, "#teardown-large-1-names", "survey.mov")
    refute has_element?(view, "#teardown-changes-1-all")
    refute words(view, "#teardown-summary") =~ "up to date"

    view |> element("#teardown-branch-1-push", "Push all 4") |> render_click()
    assert_receive {:asked, %{"set" => "push", "repo" => "/srv/harbour", "names" => ^branches}}
    render_async(view)

    view |> element("#teardown-unknown-1-personal") |> render_click()

    assert_receive {:asked, %{"set" => "pick", "place" => "/srv/notes", "domain" => "personal"}}
    render_async(view)

    # One more domain opens the whole link, so its settings say that.
    view |> element("#teardown-uncovered-1-keep", "keep Personal too") |> render_click()
    assert has_element?(view, "#link-sheet")
  end

  @tag spec: "ontic.platform.copy_folders"
  test "the folders of agents go with one tap, without those the owner leaves out", %{conn: conn} do
    folders = ["/srv/state/threads/tides--1", "/srv/state/helpers/moon--2"]

    linked!(%{
      @off
      | "state" => "would_lose",
        "lost" => [
          line("folder-1", "2 folders where agents keep files of their own, 2.1 GB.", %{
            "fix" => "copy",
            "about" => "agents",
            "names" => folders,
            "sizes" => [2_000_000_000, 100_000_000],
            "titles" => ["Order the paint", nil],
            "note" => "Not copied: 1 folder such as node_modules or _build."
          })
        ]
    })

    view = open!(conn)
    assert has_element?(view, "#teardown-folder-1-copy", "Copy them to studio")
    assert has_element?(view, "#teardown-folder-1-names.hidden", "helpers/moon--2, 95\u00A0MB")
    assert has_element?(view, "#teardown-folder-1-names", "Order the paint, 1.9\u00A0GB")
    assert has_element?(view, "#teardown-folder-1-note", "Not copied: 1 folder")
    view |> element("#teardown-folder-1-folder-0") |> render_click()
    view |> element("#teardown-folder-1-copy", "Copy 1 to studio") |> render_click()
    assert_receive {:asked, %{"set" => "folders", "names" => ["/srv/state/helpers/moon--2"]}}
  end

  test "it says safe with what the other machine has", %{conn: conn} do
    linked!(%{
      @off
      | "state" => "safe",
        "read" => %{"done" => 5, "bytes" => 21_474_836_480},
        "kept" => %{"conversations" => 412, "artifacts" => 96, "facts" => 7}
    })

    view = open!(conn)
    assert words(view, "#teardown-kept") =~ ~r/studio has all of it.*Conversations\s*412/s
    assert words(view, "#teardown-kept") =~ "20 GB"
    assert words(view, "#teardown-kept") =~ ~r/Facts of no project\s*7/
    assert has_element?(view, "#teardown-facts", "recall on studio does not find them")

    assert has_element?(
             view,
             "#teardown-not-kept",
             "Settings, layout and read marks of buildbox are not kept."
           )

    refute has_element?(view, "#teardown-gone")
  end

  @retired Map.merge(@off, %{
             "state" => "retired",
             "retired" => %{"by" => "studio", "at" => "2027-01-01T18:04:00Z"}
           })

  defp entry do
    [entry] = Instances.peers_path() |> File.read!() |> Jason.decode!()
    entry
  end

  @tag spec: "ontic.platform.copy_retire"
  test "the tap on Retire writes it here with the link, and a second one ends what one began", %{
    conn: conn
  } do
    told = linked!(%{@off | "state" => "safe"})
    view = open!(conn)
    assert has_element?(view, "#teardown-undo", "switches the link to buildbox off")
    Agent.update(told, fn _safe -> @retired end)

    # That machine is retired, and here nothing could be written.
    view |> element("#teardown-retire", "Retire buildbox") |> render_click()
    assert_receive {:asked, %{"set" => "retire", "accept" => []}}
    render_async(view)
    assert has_element?(view, "#teardown-error", "This machine has no link to buildbox.")
    assert entry()["enabled"] != false

    Instances.reconcile_peers!([%{name: "buildbox", allowed_domains: @both}])
    assert {:ok, %{state: :retired}} = LinkedTeardown.ask("buildbox", %{"set" => "retire"})
    assert entry()["enabled"] == false
    assert Retire.at("buildbox") == ~U[2027-01-01 18:04:00.000000Z]
  end

  @tag spec: "ontic.platform.copy_retire"
  test "the open sheet says at once that it is retired, and asks it nothing more", %{conn: conn} do
    told = linked!(%{@off | "state" => "safe"})
    Instances.reconcile_peers!([%{name: "buildbox", allowed_domains: @both}])
    view = open!(conn)
    assert has_element?(view, "#peer-sheet-body", "View workers")
    Agent.update(told, fn _safe -> @retired end)
    view |> element("#teardown-retire", "Retire buildbox") |> render_click()
    render_async(view)
    assert has_element?(view, "#teardown", "You retired buildbox")
    assert has_element?(view, "#retired-machines", "buildbox")
    refute has_element?(view, "#peer-sheet-body", "View workers")

    # A look that was on its way would find nothing it can read.
    Agent.update(told, fn _retired -> %{} end)
    section = OnticWeb.InstancesLive.TeardownSection
    Phoenix.LiveView.send_update(view.pid, section, id: "teardown-buildbox", look: true)
    render_async(view)
    refute has_element?(view, "#teardown-error")
  end

  @tag spec: "ontic.platform.copy_retire"
  test "the link switched on again undoes it, and that machine hears so once" do
    told = linked!(@retired)
    Instances.reconcile_peers!([%{name: "buildbox", allowed_domains: @both}])
    connection = Process.monitor(Peer.whereis("buildbox"))
    assert :ok = Retire.keep("buildbox", ~U[2027-01-01 18:04:00.000000Z])
    assert :ok = Retire.undo("buildbox")
    refute_received {:asked, _nothing}

    # The link that is off ends its connection, and that machine hears nothing until the next one.
    assert_receive {:DOWN, ^connection, :process, _pid, _reason}, 5_000
    assert Store.get("buildbox").status == :offline

    File.write!(Instances.peers_path(), Jason.encode!([Map.put(entry(), "enabled", true)]))
    Store.update("buildbox", &%{&1 | enabled: true})
    assert eventually(fn -> Store.get("buildbox").status == :online end)
    assert Retire.at("buildbox") == nil
    Agent.update(told, fn _retired -> @off end)
    assert :ok = Retire.undo("buildbox")
    assert_receive {:asked, %{"set" => "stop"}}
    assert :ok = Retire.undo("buildbox")
    refute_received {:asked, _again}
  end

  @tag spec: "ontic.platform.copy_retire"
  test "a retired machine keeps no right here, and its link on again brings back what it had", %{
    conn: conn
  } do
    linked!(@retired)
    Instances.reconcile_peers!([%{name: "buildbox", allowed_domains: @both}])
    key = Peer.key_path("buildbox")
    File.write!(key, "key")
    # Any file that is there stands for the SSH key, so none is made.
    had = Map.merge(entry(), %{"may_ask_here" => false, "ssh_key_path" => key})
    File.write!(Instances.peers_path(), Jason.encode!([had]))

    # A second tap keeps what the first one noted.
    for _ <- 1..2, do: assert(:ok = Retire.keep("buildbox", ~U[2027-01-01 18:04:00.000000Z]))
    refute Instances.may_call_here?("buildbox")
    refute Instances.agents_may_act_here?("buildbox")
    {:ok, _fleet} = Instances.load_peers()

    sheet = fn ->
      {:ok, view, _html} = live(conn, "/instances?tab=machines&item=buildbox")
      render_async(view)
      render_click(view, "link-machine", %{"name" => "buildbox"})
      view
    end

    # Another change of the link leaves it off, and what it had is still known.
    view = sheet.()
    refute has_element?(view, "#link-may-call-here[checked]")
    view |> form("#link-form", link: %{name: "buildbox"}) |> render_submit()
    refute Instances.may_call_here?("buildbox")

    view = sheet.()

    view
    |> element("#link-form")
    |> render_change(%{
      "_target" => ["link", "enabled"],
      "link" => %{"enabled" => "true", "may_call_here" => "false", "domains" => ~w(work personal)}
    })

    assert has_element?(view, "#link-may-call-here[checked]")
    assert has_element?(view, "#link-agents-write [checked]")
    refute has_element?(view, "#link-agents-ask [checked]")

    # Save tapped before the box shows its new tick sends the old one.
    view
    |> element("#link-form")
    |> render_submit(%{
      "link" => %{"enabled" => "true", "may_call_here" => "false", "domains" => ~w(work personal)}
    })

    assert %{"enabled" => true, "may_call_here" => true, "may_ask_here" => false} = entry()
    assert %{"may_write_here" => true, "may_start_here" => true} = entry()
    refute Map.has_key?(entry(), "before_off")
  end

  @tag spec: "ontic.platform.copy_retire"
  test "a machine that only connects here gets back what its agents could do", %{conn: conn} do
    linked!(@off)

    only =
      Map.merge(entry(), %{"enabled" => false, "they_connect" => true, "may_ask_here" => false})

    File.write!(Instances.peers_path(), Jason.encode!([only]))
    {:ok, _peers} = Instances.load_peers()
    :ok = Links.switch_off("buildbox")
    {:ok, _peers} = Instances.load_peers()

    {:ok, view, _html} = live(conn, "/instances?tab=machines&item=buildbox")
    render_async(view)
    render_click(view, "link-machine", %{"name" => "buildbox"})
    form = form(view, "#link-form", link: %{may_call_here: "true"})
    render_change(form, %{"_target" => ["link", "may_call_here"]})
    assert has_element?(view, "#link-agents-write [checked]")
    refute has_element?(view, "#link-agents-ask [checked]")

    view |> form("#link-form") |> render_submit()
    assert %{"may_call_here" => true, "may_ask_here" => false, "may_write_here" => true} = entry()
  end

  @tag spec: "ontic.platform.peer_registry"
  test "a machine that only connects here is off once it is switched off, and on when let in" do
    linked!(@off)
    only = Map.merge(entry(), %{"enabled" => false, "they_connect" => true})
    File.write!(Instances.peers_path(), Jason.encode!([only]))
    assert Links.on?("buildbox")
    :ok = Links.switch_off("buildbox")
    refute Links.on?("buildbox")
    File.write!(Instances.peers_path(), Jason.encode!([Map.put(entry(), "may_call_here", true)]))
    assert Links.on?("buildbox")
  end

  test "Retire anyway takes a tick for each line", %{conn: conn} do
    told =
      linked!(%{
        @off
        | "state" => "would_lose",
          "lost" => [
            line("large-1", "1 file too large to be copied.", %{"mark" => "m1"}),
            line("stash-1", "1 stash in ~/harbour.", %{"mark" => "m2"})
          ]
      })

    view = open!(conn)
    view |> element("#teardown-anyway") |> render_click()
    assert has_element?(view, "#teardown-lose[disabled]")
    view |> element("#teardown-tick-large-1") |> render_click()
    assert has_element?(view, "#teardown-lose[disabled]")
    view |> element("#teardown-tick-stash-1") |> render_click()

    # It looks once more, and the page brings its time back.
    Agent.update(told, &Map.merge(&1, %{"state" => "copying", "since" => "2027-01-01T18:05:00Z"}))
    view |> element("#teardown-lose", "Retire and lose them") |> render_click()
    assert_receive {:asked, %{"set" => "retire", "accept" => ["m1", "m2"]} = tap}
    refute Map.has_key?(tap, "since")
    assert_receive {:asked, %{"since" => "2027-01-01T18:05:00Z", "accept" => ["m1", "m2"]}}, 3_000
  end

  @tag spec: "ontic.platform.copy_retire"
  test "a retired machine stands in a list of its own, and the sidebar does not name it", %{
    conn: conn
  } do
    linked!(@retired)
    {:ok, view, _html} = live(conn, "/instances")
    refute has_element?(view, "#retired-machines")
    assert has_element?(view, "#peer-instance-buildbox")

    for n <- 1..2 do
      Ontic.Repo.insert!(%Kept{
        machine: "buildbox",
        kind: "session",
        key: "s#{n}",
        domain: :work,
        version: "1",
        sha256: "x",
        body: "{}",
        at: DateTime.utc_now()
      })
    end

    {:ok, _fleet} = Instances.load_peers()
    :ok = Retire.keep("buildbox", DateTime.utc_now())
    Store.update("buildbox", &%{&1 | enabled: false})
    {:ok, view, _html} = live(conn, "/instances")
    assert has_element?(view, "#retired-machines summary", "Retired machines (1)")
    assert has_element?(view, "#retired-buildbox", "2 sessions kept on #{Instances.name()}")
    usage = "#retired-buildbox-usage[href='/usage?tab=spend&by=machines&period=all']"
    assert has_element?(view, usage, "See usage")
    refute has_element?(view, "#peer-instance-buildbox")
    assert has_element?(view, "#peer-instances-empty")
    assert [] = Retire.without(Store.list())

    # Its sheet says how to undo it.
    assert has_element?(view, "#retired-buildbox-open")
    {:ok, view, _html} = live(conn, "/instances?tab=machines&item=buildbox")
    assert has_element?(view, "#teardown-retired")
    assert has_element?(view, "#retired-machines[open]")
    assert has_element?(view, "#peer-sheet-link", "Change this link")
    refute has_element?(view, "#peer-sheet", "Shared domains")
    refute has_element?(view, "#peer-sheet", "Before it went")
    refute "buildbox" in OnticWeb.AgentHosts.names(nil)
    assert "buildbox" in OnticWeb.AgentHosts.names("buildbox")

    # Without its link the line stays, and opens nothing.
    :ok = Links.remove("buildbox")
    {:ok, view, _html} = live(conn, "/instances")
    assert has_element?(view, "#retired-buildbox", "2 sessions kept")
    refute has_element?(view, "#retired-buildbox-open")
  end

  describe "the switches" do
    @describetag spec: "ontic.platform.copy_switches"

    setup do
      Instances.Config |> TestEnv.put(domains: @both, lifetime: :lasting)
      :ok
    end

    test "the owner marks this machine as temporary on its own page, without a restart", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/instances")
      render_async(view)
      refute has_element?(view, "#teardown")
      assert has_element?(view, "#instance-temporary-switch[aria-checked=false]")
      view |> element("#instance-temporary-switch") |> render_click()
      assert Instances.temporary?()
      assert {"x-ontic-temporary", "yes"} in headers()
      assert has_element?(view, "#instance-temporary-switch[aria-checked=true]")
      assert has_element?(view, "#teardown")

      view |> element("#instance-temporary-switch") |> render_click()
      refute Instances.temporary?()
      refute has_element?(view, "#teardown")
    end

    defp headers do
      FleetStub.use_stub!()
      File.mkdir_p!(Path.dirname(Instances.peers_path()))
      entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: @both}
      File.write!(Instances.peers_path(), Jason.encode!([entry]))
      File.chmod!(Instances.peers_path(), 0o600)
      Served.headers("annex")
    end

    test "a linked machine's frame of this page has no switch, and its event does nothing" do
      FramedPage.link!()
      view = FramedPage.open("/instances")
      render_async(view)
      refute has_element?(view, "#instance-temporary")
      render_click(view, "switch-temporary", %{})
      refute Instances.temporary?()
    end

    test "what the instance file says counts until the owner uses the switch" do
      TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)
      assert Instances.temporary?()
      assert :ok = Copies.switch(:owner, false)
      refute Instances.temporary?()
      assert {:error, :owner_only} = Copies.switch({:agent, Ecto.UUID.generate()}, true)
      refute Instances.temporary?()
    end

    test "it stays temporary while it is prepared or retired, and says which button ends that", %{
      conn: conn
    } do
      assert :ok = Copies.switch(:owner, true)
      File.mkdir_p!(Paths.state_dir())
      File.write!(Path.join(Paths.state_dir(), "preparing-for-end"), "")

      assert {:error, "This machine is prepared for teardown." <> _} =
               Copies.switch(:owner, false)

      :ok = Preparing.retire("studio")
      {:ok, view, _html} = live(conn, "/instances")
      render_async(view)
      html = view |> element("#instance-temporary-switch") |> render_click()
      assert html =~ "This machine is retired. Tap Keep using it first."
      assert Instances.temporary?()
    end

    test "the link to a machine that says it is temporary has the box, off until ticked", %{
      conn: conn
    } do
      linked!(@off)

      File.write!(
        Instances.peers_path(),
        Jason.encode!([entry() |> Map.delete("accepts_offload")])
      )

      refute Instances.accepts_offload?("buildbox")

      sheet = fn ->
        {:ok, view, _html} = live(conn, "/instances?tab=machines&item=buildbox")
        render_async(view)
        render_click(view, "link-machine", %{"name" => "buildbox"})
        view
      end

      refute has_element?(sheet.(), "#link-copies")
      Served.learn_temporary("buildbox", ["yes"])
      view = sheet.()
      assert has_element?(view, "#link-accepts-offload:not([checked])")
      assert has_element?(view, "#link-copies", "GB free here")
      File.write!(Peer.key_path("buildbox"), "key")

      view
      |> form("#link-form", link: %{accepts_offload: "true", enabled: "false"})
      |> render_change()

      view |> form("#link-form") |> render_submit()
      refute has_element?(view, "#link-form")
      assert Instances.accepts_offload?("buildbox")
      # A form without the box changes nothing of it.
      :ok = Links.save("buildbox", link())
      assert Instances.accepts_offload?("buildbox")
      assert {"x-ontic-keeps-copies", "yes"} in Served.headers("buildbox")
      :ok = Links.save("buildbox", Map.merge(link(), %{accepts_offload: false}))
      refute Instances.accepts_offload?("buildbox")
    end

    defp link do
      File.write!(Peer.key_path("buildbox"), "key")

      %{
        name: "buildbox",
        enabled: false,
        may_call_here: true,
        may_write_here: true,
        may_ask_here: true,
        may_start_here: true,
        spillover_here: false,
        whole_machine: true,
        shared_projects: "messages",
        ssh_target: "me@buildbox",
        remote_port: "4849",
        ssh_key_path: "",
        domains: ["work", "personal"],
        key: "letmein"
      }
    end
  end

  @tag spec: "ontic.platform.temporary_machines_rest"
  test "off, as it ships, no page shows any of it, whatever was marked before", %{conn: conn} do
    shipped = Config.Reader.read!("config/config.exs", env: :prod)
    assert shipped[:ontic][:temporary_machines] == false

    linked!(@off)
    Served.learn_temporary("buildbox", ["yes"])
    TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)
    assert Instances.temporary?()
    TestEnv.put(:temporary_machines, false)
    refute Instances.temporary?()
    assert {"x-ontic-temporary", "no"} in Served.headers("buildbox")
    assert {"x-ontic-keeps-copies", "no"} in Served.headers("buildbox")
    assert {:error, "Ontic does not offer" <> _} = Copies.switch(:owner, true)

    view = open!(conn)
    assert has_element?(view, "#peer-sheet-lamp", "Online")

    for id <- ~w(teardown instance-temporary instance-copies peer-instance-buildbox-temporary),
        do: refute(has_element?(view, "##{id}"), id)

    render_click(view, "link-machine", %{"name" => "buildbox"})
    assert has_element?(view, "#link-form")
    refute has_element?(view, "#link-copies")
  end

  test "a machine on an older Ontic is asked to update, and one that stays has none", %{
    conn: conn
  } do
    linked!(@off)
    Store.update("buildbox", &put_in(&1.snapshot["protocol_version"], 19))
    view = open!(conn)
    assert has_element?(view, "#teardown-error", "buildbox runs an older Ontic.")
    refute has_element?(view, "#teardown-here")
  end

  test "it stands on the temporary machine's own page too", %{conn: conn, root: root} do
    TestEnv.put(ExternalSessions, home: root)
    TestEnv.put(Antigravity, home: Path.join(root, ".gemini"))
    TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)
    TestEnv.put(Check, name: __MODULE__.Check)
    start_supervised!({Task.Supervisor, name: __MODULE__.Tasks})
    start_supervised!({Check, name: __MODULE__.Check, callers: [self()], tasks: __MODULE__.Tasks})

    {:ok, view, _html} = live(conn, "/instances")
    render_async(view)
    assert has_element?(view, "#teardown", "No linked machine keeps its copies yet")
    view |> element("#teardown-prepare") |> render_click()
    render_async(view)
    assert Preparing.on?()
    view |> element("#teardown-stop") |> render_click()
    render_async(view)
    refute Preparing.on?()
  end

  test "a tap names only what the machine asks about, and nothing else runs" do
    TestEnv.put(Instances.Config, domains: @both, lifetime: :lasting)
    assert {:error, %{base: why}} = LinkedTeardown.run(%{"set" => "prepare"})
    assert why =~ "is not marked as a temporary machine."
    pick = %{"set" => "pick", "place" => "/srv/notes", "domain" => "work"}
    assert {:error, %{base: "That changed since." <> _}} = LinkedTeardown.run(pick)
    assert {:error, %{base: _}} = LinkedTeardown.run(%{"set" => "erase"})
    assert {:ok, %{"retired" => nil}} = LinkedTeardown.run(%{"set" => "retire"}, "studio")
    assert LinkedTeardown.parsed(%{"state" => "gone", "waits" => [], "lost" => []}) == nil
  end
end
