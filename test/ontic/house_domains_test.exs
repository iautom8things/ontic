defmodule Ontic.HouseDomainsTest do
  # The domain guard of Ontic's own model against a test registry of
  # Claude and Codex profiles: each domain's own pick,
  # Automatic, and what a work login may read. Every thread and
  # project is new to this test.
  use Ontic.DataCase, async: true, group: :logins
  use Oban.Testing, repo: Ontic.Repo

  import ExUnit.CaptureLog, only: [capture_log: 1]

  @moduletag :domains

  alias Ontic.{Agents, ClaudeTranscript, Domains, HostCatalog, House, Projects, Repo, Threads}
  alias Ontic.Jobs.House, as: HouseJob
  alias Ontic.Sessions.Session

  setup do
    root = Ontic.TestTmp.dir!("house-registry")

    registry!(root, claude: ~w(personal work), codex: ~w(personal))
    test = self()

    runner = fn pick, _system, _prompt ->
      send(test, {:ran, pick})
      {:ok, %{text: ~s({"title": "Tide table", "description": "What it is for."}), usage: %{}}}
    end

    Ontic.TestEnv.put(Ontic.House, enabled: false, runner: runner)
    {:ok, root: root}
  end

  defp registry!(root, logins) do
    for {harness, names} <- logins do
      dir = Path.join(root, "#{harness}-profiles")
      File.mkdir_p!(dir)
      profiles = Map.new(names, &{&1, %{"config_dir" => Path.join(root, &1)}})
      File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"profiles" => profiles}))
    end

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)
  end

  # Claude has a work login only, so the default runs on it. Codex has the personal one.
  defp work_default!(root) do
    [work, personal] = for kind <- ~w(work home), do: "#{kind}-#{Ecto.UUID.generate()}"
    registry!(root, claude: [work], codex: [personal])
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, work}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:codex, personal}, :personal)

    Ontic.TestEnv.put(Domains,
      defaults: %{work: {:claude, "opus", work}, personal: {:codex, "gpt-6-luna", personal}}
    )

    %{work: {:claude, work}, personal: {:codex, personal}}
  end

  defp thread!(project, {harness, profile}) do
    {:ok, thread} = Threads.create(project, %{harness: harness, profile: profile}, by: :owner)
    thread
  end

  defp chat!(thread, {harness, profile}) do
    {id, pointer} =
      ClaudeTranscript.write!(
        [ClaudeTranscript.prompt("Fix the tide table of the harbor", "2026-12-11T10:00:00Z")],
        "house"
      )

    Repo.insert!(%Session{
      agent_id: thread.agent_id,
      agent_version_id: Agents.current_version(Agents.get(thread.agent_id)).id,
      thread_id: thread.id,
      kind: :chat,
      harness: harness,
      model: "opus",
      profile: profile,
      domain: :personal,
      status: :idle,
      started_at: DateTime.utc_now(),
      harness_session_id: id,
      pointer: pointer
    })
  end

  defp project!(domain) do
    {:ok, project} =
      Projects.create(:owner, %{
        name: "Dom #{System.unique_integer([:positive])}",
        domain: domain
      })

    project
  end

  # Two Claude logins and one of Codex, each with a mark of its own.
  defp two_sides!(root) do
    [work, home] = for kind <- ~w(work home), do: "#{kind}-#{Ecto.UUID.generate()}"
    registry!(root, claude: [work, home], codex: [home])
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, work}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, home}, :personal)
    {:ok, _} = Domains.set_profile_domain(:owner, {:codex, home}, :personal)

    Ontic.TestEnv.put(Domains,
      defaults: %{work: {:claude, "opus", work}, personal: {:claude, "opus", home}}
    )

    %{work: work, home: home}
  end

  defp named_by(thread) do
    assert :ok = perform_job(HouseJob, %{task: "name_thread", id: thread.id})
    assert_received {:ran, _pick}
    run = Repo.get_by!(House.Run, subject_id: thread.id)
    {run.harness, run.profile, run.model}
  end

  @tag spec: ["ontic.house.req.domain_guard", "ontic.house.req.pick"]
  test "a thread is named by the pick of its own domain, and by Automatic without one", %{
    root: root
  } do
    %{work: work, home: home} = two_sides!(root)

    thread = fn domain, login ->
      thread = thread!(project!(domain), login)
      chat!(thread, login)
      thread
    end

    assert named_by(thread.(:work, {:claude, work})) == {:claude, work, "haiku"}
    assert named_by(thread.(:personal, {:claude, home})) == {:claude, home, "haiku"}

    assert :ok = House.save_pick(:work, :claude, work, "sonnet")
    assert :ok = House.save_pick(:personal, "codex", home, "gpt-6-luna")
    assert named_by(thread.(:work, {:claude, work})) == {:claude, work, "sonnet"}
    assert named_by(thread.(:personal, {:claude, home})) == {:codex, home, "gpt-6-luna"}
    # A personal pick is there, so the work one does not read what ran on a work login.
    assert named_by(thread.(:personal, {:claude, work})) == {:codex, home, "gpt-6-luna"}

    assert :ok = House.save_picks(work: :automatic, personal: :automatic)
    assert %{saved: nil, now: %{model: "haiku", profile: ^home}} = House.setting(:personal)
  end

  @tag spec: "ontic.house.req.pick"
  test "a domain takes no login that is marked with the other one", %{root: root} do
    %{work: work, home: home} = two_sides!(root)
    offered = fn domain -> for c <- House.choices_for(domain), do: {c.harness, c.profile} end
    assert offered.(:work) == [{:claude, work}]
    assert Enum.sort(offered.(:personal)) == [{:claude, home}, {:codex, home}]

    assert {:error, "That profile is not one" <> _} =
             House.save_picks([
               {:work, {:claude, work, "haiku"}},
               {:personal, {:claude, work, "haiku"}}
             ])

    assert House.setting(:work).saved == nil

    # A machine with one domain marks nothing.
    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work])
    assert [%{domain: :work}] = House.settings()
    assert {:claude, home} in offered.(:work)
  end

  @tag spec: "ontic.house.req.pick"
  test "a pick whose login cannot run gives way to Automatic, and says why", %{root: root} do
    %{work: work, home: home} = two_sides!(root)
    assert :ok = House.save_pick(:personal, :codex, home, "gpt-6-luna")
    automatic = %{harness: :claude, profile: home, model: "haiku", saved?: false}

    {:ok, _} = Domains.set_profile_disabled(:owner, {:codex, home}, true)
    assert %{saved: %{model: "gpt-6-luna"}, why: why, now: ^automatic} = House.setting(:personal)
    assert why =~ "is disabled"
    {:ok, _} = Domains.set_profile_disabled(:owner, {:codex, home}, false)
    assert %{why: nil, now: %{harness: :codex}} = House.setting(:personal)

    account = %{name: nil, signed_in?: false, at: DateTime.utc_now()}
    HostCatalog.put_for_test(%{accounts: %{{:codex, home} => account}})
    assert %{why: why, now: ^automatic} = House.setting(:personal)
    assert why == "Codex #{home} is signed out."
    HostCatalog.put_for_test(%{accounts: %{}})

    {:ok, _} = Domains.set_profile_domain(:owner, {:codex, home}, :work)
    assert %{why: why, now: ^automatic} = House.setting(:personal)
    assert why =~ "is not marked personal any more."
    assert House.pick(:work).profile == work
  end

  @tag spec: "ontic.house.req.domain_guard"
  test "a default on a work login names a personal thread that only work logins read", %{
    root: root
  } do
    %{work: {_, name} = work, personal: personal} = work_default!(root)
    assert %{harness: :claude, profile: ^name, saved?: false} = House.pick(:work)
    assert House.pick(:personal) == nil
    project = project!(:personal)

    thread = thread!(project, work)
    chat!(thread, work)
    assert :ok = perform_job(HouseJob, %{task: "name_thread", id: thread.id})
    assert_received {:ran, %{profile: ^name}}
    assert %{title: "Tide table", title_source: :ontic} = Repo.reload!(thread)
    assert :ok = perform_job(HouseJob, %{task: "describe_thread", id: thread.id})
    assert_received {:ran, %{profile: ^name}}

    # One on the personal login, one that began there, and one that goes there next.
    moved = thread!(project, work)
    chat!(moved, personal)
    chat!(moved, work)
    leaving = thread!(project, personal)
    chat!(leaving, work)
    at_home = thread!(project, personal)
    chat!(at_home, personal)

    for thread <- [at_home, moved, leaving], task <- ~w(name_thread describe_thread) do
      assert :ok = perform_job(HouseJob, %{task: task, id: thread.id})
      assert %{title: nil, description: nil} = Repo.reload!(thread)
    end

    assert {:error, "Ontic has no model for personal threads" <> _} =
             House.name_thread(at_home, force: true)

    assert :ok = perform_job(HouseJob, %{task: "describe_project", id: project.id})
    refute_received {:ran, _pick}

    # A pick for work reads no more than its default did.
    assert :ok = House.save_pick(:work, :claude, name, "haiku")
    assert :ok = perform_job(HouseJob, %{task: "name_thread", id: at_home.id})
    refute_received {:ran, _pick}
  end

  # What the log says when nothing may read a reply of a session of `domain` on `login`.
  defp why_unread(domain, {harness, profile}) do
    session = %Session{
      id: Ecto.UUID.generate(),
      harness: harness,
      profile: profile,
      domain: domain
    }

    Logger.put_module_level(House.Waits, :info)
    on_exit(fn -> Logger.delete_module_level(House.Waits) end)

    log =
      capture_log(fn ->
        assert House.Waits.ask(session, "The lantern waits for your review.", :owner) == nil
      end)

    refute_received {:ran, _pick}
    refute log =~ "lantern"
    assert [_, why] = Regex.run(~r/did not read a reply of #{session.id}: ([^\n\e]+)/, log)
    why
  end

  defp reads_replies!,
    do: Ontic.TestEnv.put(House, Keyword.put(Ontic.Env.get(House, []), :enabled, true))

  @tag spec: "ontic.house.req.reads_reply"
  test "the log says that reading replies is switched off", %{root: root} do
    %{work: work} = two_sides!(root)
    assert why_unread(:work, {:claude, work}) == "it is switched off"
  end

  @tag spec: ["ontic.house.req.reads_reply", "ontic.house.req.starter_defaults"]
  test "the log says why a starter has no model, as on any install", %{root: root} do
    home = "home-#{Ecto.UUID.generate()}"
    registry!(root, codex: [home])
    reads_replies!()

    Ontic.TestEnv.put(Ontic.Instances.Config,
      domains: [:personal],
      seed_set: :starter,
      enabled_harnesses: [:codex]
    )

    assert why_unread(:personal, {:codex, home}) ==
             "no model is picked, and no Claude login can run it"

    assert :ok = House.save_pick(:personal, :codex, home, "gpt-6-luna")
    {:ok, _} = Domains.set_profile_disabled(:owner, {:codex, home}, true)

    assert why_unread(:personal, {:codex, home}) ==
             "the picked login cannot run now, and no Claude login can run it"
  end

  @tag spec: [
         "ontic.house.req.reads_reply",
         "ontic.house.req.pick",
         "ontic.house.req.domain_guard"
       ]
  test "Off reads nothing, and the work model does not stand in for it", %{root: root} do
    %{work: work} = two_sides!(root)
    reads_replies!()
    assert :ok = House.save_picks(personal: :off)

    assert why_unread(:personal, {:claude, work}) == "the small jobs are off for personal text"
    assert %{profile: ^work} = House.pick(:work)
  end

  @tag spec: "ontic.house.req.reads_reply"
  test "the log says that no Claude login can run", %{root: root} do
    home = "home-#{Ecto.UUID.generate()}"
    registry!(root, codex: [home])
    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work], enabled_harnesses: [:codex])
    reads_replies!()

    assert why_unread(:work, {:codex, home}) ==
             "no model is picked, and no Claude login can run it"
  end

  @tag spec: ["ontic.house.req.reads_reply", "ontic.house.req.domain_guard"]
  test "the log says that the login here may not read the session's domain", %{root: root} do
    %{personal: personal} = work_default!(root)
    reads_replies!()

    assert why_unread(:personal, personal) ==
             "no model is picked, and the Claude login here may not read personal text, " <>
               "and the work model may not read this session"
  end

  @tag spec: "ontic.house.req.pick"
  test "only Claude and Codex are offered, and a pick saves as one ledger change by the owner" do
    assert Enum.all?(House.choices(), &(&1.harness in [:claude, :codex]))
    assert {:error, _} = House.save_pick(:personal, :grok, "personal", "grok-4.7")
    assert {:error, "Pick a model."} = House.save_pick(:personal, :codex, "personal", " ")
    assert :ok = House.save_pick(:personal, "codex", "personal", "gpt-6-luna")

    change =
      Repo.one!(
        Ecto.Query.from(c in Ontic.Ledger.Change,
          order_by: [desc: c.at],
          limit: 1
        )
      )

    assert change.actor_kind == :owner
    assert change.reason =~ "Codex gpt-6-luna on personal"
  end
end
