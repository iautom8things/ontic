defmodule OnticWeb.Peer.SettingsControllerTest do
  # The settings of this machine over a link: what the owner on the other one sees and changes,
  # and that an agent's key and a link for a part of this machine get nothing.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.linked_settings"

  alias Ontic.{Domains, FleetStub, HostCatalog, House, ImageGen, Instances, Settings}
  alias Ontic.Fleet.{Outbox, RemoteNotify}
  alias Ontic.Instances.Harnesses
  alias Ontic.Ops.Capacity.Weight
  alias OnticWeb.{LinkedReach, LinkedSettings}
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

  defp link!(domains, more \\ %{}) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    entry = Map.merge(entry, more)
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
       fn -> match?(%{profile: "acme", saved?: true}, House.pick(:work)) end},
      {%{"set" => "images", "mode" => "off"}, settings["images"]["seen"],
       fn -> Enum.all?(ImageGen.settings(), & &1.turned_off?) end},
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

  @tag spec: "ontic.web.shell.req.setup_page_frame"
  test "the snapshot says the address of this machine, when it has one, to a link that gets its setup pages" do
    assert %{"address" => nil, "capabilities" => %{"setup_pages" => true}} = snapshot(:all)

    Ontic.TestEnv.put(OnticWeb.Endpoint,
      check_origin: ["http://127.0.0.1:4848", "https://maple.example"]
    )

    assert snapshot(:all)["address"] == "https://maple.example"
    for link <- [:work, :personal, :none], do: assert(snapshot(link)["address"] == nil)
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

  test "a link for one domain that manages this machine hears of no login of the other one" do
    assert Domains.mapped_domain(Domains.snapshot(nil), {:claude, "home"}) == :personal
    :ok = House.save_pick(:personal, "claude", "home", "haiku")
    assert %{"models" => [_, personal], "logins" => logins} = settings()
    assert %{"domain" => "personal", "saved" => %{"profile" => "home"}} = personal
    home = row(logins, %{"harness" => "claude", "profile" => "home"})
    link!(["work"], %{whole_machine: true})

    body = ask(:get).resp_body
    refute body =~ "home"
    refute body =~ "personal"
    assert %{"logins" => [_ | _], "model" => model, "models" => [work]} = Jason.decode!(body)
    assert %{"domain" => "work", "saved" => nil, "choices" => [_ | _]} = work
    assert %{"start" => [%{"domain" => "work", "agents" => %{"own" => _}}]} = Jason.decode!(body)
    assert %{"saved" => false, "choices" => [_ | _]} = model

    # An older Ontic there sets one login for pictures, which counts for the domain of its link.
    assert %{"pictures" => [%{"domain" => "work"}], "images" => images} = Jason.decode!(body)
    pick = %{"set" => "images", "mode" => "custom", "harness" => "codex", "profile" => "acme"}
    assert :post |> ask(Map.put(pick, "seen", images["seen"])) |> json_response(200)
    assert %{saved: %{profile: "acme"}} = ImageGen.setting(:work)
    assert %{saved: nil} = ImageGen.setting(:personal)

    refused = [Map.put(personal, "harness", "claude")]
    tap = %{"set" => "models", "picks" => refused}
    assert %{"error" => "That is not there any more."} = :post |> ask(tap) |> json_response(422)

    tap = Map.merge(home, %{"set" => "login", "on" => false})
    assert %{"error" => "That is not there any more."} = :post |> ask(tap) |> json_response(422)
    refute profile("home")[:disabled]

    pick = %{"set" => "model", "harness" => "claude", "profile" => "acme", "model" => "haiku"}
    assert :post |> ask(Map.put(pick, "seen", model["seen"])) |> json_response(200)
    assert %{profile: "acme"} = House.pick(:work)
    assert %{profile: "home"} = House.pick(:personal)

    # The owner took the right away from a link with both domains.
    link!(["work", "personal"], %{whole_machine: false})
    assert :get |> ask() |> json_response(403) == @outside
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

  defp message!(fields) do
    now = DateTime.utc_now()

    Ontic.Repo.insert!(
      struct!(
        %Outbox{
          message_id: Ecto.UUID.generate(),
          sender_session_id: Ontic.ToolsHelpers.session!(Ontic.Agents.get("plain")).id,
          sender_name: "Cedar PM",
          sender_domain: :work,
          target_instance: "pine",
          target_ref: "cedar-pm",
          via: "messages.send",
          body: "The secret plan",
          next_attempt_at: DateTime.add(now, 300, :second),
          expires_at: DateTime.add(now, 3600, :second)
        },
        fields
      )
    )
  end

  # Two links and a key for each, as the owner made them.
  defp links!(pine) do
    entries =
      for {name, domains} <- [{"annex", ["work", "personal"]}, {"pine", pine}] do
        FleetStub.peer!(name, %{
          allowed_domains: Enum.map(domains, &String.to_existing_atom/1),
          enabled: false
        })

        %{name: name, ssh_target: "me@" <> name, allowed_domains: domains, enabled: false}
      end

    FleetStub.write_key!("annex", "operator")
    File.write!(Instances.peers_path(), Jason.encode!(entries))
  end

  test "the owner retries and cancels the messages that wait here, and ends a watch" do
    links!(["work"])
    [late, extra] = for _ <- 1..2, do: message!(%{})
    held = message!(%{next_attempt_at: nil})
    session = Ontic.ToolsHelpers.session!(Ontic.Agents.get("plain"))
    {:ok, watch} = RemoteNotify.register("pine", "bw-far-1", session, "running")

    read = ask(:get)
    refute read.resp_body =~ "The secret plan"
    refute read.resp_body =~ "me@"
    assert %{"reach" => %{"messages" => messages, "watches" => [_]}} = json_response(read, 200)
    assert Enum.sort(for m <- messages, do: m["id"]) == Enum.sort([late.id, extra.id, held.id])

    assert :post |> ask(%{"set" => "retry", "id" => late.id}) |> json_response(200)
    assert DateTime.compare(reload(late).next_attempt_at, DateTime.utc_now()) != :gt

    assert %{"error" => "This message needs approval" <> _} =
             :post |> ask(%{"set" => "retry", "id" => held.id}) |> json_response(422)

    assert :post |> ask(%{"set" => "cancel", "id" => extra.id}) |> json_response(200)
    assert %{status: :failed, last_error: "Cancelled by owner."} = reload(extra)
    again = :post |> ask(%{"set" => "cancel", "id" => extra.id}) |> json_response(422)
    assert again == %{"error" => "That message is no longer queued."}

    tap = %{"set" => "unwatch", "peer" => "pine", "ref" => "bw-far-1"}
    assert %{"reach" => %{"watches" => []}} = :post |> ask(tap) |> json_response(200)
    assert reload(watch).status == :cancelled
  end

  test "why a message waits crosses without the address and the paths in it" do
    links!(["work"])
    unreached = "Ontic could not reach pine: "

    for {stored, told} <- [
          {unreached <> "Load key /srv/made-up/link_key: Permission denied",
           "Ontic could not reach pine."},
          {unreached <> "Connection closed by 192.0.2.7 port 22", "Ontic could not reach pine."},
          {unreached <> "pine did not answer in time.",
           unreached <> "pine did not answer in time."},
          {"pine could not read /srv/made-up/notes.md.", "pine could not read notes.md."},
          {nil, nil}
        ] do
      %{id: id} = message!(%{last_error: stored})
      assert %{"last_error" => ^told} = row(settings()["reach"]["messages"], %{"id" => id})
    end
  end

  defp reload(row), do: Ontic.Repo.get!(row.__struct__, row.id)

  test "the owner unlinks a machine here and takes it back" do
    links!(["work"])
    path = Instances.peers_path()
    # Undo brings the whole entry back, also what this Ontic does not know of it.
    [annex, entry] = path |> File.read!() |> Jason.decode!()
    entry = Map.put(entry, "shared_projects", "files")
    File.write!(path, Jason.encode!([annex, entry]))
    key = Ontic.Fleet.Peer.key_path("pine")
    pine = &row(&1["reach"]["links"], %{"name" => "pine"})
    assert %{"domains" => ["work"], "you" => false, "seen" => seen} = pine.(settings())
    # The one that asks, by its name in this machine's list.
    assert %{"you" => true} = row(settings()["reach"]["links"], %{"name" => "annex"})

    tap = %{"set" => "unlink", "name" => "pine"}
    assert :post |> ask(Map.put(tap, "seen", "old")) |> json_response(422) == @stale
    assert File.exists?(key)

    assert :post |> ask(Map.put(tap, "seen", seen)) |> json_response(200)
    refute File.exists?(key)
    refute File.read!(Instances.peers_path()) =~ "pine"

    assert :post |> ask(%{"set" => "relink", "name" => "pine"}) |> json_response(200)
    assert File.read!(key) == "key-for-pine"
    assert path |> File.read!() |> Jason.decode!() |> row(%{"name" => "pine"}) == entry

    # It stands again, so there is nothing to take back.
    assert %{"error" => _} =
             :post |> ask(%{"set" => "relink", "name" => "pine"}) |> json_response(422)
  end

  test "a link for one domain hears of and changes nothing the other one has a part in" do
    links!(["work", "personal"])
    FleetStub.peer!("oak", %{allowed_domains: [:work], enabled: false})
    [work, home] = for domain <- [:work, :personal], do: message!(%{sender_domain: domain})

    assert %{"links" => [%{"name" => "oak"}], "messages" => [%{"id" => id}]} =
             LinkedReach.answer(:work, "annex")

    assert id == work.id
    pine = Enum.find(LinkedReach.answer(nil, "annex")["links"], &(&1["name"] == "pine"))

    for tap <- [
          %{"set" => "cancel", "id" => home.id},
          %{"set" => "retry", "id" => home.id},
          %{"set" => "unlink", "name" => "pine", "seen" => pine["seen"]}
        ] do
      assert {:error, _why} = LinkedSettings.run(tap, :work)
    end

    assert reload(home).status == :queued
    assert File.exists?(Ontic.Fleet.Peer.key_path("pine"))

    assert :ok =
             LinkedSettings.run(%{pine | "seen" => pine["seen"]} |> Map.put("set", "unlink"), nil)

    assert {:error, _why} = LinkedSettings.run(%{"set" => "relink", "name" => "pine"}, :work)
    refute File.exists?(Ontic.Fleet.Peer.key_path("pine"))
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
