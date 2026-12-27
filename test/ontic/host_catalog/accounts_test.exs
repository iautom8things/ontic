defmodule Ontic.HostCatalog.AccountsTest do
  # Who each profile is signed in as, from fake CLIs that answer as the real
  # ones do.
  use ExUnit.Case, async: true

  @moduletag :ops

  alias Ontic.HostCatalog
  alias Ontic.HostCatalog.Accounts

  setup do
    Ontic.TestEnv.mark_async()
    dir = Ontic.TestTmp.dir!("accounts")

    Ontic.TestEnv.put(Ontic.Instances.Config,
      seed_set: :starter,
      enabled_harnesses: [:claude, :codex]
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: dir)
    Ontic.TestEnv.put(Accounts, ask: true)
    %{dir: dir}
  end

  defp cli!(dir, name, script) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> script)
    File.chmod!(path, 0o755)
    path
  end

  defp registry!(dir, profiles) do
    File.mkdir_p!(Path.join(dir, "claude-profiles"))

    File.write!(
      Path.join(dir, "claude-profiles/config.json"),
      Jason.encode!(%{profiles: profiles})
    )
  end

  # Signed in for the home that ends in "in", as Claude answers: JSON on both, exit 1 without a login.
  defp claude!(dir) do
    cli!(dir, "claude", """
    [ "$*" = "auth status --json" ] || exit 9
    case "$CLAUDE_CONFIG_DIR" in
      */in) echo '{"loggedIn": true, "email": "sam@example.test", "orgId": "org-1", "orgName": "Acme"}' ;;
      */odd) echo 'not json' ;;
      *) echo '{"loggedIn": false}'; exit 1 ;;
    esac
    """)
  end

  @tag spec: "ontic.platform.profile_accounts"
  test "a login has its account, none reads signed out, and what a CLI cannot say stays unknown",
       %{dir: dir} do
    Ontic.TestEnv.put(Ontic.Runtime.Executables, claude: claude!(dir))
    for name <- ~w(in out odd keyed), do: File.mkdir_p!(Path.join(dir, name))
    home = &%{"config_dir" => Path.join(dir, &1)}

    registry!(dir, %{
      "in" => home.("in"),
      "out" => home.("out"),
      "odd" => home.("odd"),
      "unmade" => home.("unmade"),
      "keyed" => Map.put(home.("keyed"), "env", %{"SOME_KEY" => "x"})
    })

    accounts = Accounts.read(%{claude: ~w(in out odd unmade keyed)}, %{})

    assert %{signed_in?: true, name: "sam@example.test, Acme", key: key} =
             accounts[{:claude, "in"}]

    assert is_binary(key)
    refute key =~ "sam"
    assert %{signed_in?: false, name: nil} = accounts[{:claude, "out"}]
    assert %{signed_in?: false, name: nil} = accounts[{:claude, "unmade"}]
    assert map_size(accounts) == 3

    host = %{accounts: accounts}
    assert HostCatalog.signed_out?(host, :claude, "out")
    refute HostCatalog.signed_out?(host, :claude, "in")
    refute HostCatalog.signed_out?(host, :claude, "odd")
  end

  @tag spec: "ontic.platform.profile_accounts"
  test "Codex answers over its app server", %{dir: dir} do
    codex =
      cli!(dir, "codex", """
      [ "$1" = app-server ] || exit 9
      read -r _; echo '{"id":1,"result":{}}'
      read -r _; read -r _
      echo '{"id":2,"result":{"account":{"type":"chatgpt","email":"sam@example.test","workspaceName":"Acme"},"workspaceRouting":{"chatgptAccountId":"ws-1"},"requiresOpenaiAuth":true}}'
      read -r _
      """)

    assert {:ok, result} = Ontic.Harness.Models.Refresh.account(codex, [])
    assert {:ok, true, "sam@example.test, Acme", key} = Accounts.codex(result)
    assert is_binary(key)

    assert Accounts.codex(%{"account" => nil, "requiresOpenaiAuth" => true}) ==
             {:ok, false, nil, nil}

    assert Accounts.codex(%{"account" => nil, "requiresOpenaiAuth" => false}) == :unknown
  end

  @tag spec: "ontic.platform.profile_accounts"
  test "a login holds for half an hour, and no login is asked again at every scan" do
    ago = &DateTime.add(DateTime.utc_now(), -&1, :minute)

    known = %{
      {:claude, "fresh"} => %{signed_in?: true, name: "fresh", at: ago.(5)},
      {:claude, "old"} => %{signed_in?: true, name: "old", at: ago.(31)},
      {:claude, "out"} => %{signed_in?: false, name: nil, at: ago.(1)},
      {:claude, "removed"} => %{signed_in?: true, name: "removed", at: ago.(1)}
    }

    test = self()

    ask = fn {_harness, name} ->
      send(test, {:asked, name})
      {:ok, true, "again", "key"}
    end

    accounts = Accounts.read(%{claude: ~w(fresh old out)}, known, ask)
    assert_received {:asked, "old"}
    assert_received {:asked, "out"}
    refute_received {:asked, "fresh"}

    assert Map.new(accounts, fn {{_h, name}, account} -> {name, account.name} end) ==
             %{"fresh" => "fresh", "old" => "again", "out" => "again"}
  end

  @tag spec: "ontic.platform.profile_accounts"
  test "the harness, the email and the organization make the account, and without all of them it has no key" do
    claude = &Map.merge(%{"loggedIn" => true, "email" => "sam@example.test", "orgId" => "a"}, &1)
    key = fn {:ok, true, _name, key} -> key end
    base = key.(Accounts.claude(claude.(%{})))

    assert key.(Accounts.claude(claude.(%{"email" => "Sam@example.test", "orgName" => "New"}))) ==
             base

    assert key.(Accounts.claude(claude.(%{"orgId" => "b"}))) != base
    assert key.(Accounts.claude(claude.(%{"email" => "kim@example.test"}))) != base
    assert key.(Accounts.claude(claude.(%{"orgId" => nil, "orgName" => "Acme"}))) == nil

    codex = %{
      "account" => %{"type" => "chatgpt", "email" => "sam@example.test"},
      "workspaceRouting" => %{"chatgptAccountId" => "a"}
    }

    assert key.(Accounts.codex(codex)) not in [nil, base]
    assert key.(Accounts.codex(Map.delete(codex, "workspaceRouting"))) == nil
    assert {:ok, true, nil, nil} = Accounts.codex(%{"account" => %{"type" => "apiKey"}})
  end

  @tag spec: "ontic.platform.profile_accounts"
  test "an organization that only repeats its owner is left out, and the key stays the same" do
    sam = "sam@example.test"

    claude = fn email, org ->
      status = %{"loggedIn" => true, "email" => email, "orgName" => org, "orgId" => "a"}
      {:ok, true, name, key} = Accounts.claude(status)
      {name, key}
    end

    codex = fn email, org ->
      account = %{"type" => "chatgpt", "email" => email, "workspaceName" => org}
      routing = %{"chatgptAccountId" => "a"}

      {:ok, true, name, key} =
        Accounts.codex(%{"account" => account, "workspaceRouting" => routing})

      {name, key}
    end

    for read <- [claude, codex] do
      {^sam, key} = read.(sam, nil)

      for own <- [sam, "SAM@Example.test's Organization", "Personal", "Personal workspace"],
          do: assert(read.(sam, own) == {sam, key})

      for org <- ["Acme", "Acme, Inc.", "Personal Finance"] do
        name = sam <> ", " <> org
        assert read.(sam, org) == {name, key}
        assert Accounts.clean(name) == name
        assert Accounts.short(name) == org
      end

      # With no email the organization is all there is to say.
      for email <- [nil, ""], org <- ["Acme, Inc.", "Personal"] do
        assert {^org, nil} = read.(email, org)
        assert Accounts.clean(org) == org
        assert Accounts.short(org) == org
      end
    end

    assert Accounts.short(sam) == sam
    assert Accounts.clean(nil) == nil
    assert Accounts.short(nil) == nil
  end

  @tag spec: "ontic.platform.profile_accounts"
  test "a login file that changed is asked again, and a changed account says since when", %{
    dir: dir
  } do
    home = Path.join(dir, "in")
    File.mkdir_p!(home)
    registry!(dir, %{"in" => %{"config_dir" => home}})
    login = Path.join(home, ".credentials.json")
    now = DateTime.utc_now()
    old = %{signed_in?: true, name: "a", key: "a", at: DateTime.add(now, -30), since: nil}
    before = %{{:claude, "in"} => old}
    ask = fn _pair -> {:ok, true, "b", "b"} end

    File.write!(login, "")
    File.touch!(login, DateTime.to_unix(now) - 60)
    assert %{{:claude, "in"} => %{key: "a"}} = Accounts.read(%{claude: ["in"]}, before, ask)

    refute Accounts.changed?({:claude, "in"}, old)

    # A time ahead of the clock is no reason to ask at every look.
    File.touch!(login, DateTime.to_unix(now) + 600)
    refute Accounts.changed?({:claude, "in"}, old)

    File.touch!(login, DateTime.to_unix(now) - 10)
    assert Accounts.changed?({:claude, "in"}, old)
    accounts = Accounts.read(%{claude: ["in"]}, before, ask)
    assert %{{:claude, "in"} => %{key: "b", at: at}} = accounts

    changed = Accounts.since(accounts, before)
    assert changed[{:claude, "in"}].since == at
    assert Accounts.since(accounts, changed)[{:claude, "in"}].since == at
    assert Accounts.since(accounts, %{})[{:claude, "in"}].since == nil
  end

  test "a scan of more profiles than run at once gets more time" do
    assert Accounts.deadline_ms(%{claude: ~w(a b c d e)}) >
             Accounts.deadline_ms(%{claude: ~w(a b), codex: ~w(c d)})
  end

  @tag spec: "ontic.platform.profile_accounts"
  test "readiness counts a login, not a profile that is only configured", %{dir: dir} do
    Ontic.TestEnv.put(Ontic.Runtime.Executables, claude: claude!(dir), codex: "/nonexistent")
    opts = [skills_root: dir, mcpd_dir: dir, mounts_path: Path.join(dir, "mounts")]

    registry!(dir, %{"out" => %{"config_dir" => Path.join(dir, "out")}})
    snapshot = HostCatalog.discover(opts)
    assert %{ready: false, account: "Sign in required"} = claude_readiness(snapshot)

    File.mkdir_p!(Path.join(dir, "in"))
    registry!(dir, %{"in" => %{"config_dir" => Path.join(dir, "in")}})
    snapshot = HostCatalog.discover(opts)
    assert %{ready: true, account: "Signed in"} = claude_readiness(snapshot)
    refute inspect(snapshot.registry_readiness) =~ "sam@example.test"
    assert snapshot.registry_readiness.harnesses.codex.account == "Missing"
  end

  defp claude_readiness(snapshot), do: snapshot.registry_readiness.harnesses.claude
end
