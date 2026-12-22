defmodule Ontic.Tools.PlainReadsTest do
  # The plain chat's read tools (ENTITY_LINKS1): projects.list, status.threads
  # and status.sessions answer only what its session's domain may see, a
  # thread's current domain included, and every row names the page that
  # shows it.
  use Ontic.DataCase, async: true

  @moduletag :tools

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers

  alias Ontic.{Agents, Projects, Repo, Threads, Tools}
  alias Ontic.Agents.HouseLines
  alias Ontic.Projects.Project

  setup :clean_secrets

  setup do
    s = seed!()
    plain = Agents.get("plain")
    {:ok, home} = Projects.create(:owner, %{name: "Garden plans", domain: :personal})
    %{s: s, plain: plain, home: home}
  end

  defp call(session, tool, args \\ %{}),
    do: Tools.call(ctx(session, DateTime.add(DateTime.utc_now(), 1, :minute)), tool, args)

  defp plain_thread!(plain, profile, title) do
    {:ok, thread} =
      Threads.create_standalone(%{agent: plain, title: title, profile: profile}, by: :owner)

    session =
      session!(plain, %{
        thread_id: thread.id,
        profile: profile,
        domain: Ontic.Domains.domain_of({:claude, profile})
      })

    {thread, session}
  end

  @tag spec: "ontic.domains.req.plain_thread_any_profile"
  @tag spec: "ontic.agents.plain_reads"
  test "plain chat holds its read tools, refuses creates, and reads both domains on a personal profile",
       %{s: s, plain: plain, home: home} do
    version = Agents.current_version(plain)

    for tool <- ~w(projects.list status.threads status.sessions conversations.read),
        do: assert(Ontic.Tools.grants?(version.tools, tool), tool)

    refute Ontic.Tools.grants?(version.tools, "projects.create")
    assert version.instructions =~ "Use projects.list and status.threads"

    {thread, _old} = plain_thread!(plain, "work", "Plan the beds")

    Repo.update_all(from(t in Threads.Thread, where: t.id == ^thread.id),
      set: [project_id: home.id]
    )

    {_mine, me} = plain_thread!(plain, "personal", "Home notes")
    chief = session!(s.chief)

    {:ok, %{live: live}} = call(me, "status.sessions")
    assert Enum.any?(live, &(&1.id == chief.id))
    assert Enum.any?(live, &(&1[:title] == "Plan the beds"))

    {:ok, %{projects: projects}} = call(me, "projects.list", %{"limit" => 50})
    assert Enum.any?(projects, &(&1.slug == home.slug))
  end

  @tag spec: "ontic.domains.req.plain_thread_any_profile"
  @tag spec: "ontic.domains.req.thread_domain_now"
  test "on a work profile the plain chat reads no personal project, thread or session, an attached thread included",
       %{s: s, plain: plain, home: home} do
    {thread, old} = plain_thread!(plain, "work", "Plan the beds")
    {_mine, work} = plain_thread!(plain, "work", "Work notes")
    personal = session!(s.chief)

    assert {:ok, %{live: live}} = call(work, "status.sessions")
    assert Enum.any?(live, &(&1.id == old.id and &1.title == "Plan the beds"))

    Repo.update_all(from(t in Threads.Thread, where: t.id == ^thread.id),
      set: [project_id: home.id]
    )

    assert Threads.domain(Repo.reload!(thread)) == :personal

    {:ok, %{live: live, ended: ended}} = call(work, "status.sessions", %{"q" => ""})
    ids = Enum.map(live ++ ended, & &1.id)
    refute old.id in ids
    refute personal.id in ids
    assert work.id in ids
    refute Enum.any?(live ++ ended, &(&1[:title] == "Plan the beds"))

    {:ok, %{projects: projects}} = call(work, "projects.list", %{"limit" => 50})
    refute Enum.any?(projects, &(&1.slug == home.slug))
    assert Enum.any?(projects, &(&1.slug == s.triage.slug))

    {:ok, %{threads: rows}} = call(work, "status.threads", %{"status" => "all", "limit" => 50})
    refute Enum.any?(rows, &(&1.to in [thread.id, "chief-of-staff"]))
    refute Enum.any?(rows, &(&1[:project] == home.slug))
  end

  @tag spec: "ontic.tools.entity_paths"
  @tag spec: "ontic.tools.house_lines"
  test "each read row names its page and granted agents receive path-linking house lines", %{
    s: s,
    plain: plain
  } do
    {thread, session} = plain_thread!(plain, "personal", "Paths")
    pm = session!(s.pm)

    {:ok, %{projects: projects}} = call(session, "projects.list", %{"limit" => 50})
    assert %{path: "/projects/triage"} = Enum.find(projects, &(&1.slug == "triage"))

    {:ok, %{threads: rows}} = call(session, "status.threads", %{"status" => "all", "limit" => 50})
    assert %{path: "/chat/triage-pm"} = Enum.find(rows, &(&1.to == "triage-pm"))
    assert %{path: path} = Enum.find(rows, &(&1.to == thread.id))
    assert path == "/chat/" <> thread.id

    {:ok, %{live: live}} = call(session, "status.sessions")
    assert %{path: s_path} = Enum.find(live, &(&1.id == pm.id))
    assert s_path == "/sessions/" <> pm.id

    {:ok, %{agents: agents}} = call(pm, "status.agents")
    assert %{path: "/agents/triage-pm"} = Enum.find(agents, &(&1.slug == "triage-pm"))

    {:ok, %{project: project}} = call(pm, "status.project", %{"project" => "triage"})
    assert project.path == "/projects/triage"

    assert Ontic.Tools.Render.path(:chat, {"annex", "triage-pm"}) ==
             "/instances/annex/chat/triage-pm"

    for %{slug: slug, path: p} <- projects,
        do: assert(Repo.exists?(from pr in Project, where: pr.slug == ^slug) and p =~ slug)

    line = "write its slug in bold (**my-app**) or link it with the `path`"

    for grants <- [["projects.list"], ["status.*"], ["status.sessions"], ["projects.*"]],
        do: assert(HouseLines.text(grants) =~ line, inspect(grants))

    refute HouseLines.text(["thread.*"]) =~ line
  end
end
