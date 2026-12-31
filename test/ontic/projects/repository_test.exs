defmodule Ontic.Projects.RepositoryTest do
  # Projects made with a folder and no repo_key, as the owner makes them by hand.
  use Ontic.DataCase, async: true

  @moduletag :projects

  alias Ontic.{Projects, Threads}
  alias Ontic.Fleet.Remote
  alias Ontic.Projects.{Lead, Repository}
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

    tracked = project!(%{name: "Tracked #{u}", repo_key: key})
    assert Repository.of(tracked) == {:ok, key}
    assert Repository.of(first) == :unknown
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

  @tag spec: ["ontic.agents.project_repository", "ontic.access.req.peer_read_api"]
  test "a lead that is settled there still leads, and an older machine says it on its rows only",
       %{u: u} do
    here = project!(%{name: "Yew #{u}", repo_key: "owner/yew-#{u}"})
    {:ok, thread} = Threads.create(here, %{title: "Yew lead"})
    :ok = Lead.lead_with(thread)
    Threads.settle(thread)

    peer = fn key_focus ->
      snapshot =
        DateTime.utc_now()
        |> ReadController.build_snapshot(:all, key_focus)
        |> Jason.encode!()
        |> Jason.decode!()

      domains = if key_focus == :all, do: [:work, :personal], else: [key_focus]

      %{
        enabled: true,
        name: "cedar",
        status: :online,
        allowed_domains: domains,
        snapshot: snapshot
      }
    end

    linked = peer.(:all)
    refute Enum.any?(linked.snapshot["agents"], &(&1["slug"] == thread.id))
    assert %{leads: [lead], threads: []} = Remote.of_project(here, [linked])

    assert %{instance: "cedar", name: "Yew lead", lead?: true, presence: :off, open: false} = lead
    assert {lead.slug, lead.project_slug, lead.domain} == {thread.id, here.slug, :personal}
    assert lead.path == Remote.thread_path("cedar", thread.id)

    # It has the fields of any other row.
    [%{leads: [row]}] =
      for listed <- [%{"slug" => "yew-pm", "name" => "Yew PM", "repo" => here.repo_key}],
          do:
            Remote.of_project(here, [
              %{linked | snapshot: %{"agents" => [Map.put(listed, "lead", true)]}}
            ])

    assert Enum.sort(Map.keys(row)) == Enum.sort(Map.keys(lead))
    assert row.slug == "yew-pm"

    # Another project's lead and a machine that is linked for work only name none.
    other = project!(%{name: "Box #{u}", repo_key: "owner/box-#{u}"})
    assert Remote.of_project(other, [linked]) == %{leads: [], threads: []}
    assert Remote.of_project(here, [peer.(:work)]) == %{leads: [], threads: []}
  end

  @tag spec: "ontic.agents.project_repository"
  test "a folder of this machine is no repository that machines share" do
    refute Repository.shared?(nil)
    refute Repository.shared?("/srv/elm")
    assert Repository.shared?("owner/elm")
    assert Repository.of(%Projects.Project{id: "x", repo_key: "/srv/elm"}) == :none
  end

  @tag spec: "ontic.agents.project_repository"
  test "the same project is found from any machine, by its repository and not by its name", %{
    u: u
  } do
    here = Ontic.Instances.name()
    oak = project!(%{name: "Oak #{u}", repo_key: "owner/oak-#{u}"})
    fir = project!(%{name: "Fir #{u}"})

    row = fn slug, more ->
      Map.merge(%{"slug" => slug, "name" => slug, "domain" => "personal"}, more)
    end

    peer = fn name, snapshot ->
      domains = [:work, :personal]
      %{enabled: true, name: name, status: :online, allowed_domains: domains, snapshot: snapshot}
    end

    peers = [
      peer.("cedar", %{
        "leads" => [
          row.("tree", %{"repo" => "Owner/Oak-#{u}"}),
          row.(oak.slug, %{"repo" => "owner/other"}),
          row.(fir.slug, %{"no_repo" => true})
        ]
      }),
      peer.("birch", %{
        "leads" => [
          row.(oak.slug, %{"repo" => "owner/oak-#{u}", "domain" => "work"}),
          row.(fir.slug, %{"repo" => "owner/fir"}),
          row.("odd", %{})
        ]
      }),
      peer.("alder", %{"agents" => []}),
      # A project that its machine only opened to this one takes no thread.
      peer.("elm", %{
        "leads" => [row.("tree", %{"repo" => "owner/oak-#{u}", "shared" => true})]
      })
    ]

    assert %{
             ^here => {:ok, _own},
             "cedar" => {:ok, %{slug: "tree", name: "tree"}},
             "birch" => :none,
             "alder" => :older,
             "elm" => :none
           } = Remote.same_project(here, oak.slug, peers)

    # From the other machine, to this one.
    assert %{^here => {:ok, %{slug: slug}}} = Remote.same_project("cedar", "tree", peers)
    assert slug == oak.slug

    # Without a repository on both sides the slug counts, in the same domain.
    assert %{"cedar" => {:ok, %{slug: _same}}, "birch" => :none} =
             Remote.same_project(here, fir.slug, peers)

    # Nobody can say which repository that one is of.
    assert %{^here => :unknown} = Remote.same_project("birch", "odd", peers)
  end
end
