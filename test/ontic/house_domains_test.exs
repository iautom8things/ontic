defmodule Ontic.HouseDomainsTest do
  # The domain guard of Ontic's own model against a test registry of
  # Claude and Codex profiles: the owner's saved pick
  # serves both domains, whatever its mark. Every thread and
  # project is new to this test.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :domains

  alias Ontic.{Agents, ClaudeTranscript, Domains, House, Projects, Repo, Threads}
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
    Ontic.TestEnv.put(Domains, defaults: %{personal: {:codex, "gpt-6-luna", personal}})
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

  @tag spec: "ontic.house.req.domain_guard"
  test "a saved pick on a work profile reads work and personal alike" do
    assert {:ok, pick} = House.save_pick(:claude, "work", "haiku")
    assert pick.saved?
    assert House.note(pick) == nil

    for domain <- [:personal, :work] do
      project = project!(domain)
      assert :ok = perform_job(HouseJob, %{task: "describe_project", id: project.id})
      assert_received {:ran, %{profile: "work"}}
    end
  end

  @tag spec: "ontic.house.req.domain_guard"
  test "a default on a work login names a personal thread that only work logins read", %{
    root: root
  } do
    %{work: {_, name} = work, personal: personal} = work_default!(root)
    assert %{harness: :claude, profile: ^name, saved?: false} = House.pick()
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

    assert {:error, "Pick a profile" <> _} = House.name_thread(at_home, force: true)
    assert :ok = perform_job(HouseJob, %{task: "describe_project", id: project.id})
    refute_received {:ran, _pick}

    assert {:ok, _} = House.save_pick(:claude, name, "haiku")
    assert :ok = perform_job(HouseJob, %{task: "name_thread", id: at_home.id})
    assert_received {:ran, %{profile: ^name}}
  end

  @tag spec: "ontic.house.req.pick"
  test "only Claude and Codex are offered, and a pick saves as one ledger change by the owner" do
    assert Enum.all?(House.choices(), &(&1.harness in [:claude, :codex]))
    assert {:error, _} = House.save_pick(:grok, "personal", "grok-4.7")

    assert {:ok, %{harness: :codex, model: "gpt-6-luna"}} =
             House.save_pick("codex", "personal", "gpt-6-luna")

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
