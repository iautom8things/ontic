defmodule Ontic.Projects.RepositoryTest do
  # Projects made with a folder and no repo_key, as the owner makes them by hand.
  use Ontic.DataCase, async: true

  @moduletag :projects

  alias Ontic.{Projects, Threads}
  alias Ontic.Fleet.Remote
  alias Ontic.Projects.{Lead, LeadRecord, Repository}
  alias OnticWeb.Peer.ReadController

  setup do
    root = Ontic.TestTmp.dir!("project-repository")
    %{root: root, u: System.unique_integer([:positive])}
  end

  # A checkout behind a linked folder, as ~/dev is on some machines.
  defp checkout(root, name, origin) do
    real = Path.join([root, "disk", name])
    File.mkdir_p!(real)
    {_, 0} = System.cmd("git", ["init", "--quiet", real])
    if origin, do: {_, 0} = System.cmd("git", ["-C", real, "remote", "add", "origin", origin])
    dev = Path.join(root, "dev")
    unless File.exists?(dev), do: File.ln_s!(Path.join(root, "disk"), dev)
    Path.join(dev, name)
  end

  defp project!(attrs) do
    {:ok, project} = Projects.create(:owner, Map.merge(%{domain: :personal}, attrs))
    {:ok, _lead} = Lead.ensure(:owner, project)
    Projects.get(project.id, as: :owner)
  end

  # What another machine with only `project` would send, after its trip through JSON.
  defp sent_by(name, project, title) do
    {:ok, thread} = Threads.create(project, %{title: title})
    snapshot = ReadController.build_snapshot() |> Jason.encode!() |> Jason.decode!()
    rows = Enum.filter(snapshot["agents"], &(&1["project_slug"] == project.slug))
    {:ok, _} = Projects.archive(:owner, project)

    peer = %{
      enabled: true,
      name: name,
      status: :online,
      allowed_domains: [:work, :personal],
      snapshot: %{"agents" => rows}
    }

    {peer, thread}
  end

  @tag spec: ["ontic.agents.project_repository", "ontic.web.project.req.threads"]
  test "two projects with a folder and no repo_key are one by their origin", %{root: root, u: u} do
    there = checkout(root, "there", "git@github.com:Owner/oak-#{u}.git")
    here = checkout(root, "here", "https://github.com/owner/oak-#{u}")

    {peer, thread} =
      sent_by("cedar", project!(%{name: "Oak there #{u}", workdir: there}), "Prune")

    project = project!(%{name: "Oak #{u}", workdir: here})
    assert project.repo_key == nil

    assert %{leads: [%{instance: "cedar"}], threads: [%{slug: slug, name: "Prune"}]} =
             Remote.of_project(project, [peer])

    assert slug == thread.id
    assert Projects.get(project.id, as: :owner).repo_key == nil

    other =
      project!(%{
        name: "Fir #{u}",
        workdir: checkout(root, "fir", "https://github.com/owner/fir-#{u}")
      })

    assert Remote.of_project(other, [peer]) == %{leads: [], threads: []}
  end

  @tag spec: "ontic.agents.project_repository"
  test "one project stands for a repository: the tracked one, else the oldest", %{
    root: root,
    u: u
  } do
    key = "owner/elm-#{u}"
    [a, b] = for n <- ~w(a b), do: checkout(root, n, "https://github.com/" <> key)
    first = project!(%{name: "First #{u}", workdir: a})
    second = project!(%{name: "Second #{u}", workdir: b})
    assert Repository.of(first) == {:ok, key}
    assert Repository.of(second) == :unknown
    assert %{id: id, repo_key: ^key} = Repository.project(key)
    assert id == first.id

    tracked = project!(%{name: "Tracked #{u}", repo_key: key})
    assert Repository.of(tracked) == {:ok, key}
    assert Repository.of(first) == :unknown
    assert Repository.project(key).id == tracked.id
  end

  @tag spec: "ontic.agents.project_repository"
  test "without a repository on both machines the slug matches, in one domain", %{
    root: root,
    u: u
  } do
    slug = "taxes-#{u}"
    folder = checkout(root, "plain", nil)

    {peer, _thread} =
      sent_by("cedar", project!(%{name: "Taxes #{u}", slug: slug, workdir: folder}), "2026")

    here = %Projects.Project{id: Ecto.UUID.generate(), slug: slug, domain: :personal}
    assert %{leads: [_], threads: [%{name: "2026"}]} = Remote.of_project(here, [peer])
    assert Remote.of_project(%{here | domain: :work}, [peer]) == %{leads: [], threads: []}

    with_repo = %{here | repo_key: "owner/taxes-#{u}"}
    assert Remote.of_project(with_repo, [peer]) == %{leads: [], threads: []}
  end

  @tag spec: ["ontic.agents.project_repository", "ontic.agents.lead_record"]
  test "a project with only a folder can be led, and its lead's row says so", %{root: root, u: u} do
    hub = Path.join(root, "hub.git")
    {_, 0} = System.cmd("git", ["init", "--quiet", "--bare", hub])
    paths = Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, Path.join(root, "state"))
    Ontic.TestEnv.put(Ontic.Paths, paths)
    Ontic.TestEnv.put(:host_defaults, Ontic.Compat.HostDefaults)
    Ontic.TestEnv.put(:host_file, %{lead_records: hub})

    folder = checkout(root, "ash", "https://github.com/owner/ash-#{u}")
    project = project!(%{name: "Ash #{u}", workdir: folder})
    assert LeadRecord.place(project) == :none
    assert :ok = LeadRecord.move(project, nil, nil)
    assert {:here, _record} = LeadRecord.place(project)
    assert LeadRecord.sync() == :ok

    lead = Ontic.Agents.get(project.lead_agent_id)
    assert [%{leader: :here}] = Ontic.Agents.Presence.threads([lead])
  end
end
