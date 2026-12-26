defmodule Ontic.HouseDomainsTest do
  # The domain guard of Ontic's own model against a test registry of
  # Claude and Codex profiles: the owner's saved pick
  # serves both domains, whatever its mark. Every thread and
  # project is new to this test.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :domains

  alias Ontic.{House, Projects, Repo}
  alias Ontic.Jobs.House, as: HouseJob

  setup do
    root = Ontic.TestTmp.dir!("house-registry")

    for {harness, names} <- [claude: ~w(personal work), codex: ~w(personal)] do
      dir = Path.join(root, "#{harness}-profiles")
      File.mkdir_p!(dir)
      profiles = Map.new(names, &{&1, %{"config_dir" => Path.join(root, &1)}})
      File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"profiles" => profiles}))
    end

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)
    test = self()

    runner = fn pick, _system, _prompt ->
      send(test, {:ran, pick})
      {:ok, %{text: ~s({"description": "What it is for."}), usage: %{}}}
    end

    Ontic.TestEnv.put(Ontic.House, enabled: false, runner: runner)
    :ok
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
