defmodule Ontic.Domains.AntigravityTest do
  # async: false -- it empties the seed tables, whose lock deadlocks with tests beside it
  #
  # Antigravity's one login was `personal` and is `default`. What was private before the
  # upgrade is private after it, on each kind of machine, and no choice of the owner is lost.
  use Ontic.DataCase, async: false

  @moduletag :domains

  alias Ontic.{Agents, Domains, HostCatalog, Threads}
  alias Ontic.Domains.{AccountMark, AccountMarks, Antigravity, ProfileDomain}
  alias Ontic.Ledger.Change
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias OnticWeb.AgentLive.Grid
  alias OnticWeb.InstancesComponents
  alias OnticWeb.Peer.Scope

  @spec_id "ontic.domains.antigravity_login"

  # A host that lists Antigravity's login under this name and with this mark.
  for {file, name, domain} <- [
        {OldFile, "personal", :work},
        {NewFile, "default", :work},
        {NewPersonalFile, "default", :personal}
      ] do
    defmodule file do
      for {name, arity} <- Ontic.TestHostDefaults.__info__(:functions), name != :profiles do
        args = Macro.generate_arguments(arity, __MODULE__)
        defdelegate unquote(name)(unquote_splicing(args)), to: Ontic.TestHostDefaults
      end

      @profiles [{:antigravity, name, domain}]
      def profiles, do: @profiles
    end
  end

  setup do
    truncate_seeds!()
    Ontic.FleetStub.use_stub!()
    :ok
  end

  defp machine!(domains, seed_set \\ nil) do
    seed_set = seed_set || if domains == [:work], do: :work, else: :home
    Ontic.TestEnv.put(Ontic.Instances.Config, domains: domains, seed_set: seed_set)
  end

  # The mark as an older release stored it, under the name it had.
  defp stored!(name, domain, who \\ {:system, :seeds}, attrs \\ %{}, reason \\ nil) do
    mapped = "Mapped Antigravity #{name} to #{domain}"
    reason = reason || if who == :owner, do: mapped, else: "Seeded"
    row = struct!(%ProfileDomain{harness: :antigravity, profile: name, domain: domain}, attrs)
    {:ok, {_change, row}} = Ontic.Ledger.transact(who, reason, fn _ -> Repo.insert(row) end)
    row
  end

  defp agent!(harness, profile) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "old-#{System.unique_integer([:positive])}",
        name: "Old",
        kind: :chat,
        harness: harness,
        model: if(harness == :antigravity, do: "gemini-4-neon", else: "opus"),
        profile: profile,
        permission: :ask
      })

    agent
  end

  # A thread with no project and its session, as an older release stored them.
  defp old!(domain \\ :personal, harness \\ :antigravity) do
    agent = agent!(:claude, "any")

    {:ok, {_change, thread}} =
      Ontic.Ledger.transact(:owner, "Started a thread", fn _ ->
        Repo.insert(%Thread{
          agent_id: agent.id,
          harness: harness,
          profile: "personal",
          permission: :ask
        })
      end)

    session =
      Repo.insert!(%Session{
        agent_id: agent.id,
        agent_version_id: Agents.current_version(agent).id,
        thread_id: thread.id,
        kind: :chat,
        harness: harness,
        model: "gemini-4-neon",
        profile: "personal",
        domain: domain,
        status: :ended
      })

    %{thread: thread, session: session}
  end

  defp marks do
    for row <- Repo.all(from p in ProfileDomain, where: p.harness == :antigravity),
        into: %{},
        do: {row.profile, row.domain}
  end

  defp worker! do
    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Started a worker", fn _ ->
        Repo.insert(%Ontic.Workers.Worker{
          ticket_ref: "gar-1",
          title: "Plant",
          repo: "/tmp/garden",
          status: :started,
          domain: :personal
        })
      end)
  end

  defp row!(name), do: Repo.get_by!(ProfileDomain, harness: :antigravity, profile: name)

  defp personal_project! do
    Ontic.Instances.reconcile!()
    here = Repo.one!(from i in Ontic.Projects.Instance, where: i.self, select: i.id)

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Made Garden", fn _ ->
        Repo.insert(%Project{
          slug: "garden",
          name: "Garden",
          domain: :personal,
          home_instance_id: here
        })
      end)
  end

  defp stored(%{session: session}), do: Repo.reload!(session).domain

  # What a link of one domain gets to see of the old thread and session.
  defp linked(%{thread: thread, session: session}) do
    session = Repo.reload!(session)

    for only <- [:work, :personal],
        Threads.domain(Repo.reload!(thread)) == only and Scope.session_domain(session) == only,
        do: only
  end

  defp changes, do: Repo.aggregate(Change, :count)

  describe "a machine that serves work only" do
    setup do
      machine!([:work])
    end

    @tag spec: @spec_id
    test "that never had anything personal goes over to Work whole, and the change can be undone" do
      old = old!()
      stored!("personal", :personal)
      assert linked(old) == [:personal]

      Antigravity.upgrade!()
      assert marks() == %{"personal" => :work, "default" => :work}
      assert stored(old) == :work
      assert linked(old) == [:work]

      change = Repo.one!(from c in Change, where: like(c.reason, "Antigravity's login%"))
      assert change.reason =~ "1 sessions went from personal to work"

      assert [%{"domain" => "personal"}] =
               Repo.all(
                 from r in "change_rows",
                   where: r.table_name == "sessions" and r.row_id == ^old.session.id,
                   select: type(r.old, :map)
               )

      before = changes()
      Antigravity.upgrade!()
      assert changes() == before
    end

    @tag spec: @spec_id
    test "with a login that has no mark goes over the same way" do
      old = old!()
      Antigravity.upgrade!()
      assert marks() == %{"personal" => :work, "default" => :work}
      assert {stored(old), linked(old)} == {:work, [:work]}
    end

    for held <- [:project, :session, :login, :worker, :board] do
      @tag spec: @spec_id
      test "and still holds a personal #{held} keeps Antigravity and its sessions personal" do
        old = old!()
        stored!("personal", :personal)

        case unquote(held) do
          :project -> personal_project!()
          :session -> old!(:personal, :claude)
          :worker -> worker!()
          :board -> Ontic.TestEnv.put(Ontic.Bw, boards: [{"/boards/garden", :personal}])
          :login -> {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "b"}, :personal)
        end

        Antigravity.upgrade!()
        assert marks() == %{"personal" => :personal, "default" => :personal}
        assert {stored(old), linked(old)} == {:personal, [:personal]}
        refute Domains.shown?(:work, {:antigravity, "personal"})
      end
    end

    @tag spec: @spec_id
    test "keeps a Personal the owner set by hand" do
      old = old!()
      stored!("personal", :personal, :owner)
      Antigravity.upgrade!()
      assert marks() == %{"personal" => :personal, "default" => :personal}
      assert {stored(old), linked(old)} == {:personal, [:personal]}
    end

    @tag spec: @spec_id
    test "keeps a Personal that an agent set at the owner's word" do
      old = old!()
      who = {:agent, old.session.agent_id, old.session.id, 1}
      stored!("personal", :personal, who, %{}, "Mapped Antigravity personal to personal")
      Antigravity.upgrade!()
      assert marks() == %{"personal" => :personal, "default" => :personal}
      assert linked(old) == [:personal]
    end
  end

  describe "a machine with both domains" do
    setup do
      machine!([:work, :personal])
    end

    @tag spec: @spec_id
    test "writes Personal down for a login with no mark" do
      old = old!()
      Antigravity.upgrade!()
      assert marks() == %{"personal" => :personal, "default" => :personal}
      assert {stored(old), linked(old)} == {:personal, [:personal]}
    end

    @tag spec: @spec_id
    test "keeps the mark it has, with its switch and note" do
      old = old!()
      stored!("personal", :personal, {:system, :seeds}, %{disabled: true, note: "Mine"})
      Antigravity.upgrade!()
      assert marks() == %{"personal" => :personal, "default" => :personal}
      assert {stored(old), linked(old)} == {:personal, [:personal]}
      refute Domains.enabled?({:antigravity, "default"})
      assert row!("default").note == "Mine"
    end
  end

  # The owner marked Antigravity Work by hand before the upgrade.
  for domains <- [[:work], [:work, :personal]] do
    @tag spec: @spec_id
    test "a Work set by hand stays the owner's Work on #{inspect(domains)}" do
      machine!(unquote(domains))
      Ontic.TestEnv.put(:host_defaults, OldFile)
      stored!("personal", :work, :owner)

      # The other logins of the machine this was seen on: two in use, the old ones turned off.
      {:ok, _} =
        Ontic.Ledger.transact({:system, :accounts}, "Gave marks", fn _ ->
          for harness <- [:claude, :codex],
              attrs <- [
                %{profile: "default", domain: :work, account_key: "key-#{harness}"},
                %{profile: "personal", disabled: true}
              ],
              do: Repo.insert!(struct!(%ProfileDomain{harness: harness}, attrs))

          {:ok, :done}
        end)

      agent = agent!(:antigravity, "personal")
      assert Agents.current_version(agent).profile == "personal"
      old = old!(:work)
      # One from before the owner marked it. It stays private where there is a private side.
      earlier = old!(:personal)

      Antigravity.upgrade!()
      Domains.seed!()
      assert stored(earlier) == if(unquote(domains) == [:work], do: :work, else: :personal)

      assert marks() == %{"personal" => :work, "default" => :work}
      assert {stored(old), linked(old)} == {:work, [:work]}

      for name <- ["personal", "default"] do
        assert Domains.domain_of({:antigravity, name}) == :work
        assert Domains.enabled?({:antigravity, name})
        assert AccountMarks.by_hand?(row!(name))
      end

      # An older mark of a linked machine, the owner's too, does not take its place.
      HostCatalog.put_for_test(%{
        profiles: %{antigravity: ["default"]},
        accounts: %{
          {:antigravity, "default"} => %{
            signed_in?: true,
            name: "acc",
            key: "acc",
            since: nil,
            at: DateTime.utc_now()
          }
        }
      })

      mark = %{"domain" => "personal", "at" => DateTime.add(DateTime.utc_now(), -1, :hour)}

      login =
        %{"harness" => "antigravity", "profile" => "personal", "key" => "acc", "mark" => mark}
        |> Jason.encode!()
        |> Jason.decode!()

      Ontic.FleetStub.peer!("annex", %{
        status: :online,
        allowed_domains: [:work, :personal],
        snapshot: %{"logins" => [login]}
      })

      AccountMarks.sync()
      assert marks() == %{"personal" => :work, "default" => :work}
      assert %{domain: :work, by_owner: true} = Repo.get!(AccountMark, "acc")
    end
  end

  describe "the host file" do
    @tag spec: @spec_id
    test "that still has the old name brings no second login and writes over no mark" do
      machine!([:work, :personal])
      Ontic.TestEnv.put(:host_defaults, OldFile)
      stored!("personal", :personal, :owner)
      Antigravity.upgrade!()
      before = changes()

      for file <- [OldFile, NewFile, OldFile] do
        Ontic.TestEnv.put(:host_defaults, file)
        Antigravity.upgrade!()
        Domains.seed!()
        assert marks() == %{"personal" => :personal, "default" => :personal}
        assert Domains.names(:antigravity) in [[], ["default"]]
      end

      assert changes() == before
      assert ProfileDomain.table() == [{:antigravity, "default", :work}]
    end

    @tag spec: @spec_id
    test "that has the new name before the upgrade leaves the mark of the old name to win" do
      # The older release seeded `default` from it, beside the owner's own mark.
      machine!([:work])
      Ontic.TestEnv.put(:host_defaults, NewFile)
      stored!("personal", :work, :owner)
      stored!("default", :work)
      old = old!(:work)
      Antigravity.upgrade!()
      Domains.seed!()
      assert marks() == %{"personal" => :work, "default" => :work}
      assert {stored(old), linked(old)} == {:work, [:work]}
      assert AccountMarks.by_hand?(row!("default"))
    end

    @tag spec: @spec_id
    test "that has the new name before the upgrade turns nothing personal into work" do
      machine!([:work, :personal])
      Ontic.TestEnv.put(:host_defaults, NewPersonalFile)
      stored!("personal", :personal)
      stored!("default", :work)
      old = old!()
      Antigravity.upgrade!()
      assert marks() == %{"personal" => :personal, "default" => :personal}
      assert {stored(old), linked(old)} == {:personal, [:personal]}
    end
  end

  @tag spec: @spec_id
  test "a new machine gets one row, by what it serves, and a later start adds none" do
    for {domains, seed_set, file, expected} <- [
          {[:work], :work, OldFile, %{"default" => :work}},
          {[:work], :work, NewPersonalFile, %{"default" => :work}},
          {[:personal], :home, NewPersonalFile, %{"default" => :personal}},
          {[:personal], :starter, OldFile, %{}}
        ] do
      truncate_seeds!()
      machine!(domains, seed_set)
      Ontic.TestEnv.put(:host_defaults, file)
      Antigravity.upgrade!()
      Domains.seed!(seed_set)
      agent!(:claude, "any")
      Antigravity.upgrade!()
      assert marks() == expected
    end
  end

  @tag spec: @spec_id
  test "one login from then on: a change writes both names, and pickers and Settings show it once" do
    machine!([:work, :personal])
    stored!("personal", :personal)
    Antigravity.upgrade!()

    {:ok, _} = Domains.set_profile_domain(:owner, {:antigravity, "default"}, :work)
    assert marks() == %{"personal" => :work, "default" => :work}
    {:ok, _} = Domains.set_profile_domain(:owner, {:antigravity, "personal"}, :personal)
    assert marks() == %{"personal" => :personal, "default" => :personal}

    {:ok, _} = Domains.set_profile_disabled(:owner, {:antigravity, "default"}, true)
    refute Domains.enabled?({:antigravity, "personal"})
    {:ok, _} = Domains.set_profile_disabled(:owner, {:antigravity, "default"}, false)

    host = %{profiles: %{antigravity: ["default"]}, accounts: %{}}
    in_use = [{:antigravity, "personal"}]
    rows = Grid.rows(nil, in_use, host)
    assert [%{name: "default"}] = Grid.find(rows, :antigravity).profiles
    assert Grid.allowed?(rows, :antigravity, "personal")

    assert %{rows: [%{name: "default", domain: :personal}]} =
             InstancesComponents.profile_card(:antigravity, host, Domains.snapshot(nil))

    # A linked machine on an older release keeps its own name for it.
    peer = Grid.peer_rows(nil, %{antigravity: ["personal"]})
    assert [%{name: "personal"}] = Grid.find(peer, :antigravity).profiles
  end

  @tag spec: @spec_id
  test "an old name without a row of its own saves as the login's name, and keeps its mark" do
    machine!([:personal])
    Ontic.TestEnv.put(:host_defaults, NewPersonalFile)
    Domains.seed!(:home)
    agent = agent!(:antigravity, "personal")
    assert Agents.current_version(agent).profile == "default"

    {:ok, thread} =
      Threads.create_standalone(%{harness: :antigravity, profile: "personal", agent: agent},
        by: :owner
      )

    assert {thread.profile, Threads.domain(thread)} == {"default", :personal}
  end
end
