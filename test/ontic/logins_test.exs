defmodule Ontic.LoginsTest do
  # Usage follows the account, whatever its profile is called on each machine.
  use Ontic.DataCase, async: true

  @moduletag :ops

  alias Ontic.{HostCatalog, Logins}
  alias Ontic.Fleet.Store

  @spec_id "ontic.platform.account_usage"

  setup do
    Ontic.FleetStub.use_stub!()
    Ontic.TestEnv.put(Ontic.Instances.Config, name: "home")
    :ok
  end

  defp measured!(rows) do
    file = Path.join(Ontic.TestTmp.dir!("agent-usage"), "out.json")
    File.write!(file, Jason.encode!(rows))
    bin = Path.expand("../support/bin/agent-usage", __DIR__)
    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", file}])
  end

  defp row(profile, used, at),
    do: %{
      "tool" => "claude",
      "profile" => profile,
      "window" => "7d",
      "state" => "ok",
      "used_percent" => used,
      "cache_fetched_at" => at
    }

  defp accounts!(accounts) do
    HostCatalog.put_for_test(%{
      profiles: %{claude: Map.keys(accounts)},
      accounts:
        Map.new(accounts, fn {profile, {key, since}} ->
          account = %{signed_in?: true, name: key, key: key, since: since}
          {{:claude, profile}, Map.put(account, :at, DateTime.utc_now())}
        end)
    })
  end

  defp annex!(logins) do
    Ontic.FleetStub.peer!("annex", %{status: :online, snapshot: %{"logins" => logins}})
  end

  defp login(profile, key, used, at),
    do: %{
      "harness" => "claude",
      "profile" => profile,
      "key" => key,
      "account" => key,
      "fetched_at" => at,
      "windows" => [%{"window" => "7d", "state" => "ok", "used" => used}],
      "extra" => []
    }

  defp shown do
    [%{profiles: profiles}] = Logins.windows(only: [:claude])
    Map.new(profiles, &{&1.profile, &1})
  end

  defp used(%{windows: [%{used: used}]}), do: used
  defp used(%{windows: []}), do: nil

  @tag spec: ["ontic.harness.claude.req.usage_windows", "ontic.platform.enabled_harnesses"]
  test "a program that is off or not installed is in no list, here or for a linked machine" do
    measured!([row("work", 40, "2026-12-28T10:00:00Z")])
    now = DateTime.utc_now()

    HostCatalog.put_for_test(%{
      installed: %{claude: true, codex: true, antigravity: true, grok: false},
      profiles: %{claude: ["work"], codex: ["work"], grok: ["home"]},
      accounts: %{{:codex, "work"} => %{signed_in?: true, name: "a", key: "k", at: now}}
    })

    listed = fn -> Enum.map(Logins.windows(), & &1.harness) end
    told = fn -> nil |> Ontic.Domains.snapshot() |> Logins.to_json(fn _ -> true end) end
    assert listed.() == [:claude, :codex, :antigravity]
    assert Enum.any?(told.(), &(&1["harness"] == :codex))

    :ok = Ontic.Instances.Harnesses.set(:owner, :codex, false)
    assert listed.() == [:claude, :antigravity]
    assert Enum.uniq(Enum.map(told.(), & &1["harness"])) == [:claude]

    # A thread that runs on it still reads its own login.
    assert [%{harness: :codex}] = Logins.windows(only: [:codex])
  end

  @tag spec: @spec_id
  test "the same account shows the newest reading, and the same profile name proves nothing" do
    measured!([
      row("mine", 10, "2026-12-26T10:00:00Z"),
      row("default", 91, "2026-12-26T10:00:00Z")
    ])

    accounts!(%{"mine" => {"work", nil}, "default" => {"personal", nil}})
    annex!([login("default", "work", 23, "2026-12-26T11:00:00Z")])

    assert %{"mine" => mine, "default" => default} = shown()
    assert used(mine) == 23

    assert mine.signed_in == [
             %{machine: "home", profile: "mine"},
             %{machine: "annex", profile: "default"}
           ]

    assert used(default) == 91
    assert default.signed_in == [%{machine: "home", profile: "default"}]

    # An older reading there never replaces the one here.
    annex!([login("default", "work", 5, "2026-12-26T09:00:00Z")])
    assert used(shown()["mine"]) == 10

    # A machine the owner switched off says nothing.
    annex!([login("default", "work", 23, "2026-12-26T11:00:00Z")])
    Store.update("annex", &%{&1 | enabled: false})
    assert used(shown()["mine"]) == 10
  end

  @tag spec: @spec_id
  test "a login with no known account matches nothing, and one measured only there still shows" do
    measured!([row("odd", 40, "2026-12-26T10:00:00Z")])
    accounts!(%{"odd" => {nil, nil}, "mine" => {"work", nil}, "quiet" => {"other", nil}})

    annex!([
      login("odd", nil, 99, "2026-12-26T12:00:00Z"),
      login("default", "work", 23, "2026-12-26T11:00:00Z")
    ])

    shown = shown()
    assert used(shown["odd"]) == 40
    assert used(shown["mine"]) == 23
    assert shown["mine"].error == nil
    refute shown["quiet"]
  end

  @tag spec: "ontic.web.shell.req.ring_machine"
  test "an account under two profiles is one reading, and an unknown account is never matched" do
    reading = &%{harness: &1, profile: &2, key: &3}

    readings = [
      reading.(:claude, "default", "a"),
      reading.(:claude, "named", "a"),
      reading.(:claude, "second", "b"),
      reading.(:claude, "odd", nil),
      reading.(:claude, "strange", nil),
      reading.(:codex, "default", "a")
    ]

    names = &Enum.map(Logins.one_reading_each(readings, &1), fn r -> {r.harness, r.profile} end)
    rest = [claude: "second", claude: "odd", claude: "strange", codex: "default"]
    assert names.(nil) == [{:claude, "named"} | rest]
    assert names.({:claude, "default"}) == [{:claude, "default"} | rest]
    assert names.({:claude, "second"}) == [{:claude, "named"} | rest]

    # Antigravity's one login under its old and its new name, with and without an account.
    for key <- ["g", nil] do
      two = [reading.(:antigravity, "personal", nil), reading.(:antigravity, "default", key)]
      assert [_one] = Logins.one_reading_each(two)
      assert [_one] = Logins.one_reading_each(two, {:antigravity, "personal"})
    end
  end

  @tag spec: "ontic.web.shell.req.ring_machine"
  test "a linked machine's account under two profiles is one login under every focus" do
    alias OnticWeb.ThreadLive.RemoteUsage
    at = "2026-12-26T10:00:00Z"

    annex!([
      "default" |> login("a", 10, at) |> Map.put("domain", "work"),
      "named" |> login("a", 10, at) |> Map.put("domain", "personal"),
      "second" |> login("b", 20, at) |> Map.put("domain", "work")
    ])

    names = &Enum.map(RemoteUsage.profiles(nil, &1, "annex", &2), fn p -> p.profile end)
    assert names.(nil, :all) == ~w(named second)
    assert names.(nil, :work) == ~w(default second)
    assert names.(nil, :personal) == ~w(named)

    runs = %{harness: :claude, profile: "default"}
    assert names.(runs, :all) == ~w(default second)

    assert %{signed_in: [%{profile: "default"}, %{profile: "named"}]} =
             nil |> RemoteUsage.profiles(runs, "annex", :all) |> hd()
  end

  @tag spec: @spec_id
  test "numbers read before the profile changed its account are not the new account's" do
    measured!([row("mine", 91, "2026-12-26T10:00:00Z")])
    accounts!(%{"mine" => {"work", ~U[2026-12-26 10:30:00Z]}})
    assert %{"mine" => %{windows: [], error: "No limits reported"}} = shown()

    annex!([login("default", "work", 23, "2026-12-26T09:00:00Z")])
    assert used(shown()["mine"]) == 23
  end

  @tag spec: @spec_id
  test "between a new sign-in and the CLI's answer a profile has no account and no numbers" do
    root = Ontic.TestTmp.dir!("logins")
    home = Path.join(root, "mine")
    File.mkdir_p!(home)
    File.mkdir_p!(Path.join(root, "claude-profiles"))
    config = Jason.encode!(%{profiles: %{"mine" => %{"config_dir" => home}}})
    File.write!(Path.join(root, "claude-profiles/config.json"), config)
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root)
    measured!([row("mine", 91, "2026-12-26T10:00:00Z")])
    accounts!(%{"mine" => {"work", nil}})
    [measured] = Ontic.Usage.windows(only: [:claude])

    assert %{key: "work", usage: %{}} =
             [measured] |> Logins.here() |> Enum.find(&(&1.profile == "mine"))

    File.write!(Path.join(home, ".credentials.json"), "")

    assert %{key: nil, account: nil, usage: nil} =
             [measured] |> Logins.here() |> Enum.find(&(&1.profile == "mine"))
  end

  @tag spec: "ontic.web.threads.req.remote_thread_usage"
  test "a linked thread shows its account's newest numbers, whichever machine read them" do
    alias OnticWeb.ThreadLive.RemoteUsage
    runs = %{harness: :claude, profile: "default"}
    annex!([login("default", "work", 23, "2026-12-26T10:00:00Z")])

    Ontic.FleetStub.peer!("mini", %{
      status: :online,
      snapshot: %{
        "logins" => [
          login("other", "work", 31, "2026-12-26T11:00:00Z"),
          login("default", "personal", 91, "2026-12-26T12:00:00Z")
        ]
      }
    })

    assert [%{machine: "annex", account: "work"} = shown] =
             RemoteUsage.profiles(nil, runs, "annex", :all)

    assert used(shown) == 31

    assert shown.signed_in == [
             %{machine: "annex", profile: "default"},
             %{machine: "mini", profile: "other"}
           ]

    sent = login("default", "work", 24, "2026-12-26T13:00:00Z")
    assert [shown] = RemoteUsage.profiles(sent, runs, "annex", :all)
    assert used(shown) == 24

    # Another login than the thread's says nothing about it.
    else_runs = %{runs | profile: "else"}
    assert [shown] = logins = RemoteUsage.profiles(sent, else_runs, "annex", :all)
    assert used(shown) == 31
    assert RemoteUsage.own(logins, else_runs) == []
  end

  @tag spec: "ontic.web.shell.req.ring_machine"
  test "a linked machine gives all its logins under the focus, the thread's own first" do
    alias OnticWeb.ThreadLive.RemoteUsage
    at = "2026-12-26T10:00:00Z"
    quiet = "quiet" |> login("d", 1, at) |> Map.delete("windows")

    annex!([
      "one" |> login("a", 10, at) |> Map.put("domain", "work"),
      "two" |> login("b", 20, at) |> Map.put("domain", "personal"),
      "three" |> login("c", 30, at) |> Map.put("domain", "work"),
      quiet
    ])

    names = &Enum.map(RemoteUsage.profiles(nil, &1, "annex", &2), fn p -> p.profile end)
    runs = %{harness: :claude, profile: "two"}
    assert names.(nil, :all) == ~w(one two three quiet)
    assert names.(runs, :all) == ~w(two one three quiet)

    # One with no numbers has no ring and stays in the panel.
    all = RemoteUsage.profiles(nil, runs, "annex", :all)
    assert %{error: "No limits reported", windows: []} = List.last(all)
    assert length(OnticWeb.Inspector.ring_profiles(all)) == 3
    # The open thread's login shows under any focus, and the others only under theirs.
    # "quiet" has no mark, which counts as work.
    assert names.(runs, :work) == ~w(two one three quiet)
    assert names.(nil, :personal) == ~w(two)

    assert [%{profile: "two"}] =
             nil |> RemoteUsage.profiles(runs, "annex", :all) |> RemoteUsage.own(runs)

    assert RemoteUsage.profiles(nil, runs, "depot", :all) == []
  end

  @tag spec: "ontic.web.shell.req.ring_machine"
  test "a linked machine's used-up window reads as idle once its reset has passed" do
    window = &%{"window" => "5h", "state" => "blocked", "used" => 100, "ends_at" => &1}
    at = &(DateTime.utc_now() |> DateTime.add(&1, :hour) |> DateTime.to_iso8601())

    annex!([
      "past" |> login("a", 1, at.(-9)) |> Map.put("windows", [window.(at.(-1))]),
      "next" |> login("b", 1, at.(-9)) |> Map.put("windows", [window.(at.(1))])
    ])

    assert [%{usage: %{windows: [past]}}, %{usage: %{windows: [next]}}] = Logins.linked()
    assert %{state: :inactive, ends_at: nil} = past
    assert %{state: :blocked, used: 100} = next
  end

  @tag spec: "ontic.web.shell.req.linked_usage"
  test "everywhere shows each account once, and two machines' unknown defaults apart" do
    at = "2026-12-28T10:00:00Z"
    measured!([row("work", 40, at), row("side", 40, at), row("default", 7, at)])
    accounts!(%{"work" => {"a", nil}, "side" => {"a", nil}, "default" => {nil, nil}})

    annex!([
      login("team", "a", 40, at),
      login("ci", "b", 57, at),
      login("ci-old", "b", 30, "2026-12-27T10:00:00Z"),
      login("default", nil, 12, at),
      %{login("build", "g", 18, at) | "harness" => "grok"}
    ])

    # The picked login stays where its account has two here, and the newest reading counts.
    shown =
      for %{profiles: profiles} <-
            Logins.everywhere(Logins.windows(only: [:claude]), {:claude, "side"}),
          p <- profiles,
          do: {p.harness, p.profile, p[:machine], used(p)}

    assert Enum.sort(shown) == [
             {:claude, "ci", "annex", 57},
             {:claude, "default", nil, 7},
             {:claude, "default", "annex", 12},
             {:claude, "side", nil, 40},
             {:grok, "build", "annex", 18}
           ]
  end

  @tag spec: @spec_id
  test "a used-up window crosses with the share of it that has gone" do
    window = %{
      "window" => "7d",
      "state" => "blocked",
      "used" => 100.0,
      "elapsed" => 59.5,
      "ends_at" => DateTime.add(DateTime.utc_now(), 3, :day)
    }

    login = %{"harness" => "antigravity", "profile" => "default", "windows" => [window]}

    crossed =
      login
      |> Jason.encode!()
      |> Jason.decode!()
      |> Logins.from_json("home")
      |> Logins.login_json()
      |> Jason.encode!()
      |> Jason.decode!()
      |> Logins.from_json("away")

    assert %{usage: %{windows: [%{state: :blocked, elapsed: 59.5}]}} = crossed
  end

  @tag spec: @spec_id
  test "a login crosses as its account and numbers, with no words of a failed window" do
    window = %{
      window: "7d",
      limit: "default",
      state: :error,
      used: nil,
      elapsed: nil,
      ends_at: nil,
      fetched_at: nil,
      detail: "secret words"
    }

    login = %{
      machine: "home",
      harness: :claude,
      profile: "mine",
      domain: :work,
      key: "k",
      account: "a",
      usage: %{fetched_at: ~U[2026-12-26 10:00:00Z], windows: [window], extra: []}
    }

    json = login |> Logins.login_json() |> Jason.encode!()
    refute json =~ "secret"

    assert %{key: "k", machine: "home"} =
             back = json |> Jason.decode!() |> Logins.from_json("home")

    assert %{fetched_at: ~U[2026-12-26 10:00:00Z], windows: [%{state: :error}]} = back.usage
    refute Logins.from_json(%{"harness" => "nope", "profile" => "x"}, "home")

    # An older release may send the organization a login gets for itself.
    for {sent, shown} <- [
          {"sam@example.test, sam@example.test's Organization", "sam@example.test"},
          {"sam@example.test, Acme", "sam@example.test, Acme"},
          {nil, nil}
        ] do
      json = %{"harness" => "claude", "profile" => "mine", "account" => sent}
      assert %{account: ^shown} = Logins.from_json(json, "home")
    end
  end
end
