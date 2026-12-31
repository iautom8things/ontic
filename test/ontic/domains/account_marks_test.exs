defmodule Ontic.Domains.AccountMarksTest do
  # The mark belongs to the account: the profiles signed in to it carry it here and on
  # every linked machine, and the owner's newest choice wins.
  use Ontic.DataCase, async: true

  @moduletag :domains

  alias Ontic.{Domains, HostCatalog, Logins, Repo}
  alias Ontic.Domains.{AccountMark, AccountMarks, ProfileDomain}

  @spec_id "ontic.domains.account_marks"

  setup do
    Ontic.FleetStub.use_stub!()
    :ok
  end

  defp signed_in!(accounts) do
    HostCatalog.put_for_test(%{
      profiles: %{claude: Map.keys(accounts)},
      accounts:
        Map.new(accounts, fn {profile, key} ->
          {{:claude, profile},
           %{signed_in?: true, name: key, key: key, since: nil, at: DateTime.utc_now()}}
        end)
    })
  end

  defp mark!(profile, domain) do
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, profile}, domain)
    AccountMarks.sync()
  end

  # What annex says of its login "there", as its snapshot carries it.
  defp annex!(key, domain, minutes, more \\ %{}, domains \\ [:work, :personal]) do
    mark = %{"domain" => domain, "at" => DateTime.add(DateTime.utc_now(), minutes, :minute)}
    login = %{"harness" => "claude", "profile" => "there", "key" => key, "mark" => mark}
    logins = [login |> Map.merge(more) |> Jason.encode!() |> Jason.decode!()]
    fields = %{status: :online, allowed_domains: domains, snapshot: %{"logins" => logins}}
    Ontic.FleetStub.peer!("annex", fields)
    AccountMarks.sync()
  end

  defp marked(profile), do: Domains.mapped_domain(Domains.snapshot(nil), {:claude, profile})

  defp told do
    for %{"mark" => mark} = login <- Logins.to_json(Domains.snapshot(nil), fn _ -> true end),
        into: %{},
        do: {login["key"], mark["domain"]}
  end

  @tag spec: @spec_id
  test "one mark counts for each profile of the account, and another account stays unmarked" do
    signed_in!(%{"one" => "acc", "two" => "acc", "else" => "other", "odd" => nil})
    mark!("one", :personal)

    assert {marked("one"), marked("two"), marked("else")} == {:personal, :personal, nil}
    assert told() == %{"acc" => :personal}

    # The other profile changes the same mark, and one with no known account only its own.
    mark!("two", :work)
    mark!("odd", :personal)
    assert {marked("one"), marked("two"), marked("odd")} == {:work, :work, :personal}
    assert told() == %{"acc" => :work}
  end

  @tag spec: @spec_id
  test "a linked machine's mark counts by account, never by profile name, and the newest wins" do
    signed_in!(%{"mine" => "acc", "there" => "other"})
    annex!("acc", "personal", -10)
    assert {marked("mine"), marked("there")} == {:personal, nil}

    mark!("mine", :work)
    assert marked("mine") == :work
    AccountMarks.sync()
    assert marked("mine") == :work

    annex!("acc", "personal", 10)
    assert marked("mine") == :personal
    # A third machine hears the same mark from this one.
    assert told() == %{"acc" => :personal}

    annex!("acc", "nonsense", 20)
    assert marked("mine") == :personal

    # A machine linked for personal only cannot mark an account Work.
    Ontic.Fleet.Store.update("annex", &%{&1 | allowed_domains: [:personal]})

    work = %{
      "domain" => "work",
      "at" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 30, :minute))
    }

    login = %{"harness" => "claude", "profile" => "there", "key" => "acc", "mark" => work}
    Ontic.Fleet.Store.update("annex", &%{&1 | snapshot: %{"logins" => [login]}})
    AccountMarks.sync()
    assert marked("mine") == :personal
  end

  @tag spec: @spec_id
  test "a machine linked for one domain gives an account its first mark and never another one" do
    signed_in!(%{"mine" => "acc", "new" => "other"})

    for {domain, only} <- [personal: :work, work: :personal] do
      mark!("mine", domain)
      annex!("acc", to_string(only), 10, %{}, [only])
      assert marked("mine") == domain
      # The profiles are read again as after a restart, from what the first sync wrote.
      AccountMarks.sync()
      assert marked("mine") == domain
      assert told() == %{"acc" => domain}
    end

    annex!("other", "work", 10, %{}, [:work])
    assert marked("new") == :work

    # The mark that the seeds made for the owner stays too.
    signed_in!(%{"seeded" => "third"})
    {:ok, _} = Domains.ensure_profile_domain(:owner, {:claude, "seeded"}, :personal)
    annex!("third", "work", 10, %{}, [:work])
    assert marked("seeded") == :personal
  end

  @tag spec: @spec_id
  test "a mark of the system never beats the owner's, and does not leave this machine" do
    signed_in!(%{"mine" => "acc"})
    {:ok, _} = Domains.ensure_profile_domain(:owner, {:claude, "mine"}, :personal)
    AccountMarks.sync()
    assert marked("mine") == :personal
    assert told() == %{}

    annex!("acc", "work", -60 * 24 * 365)
    assert marked("mine") == :work
    assert Repo.get(AccountMark, "acc").by_owner
  end

  @tag spec: @spec_id
  test "a new sign-in takes the mark of its account, and the old one keeps its own" do
    signed_in!(%{"mine" => "acc"})
    mark!("mine", :personal)

    signed_in!(%{"mine" => "new"})
    AccountMarks.sync()
    assert marked("mine") == nil

    signed_in!(%{"mine" => nil})
    AccountMarks.sync()
    signed_in!(%{"mine" => "acc"})
    AccountMarks.sync()
    assert marked("mine") == :personal
  end

  @tag spec: @spec_id
  test "a sync that changes nothing writes nothing, and one from an old read spares a new mark" do
    signed_in!(%{"mine" => "acc"})
    mark!("mine", :personal)
    row = Repo.get_by!(ProfileDomain, profile: "mine")
    AccountMarks.sync()
    assert Repo.get_by!(ProfileDomain, profile: "mine") == row

    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "mine"}, :work)
    Domains.follow_account({:claude, "mine"}, row, "acc", nil)
    assert marked("mine") == :work
  end
end
