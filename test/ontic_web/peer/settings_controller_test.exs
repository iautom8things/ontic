defmodule OnticWeb.Peer.SettingsControllerTest do
  # The settings of this machine over a link: what the owner on the other one sees and changes,
  # and that an agent's key and a link for a part of this machine get nothing.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.linked_settings"

  alias Ontic.{Domains, FleetStub, HostCatalog, House, ImageGen, Instances, Settings}
  alias Ontic.Instances.Harnesses
  alias Ontic.Ops.Capacity.Weight
  alias OnticWeb.Peer.ReadController

  @path "/peer/v1/operator/settings"
  @outside %{"error" => "Nothing by that name is shared with your machine."}
  @stale %{"error" => "That changed since. Look at it again."}

  setup do
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    root = Ontic.TestTmp.dir!("linked-settings-registry")

    for {harness, names} <- [claude: ~w(acme home), codex: ~w(acme home)] do
      dir = Path.join(root, "#{harness}-profiles")
      File.mkdir_p!(dir)
      profiles = Map.new(names, &{&1, %{"config_dir" => Path.join(root, "#{harness}-#{&1}")}})
      File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"profiles" => profiles}))
    end

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)

    HostCatalog.put_for_test(%{
      installed: %{claude: true, codex: true, antigravity: false, grok: false},
      profiles: %{claude: ~w(acme home), codex: ~w(acme home)}
    })

    for harness <- [:claude, :codex], {name, domain} <- [{"acme", :work}, {"home", :personal}] do
      {:ok, _row} = Domains.set_profile_domain(:owner, {harness, name}, domain)
    end

    link!(["work", "personal"])
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!(if domains, do: [entry], else: []))
    File.chmod!(path, 0o600)
  end

  defp ask(method, params \\ %{}, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, method, @path, params)
  end

  defp settings, do: :get |> ask() |> json_response(200)

  defp row(rows, wanted),
    do: Enum.find(rows, &(Map.take(&1, Map.keys(wanted)) == wanted))

  # One tap for each switch, with the part it names and what must stand here after it.
  defp taps(settings) do
    login = %{"harness" => "claude", "profile" => "home"}
    program = %{"harness" => "codex"}
    of_login = row(settings["logins"], login)["seen"]

    [
      {%{"set" => "limits", "values" => %{"worker_cap" => 3}}, settings["limits"]["seen"],
       fn -> Settings.limit(:worker_cap) == 3 end},
      {Map.merge(program, %{"set" => "program", "on" => false}),
       row(settings["programs"], program)["seen"], fn -> Harnesses.off?(:codex) end},
      {Map.merge(login, %{"set" => "login", "on" => false}), of_login,
       fn -> profile("home")[:disabled] == true end},
      {Map.merge(login, %{"set" => "note", "note" => "For the weekend"}), of_login,
       fn -> profile("home")[:note] == "For the weekend" end},
      {Map.merge(login, %{"set" => "mark", "domain" => "work"}), of_login,
       fn -> profile("home")[:domain] == :work end},
      {%{"set" => "model", "harness" => "claude", "profile" => "acme", "model" => "haiku"},
       settings["model"]["seen"],
       fn -> match?(%{profile: "acme", saved?: true}, House.pick()) end},
      {%{"set" => "images", "mode" => "off"}, settings["images"]["seen"],
       fn -> ImageGen.setting().mode == :off end},
      {%{"set" => "weight", "weight" => "beefy"}, settings["weight"]["seen"],
       fn -> Weight.saved() == :beefy end}
    ]
  end

  defp profile(name) do
    Ontic.Repo.get_by(Ontic.Domains.ProfileDomain, harness: :claude, profile: name)
    |> Map.from_struct()
  end

  test "a link that sees all of this machine reads every setting" do
    assert %{"limits" => limits, "programs" => programs, "logins" => logins} = all = settings()
    assert limits["values"]["worker_cap"] == Settings.limit(:worker_cap)
    assert %{"on" => true, "installed" => true} = row(programs, %{"harness" => "claude"})
    home = row(logins, %{"harness" => "claude", "profile" => "home"})
    assert %{"domain" => "personal", "on" => true, "note" => nil} = home
    assert all["model"]["choices"] != []
    assert %{"mode" => "auto", "choices" => [_ | _]} = all["images"]
    assert all["weight"]["weight"] == "automatic"
    assert %{"capabilities" => %{"settings" => true}} = snapshot(:all)
  end

  defp snapshot(link), do: ReadController.build_snapshot(DateTime.utc_now(), :all, link)

  test "each switch does what it says, and refuses a page that saw another value" do
    for index <- 0..7 do
      {params, seen, done?} = settings() |> taps() |> Enum.at(index)
      refute done?.(), params["set"]

      for old <- ["old", nil],
          do: assert(:post |> ask(Map.put(params, "seen", old)) |> json_response(422) == @stale)

      refute done?.(), params["set"]
      params = Map.put(params, "seen", seen)
      assert %{"limits" => _} = :post |> ask(params) |> json_response(200)
      assert done?.(), params["set"]
      # The same tap again names what no longer stands there.
      assert :post |> ask(params) |> json_response(422) == @stale
    end
  end

  test "an agent's key and a link for a part of this machine get nothing from any switch" do
    taps = taps(settings())

    # This machine has work and personal projects, so a link for one sees a part of it.
    for {domains, key} <- [
          {["work"], "operator"},
          {["personal"], "operator"},
          {nil, "operator"},
          {["work", "personal"], "agent_work"}
        ] do
      link!(domains)
      read = ask(:get, %{}, key)
      assert read.status in [401, 403]
      refute read.resp_body =~ "acme"
      if key == "operator" and domains, do: assert(json_response(read, 403) == @outside)

      for {params, seen, done?} <- taps do
        conn = ask(:post, Map.put(params, "seen", seen), key)
        assert conn.status in [401, 403], params["set"]
        refute done?.(), params["set"]
      end
    end

    for link <- [:work, :personal, :none],
        do: assert(%{"capabilities" => %{"settings" => false}} = snapshot(link))
  end

  test "a login's mark goes with its account, and says how many sessions are open on it" do
    for status <- [:idle, :running, :ended] do
      Ontic.ToolsHelpers.session!(Ontic.Agents.get("plain"), %{
        harness: :claude,
        profile: "home",
        domain: :personal,
        status: status
      })
    end

    home = %{"harness" => "claude", "profile" => "home"}
    assert %{"marks" => true, "logins" => logins} = settings()
    assert %{"running" => 2, "domain" => "personal", "seen" => seen} = row(logins, home)
    assert %{"running" => 0} = row(logins, %{"harness" => "codex", "profile" => "home"})

    tap = Map.merge(home, %{"set" => "mark", "domain" => "work", "seen" => seen})
    assert %{"logins" => logins} = :post |> ask(tap) |> json_response(200)
    assert %{"running" => 2, "domain" => "work"} = row(logins, home)
    assert %{"domain" => "personal"} = row(logins, %{"harness" => "codex", "profile" => "home"})
  end

  test "a link for one domain marks no login, also where it changes the other settings" do
    config = Ontic.Env.get(Ontic.Instances.Config, [])
    Ontic.TestEnv.put(Ontic.Instances.Config, Keyword.put(config, :domains, [:work]))
    login = %{"harness" => "claude", "profile" => "acme"}

    for only <- [:work, nil] do
      assert %{"marks" => false, "logins" => logins} = OnticWeb.LinkedSettings.answer(only)

      tap =
        Map.merge(login, %{
          "set" => "mark",
          "domain" => "personal",
          "seen" =>
            Enum.find(logins, &(&1["harness"] == :claude and &1["profile"] == "acme"))["seen"]
        })

      assert {:error, "That is changed on " <> _} = OnticWeb.LinkedSettings.run(tap, only)
    end

    assert profile("acme")[:domain] == :work
  end

  test "a change stands in the history as the owner's" do
    seen = settings()["limits"]["seen"]
    tap = %{"set" => "limits", "values" => %{"worker_cap" => 3}, "seen" => seen}
    assert %{"limits" => _} = :post |> ask(tap) |> json_response(200)
    revision = Settings.current(:workspace)
    assert %{actor_kind: :owner} = Ontic.Repo.get!(Ontic.Ledger.Change, revision.change_id)
  end

  test "a made-up tap changes nothing" do
    all = settings()
    login = %{"harness" => "claude", "profile" => "gone", "seen" => "x"}

    for params <- [
          %{},
          %{"set" => "theme", "seen" => "x"},
          %{"set" => "domain", "harness" => "claude", "profile" => "home", "domain" => "work"},
          %{
            "set" => "limits",
            "seen" => all["limits"]["seen"],
            "values" => %{"worker_cap" => -1}
          },
          %{"set" => "weight", "seen" => all["weight"]["seen"], "weight" => "huge"},
          %{"set" => "images", "seen" => all["images"]["seen"], "mode" => "custom"},
          Map.merge(login, %{"set" => "login", "on" => false}),
          Map.merge(login, %{"set" => "note", "note" => "x"})
        ] do
      assert %{"error" => "" <> _} = :post |> ask(params) |> json_response(422)
    end

    assert settings() == all
  end
end
