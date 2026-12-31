defmodule Ontic.Domains.AccountStartsTest do
  # What starts here from another machine takes the login of the account it has there,
  # whatever the profile is called, and the pickers name an account once.
  use Ontic.RuntimeCase, async: true, group: :logins

  @moduletag :domains

  alias Ontic.{Domains, HostCatalog, Logins, Threads}
  alias Ontic.ThreadGroups.Open
  alias OnticWeb.AgentLive.Grid

  @spec_id "ontic.domains.account_starts"

  setup do
    catalog = HostCatalog.snapshot()

    account = fn key ->
      %{
        signed_in?: true,
        name: key <> "@example.test",
        key: key,
        since: nil,
        at: DateTime.utc_now()
      }
    end

    HostCatalog.put_for_test(%{
      profiles: Map.put(catalog.profiles, :claude, ~w(work personal team)),
      accounts: %{
        {:claude, "work"} => account.("company"),
        {:claude, "personal"} => account.("own"),
        {:claude, "team"} => account.("other")
      }
    })

    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    :ok
  end

  @tag spec: @spec_id
  test "a thread takes the account's login when its mark fits, else the default", %{seeded: s} do
    default = Ontic.Agents.current_version(s.pm).profile

    opened = fn attrs, account ->
      {:ok, thread} = Threads.create(s.triage, attrs, by: :agent, account: account)
      thread.profile
    end

    assert opened.(%{}, "other") == "team"
    assert opened.(%{}, "own") == default
    assert opened.(%{}, "nobody") == default
    assert opened.(%{}, nil) == default
    # A named profile stays, and another harness has no login of this account.
    assert opened.(%{profile: "work"}, "other") == "work"
    assert opened.(%{harness: "codex", profile: "work"}, "other") == "work"

    {:ok, _} = Domains.set_profile_disabled(:owner, {:claude, "team"}, true)
    assert opened.(%{}, "other") == default
  end

  @tag spec: @spec_id
  test "thread.open from another machine says which account it runs on" do
    caller = %{session_id: Ecto.UUID.generate(), instance: "annex", domain: :work}

    args = %{
      "title" => "Check",
      "brief" => "Read it.",
      "project" => "triage",
      "account" => "other"
    }

    assert {:ok, %{login: "other@example.test", thread_id: id}} = Open.open(caller, args)
    assert Threads.get(id).profile == "team"
  end

  @tag spec: @spec_id
  test "a machine hears the account of a login only when it may see that login" do
    both = %{allowed_domains: [:work, :personal]}
    work = %{allowed_domains: [:work]}

    assert Logins.key_for({:claude, "work"}, work) == "company"
    assert Logins.key_for({:claude, "personal"}, work) == nil
    assert Logins.key_for({:claude, "personal"}, both) == "own"
    # One with no mark goes only to a machine that serves both.
    assert Logins.key_for({:claude, "team"}, work) == nil
    assert Logins.key_for({:claude, "team"}, both) == "other"
  end

  @tag spec: @spec_id
  test "a linked machine's rows carry its own accounts and marks, each account once" do
    login = &%{machine: "annex", harness: :claude, profile: &1, domain: &2, key: &3, account: &3}

    logins = [
      login.("work", :personal, "own"),
      login.("two", :personal, "own"),
      login.("personal", nil, "other")
    ]

    rows = Grid.peer_rows(:work, %{claude: ~w(work two personal)}, logins)
    profiles = for p <- Grid.find(rows, :claude).profiles, p.installed?, do: p

    assert [
             %{account: "own", domain_key: :personal, names: names},
             %{account: "other", domain_key: nil}
           ] =
             Enum.sort_by(profiles, &(&1.account != "own"))

    assert Enum.sort(names) == ~w(two work)
    assert Grid.allowed?(rows, :claude, "two")
    assert {:claude, name} = Grid.default_login(rows, {:claude, "two"}, :personal)
    assert name in names
  end
end
