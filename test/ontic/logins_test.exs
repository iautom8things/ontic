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
             RemoteUsage.profiles(nil, runs, "annex")

    assert used(shown) == 31

    assert shown.signed_in == [
             %{machine: "annex", profile: "default"},
             %{machine: "mini", profile: "other"}
           ]

    sent = login("default", "work", 24, "2026-12-26T13:00:00Z")
    assert [shown] = RemoteUsage.profiles(sent, runs, "annex")
    assert used(shown) == 24
    assert RemoteUsage.profiles(sent, %{runs | profile: "else"}, "annex") == []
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
  end
end
