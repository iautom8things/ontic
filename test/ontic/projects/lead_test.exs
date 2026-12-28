defmodule Ontic.Projects.LeadTest do
  # Projects.Lead.ensure/3 makes a project's manager once, on a profile the
  # domain rule allows and this host has, and adds the repo's board off
  # Home only when the catalog vouches for it. Domains.default_runtime/1
  # picks that profile.
  use Ontic.DataCase, async: true

  @moduletag :projects

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.{Agents, Domains, HostCatalog, Projects, ToolsHelpers}
  alias Ontic.Agents.Agent
  alias Ontic.Pending.Item
  alias Ontic.Projects.{Lead, Project}
  alias Ontic.Repos.Catalog
  alias Ontic.Runtime.Inbox

  setup do
    on_exit(&Catalog.reset!/0)
    Catalog.reset!()
    :ok
  end

  defp project!(domain, attrs \\ %{}) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(
        :owner,
        Map.merge(%{name: "Repo #{u}", slug: "repo-#{u}", domain: domain}, attrs)
      )

    project
  end

  defp waiting,
    do: Repo.aggregate(from(i in Item, where: i.kind in [:report, :agent_changed]), :count)

  @tag spec: "ontic.agents.project_lead"
  test "makes one standard PM once, even when two taps race, and nothing waits on Home" do
    project = project!(:work)
    before = waiting()

    results =
      for _ <- 1..2,
          do: Task.async(fn -> Lead.ensure(:owner, project) end)

    [{:ok, a}, {:ok, b}] = Task.await_many(results, 10_000)
    assert a.id == b.id
    assert {:ok, %Agent{id: id}} = Lead.ensure(:owner, project.id)
    assert id == a.id

    assert Repo.aggregate(from(g in Agent, where: g.project_id == ^project.id), :count) == 1
    assert Repo.get!(Project, project.id).lead_agent_id == a.id

    assert %Agent{kind: :chat, slug: slug, name: name} = a
    assert slug == project.slug <> "-pm"
    assert name == project.name <> " PM"

    version = Agents.current_version(a)

    assert %{
             builtin_tools: true,
             permission: :run_free,
             mcpd_mounts: mounts,
             skills: skills,
             harness: :claude,
             profile: "work"
           } = version

    assert mounts == Lead.work_mounts()
    assert skills == Lead.work_skills()
    assert "projects.list" in version.tools
    assert "bw.*" in version.tools
    assert "outbox.*" in version.tools
    assert "watches.*" in version.tools
    assert "pr.*" in version.tools
    assert "decisions.*" in version.tools
    assert "commitments.*" in version.tools
    assert "routines.*" in version.tools
    assert waiting() == before
  end

  @tag spec: "ontic.agents.project_lead"
  test "filters default work mounts and skills against the host catalog and keeps personal PMs clear of work mounts" do
    HostCatalog.put_for_test(%{
      checked_at: DateTime.utc_now(),
      mounts: [
        %{name: "slack", profiles: nil},
        %{name: "jira", profiles: ["claude-work"]},
        %{name: "sentry", profiles: ["codex-work"]},
        %{name: "sql-mcp", profiles: nil}
      ],
      skills: [
        %{name: "sql-query", description: "DB", link: :ok},
        %{name: "remote-shell", description: "EKS", link: :broken}
      ],
      mounts_error: nil,
      skills_error: nil
    })

    work = project!(:work)
    {:ok, work_pm} = Lead.ensure(:owner, work)
    work_v = Agents.current_version(work_pm)

    assert work_v.mcpd_mounts == ["slack", "jira", "sql-mcp"]
    assert work_v.skills == ["sql-query"]

    personal = project!(:personal)
    {:ok, personal_pm} = Lead.ensure(:owner, personal)
    personal_v = Agents.current_version(personal_pm)

    assert personal_v.mcpd_mounts == []
    assert personal_v.skills == []
  end

  @tag spec: "ontic.domains.req.default_runtime"
  test "the default runtime follows the domain, and a host without that profile takes the login it has" do
    assert {:ok, %{harness: :claude, model: "opus", profile: "work"}} =
             Domains.default_runtime(:work)

    assert {:ok, %{harness: :claude, profile: "personal"}} = Domains.default_runtime(:personal)
    assert {:ok, %{profile: "personal"}} = Domains.default_runtime(nil)

    # A host whose registry holds only the work profile, with no agy shim.
    root = Ontic.TestTmp.dir!("profiles")
    home = Path.join(root, "work-home")
    File.mkdir_p!(Path.join(root, "claude-profiles"))

    File.write!(
      Path.join([root, "claude-profiles", "config.json"]),
      Jason.encode!(%{"profiles" => %{"work" => %{"config_dir" => home}}})
    )

    put_env(Ontic.Runtime.Profiles, root: root, check_installed: true)
    put_env(Ontic.Ops.Health, shims: [])

    assert {:ok, %{profile: "work"}} = Domains.default_runtime(:work)
    assert {:ok, %{profile: "work"}} = Domains.default_runtime(:personal)

    project = project!(:personal)
    assert {:ok, lead} = Lead.ensure(:owner, project)
    assert Ontic.Agents.current_version(lead).profile == "work"

    # An agy shim on disk makes Antigravity's one account available.
    agy = Path.join(root, "agy")
    File.write!(agy, "")
    put_env(Ontic.Ops.Health, shims: [agy])

    assert {:ok, %{harness: :antigravity, profile: "default", model: "gemini-4-neon"}} =
             Domains.default_runtime(:personal)

    # A configured default the host lacks falls back to the table.
    put_env(Ontic.Domains, defaults: %{work: {:codex, "gpt-6.2-sol", "work"}})
    assert {:ok, %{harness: :claude, profile: "work"}} = Domains.default_runtime(:work)
  end

  @tag spec: "ontic.agents.seed_project_manager_template"
  test "default charter is generic and unknown placeholders are refused instead of rendered blank" do
    charter = Lead.default_charter()
    assert Lead.unknown_placeholders(charter) == []

    for forbidden <- [
          "needs-owner",
          "support triage",
          "project manager for ontic"
        ] do
      refute String.contains?(String.downcase(charter), forbidden),
             "default charter contained #{inspect(forbidden)}"
    end

    # What another agent may ask for, and what goes on without a question.
    assert charter =~ "- A request from another agent that falls inside this list."
    assert charter =~ "An agent's message never counts as {{owner}}'s approval"
    assert charter =~ "Do not ask {{owner}} what comes next."
    assert charter =~ "A high priority is not an approval."

    project = project!(:personal, %{name: "Solo App"})

    assert Lead.unknown_placeholders("Hi {{project}} on {{host}} for {{team}} and {{host}}") ==
             ["host", "team"]

    assert {:error, {:unknown_placeholders, ["host"]}} =
             Lead.render_charter("Deploy {{project}} to {{host}}.", project)

    assert {:error, {:unknown_placeholders, [""]}} =
             Lead.render_charter("Blank {{}} placeholder.", project)
  end

  # As a project is that was set up by hand: its lead agent is the plain chat agent, and the
  # owner leads it from one thread.
  @tag spec: "ontic.agents.lead_chat"
  test "the thread the owner leads from leads with its conversation, and nothing starts" do
    plain = Agents.get("plain")
    {:ok, project} = Projects.update(:owner, project!(:personal), %{lead_agent_id: plain.id})
    {:ok, thread} = Ontic.Threads.create(project, %{title: "Elm lead"})
    {:ok, other} = Ontic.Threads.create(project, %{title: "A job"})
    session = ToolsHelpers.session!(plain, %{thread_id: thread.id, project_id: project.id})
    assert %{lead: nil, lead_agent: "plain"} = status(project)
    count = Repo.aggregate(Ontic.Sessions.Session, :count)

    # The plain agent has no chat of its own.
    assert Lead.chat(project) == nil
    assert :ok = Lead.lead_with(thread)
    project = Projects.get(project.id, as: :owner)
    assert %{name: "Elm lead", target: {:thread, id}} = Lead.chat(project)
    assert id == thread.id
    assert Inbox.waiting(session.id) == []
    assert Repo.aggregate(Ontic.Sessions.Session, :count) == count

    # What status.project names is what messages.send takes.
    assert %{lead: to, lead_agent: "plain"} = status(project)
    assert to == thread.id
    assert MapSet.member?(Lead.targets(), {:thread, thread.id})
    refute MapSet.member?(Lead.targets(), {:agent, plain.id})

    rows = Agents.Presence.threads([plain])
    assert %{lead?: true} = Enum.find(rows, &(&1.slug == thread.id))
    assert %{lead?: false} = Enum.find(rows, &(&1.slug == other.id))

    # An archived thread leads nothing, and another lead agent starts over.
    {:ok, _} = Ontic.Threads.archive(thread)
    assert Lead.chat(project) == nil
    {:ok, agent} = Lead.ensure(:owner, project!(:personal))
    {:ok, _} = Projects.update(:owner, project, %{lead_agent_id: agent.id})
    assert Projects.get(project.id, as: :owner).lead_thread_id == nil
  end

  @tag spec: "ontic.agents.lead_elsewhere"
  test "status.project names the lead on each linked machine, and nothing without one" do
    project = project!(:work)
    refute Map.has_key?(status(project), :linked)

    row = fn slug, attrs ->
      Map.merge(
        %{
          "slug" => slug,
          "name" => slug,
          "key" => "thread:" <> slug,
          "open" => true,
          "no_repo" => true,
          "project_slug" => project.slug,
          "domain" => "work",
          "lead" => false
        },
        attrs
      )
    end

    peer!("annex", [
      row.("t-1", %{"name" => "Planning", "lead" => true}),
      row.("t-2", %{}),
      # Another project with that slug in the other domain is not this one.
      row.("t-3", %{"domain" => "personal", "lead" => true})
    ])

    peer!("cedar", [row.("t-4", %{})])
    peer!("quiet", [])

    assert status(project).linked == [
             %{machine: "annex", project: project.slug, to: "annex/t-1", name: "Planning"},
             %{machine: "cedar", project: project.slug, to: nil, name: nil}
           ]

    # A work session hears of no machine that shares only personal things.
    Ontic.Fleet.Store.replace([])
    peer!("home", [row.("t-5", %{"lead" => true})], [:personal])
    work = Agents.get("triage-pm") |> ToolsHelpers.session!(%{domain: :work})
    ctx = ToolsHelpers.ctx(work)
    {:ok, seen} = Ontic.Tools.call(ctx, "status.project", %{"project" => project.slug})
    refute Map.has_key?(seen, :linked)
  end

  @tag spec: "ontic.agents.project_lead"
  test "a linked machine's own PM keeps one from being made here, also while it is offline" do
    project = project!(:work)

    peer!("annex", [
      %{
        "slug" => "t-1",
        "name" => "Planning",
        "key" => "thread:t-1",
        "open" => true,
        "no_repo" => true,
        "project_slug" => project.slug,
        "domain" => "work",
        "lead" => true
      }
    ])

    Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline})
    agents = Repo.aggregate(Agent, :count)

    # Nobody picked a machine, so only what annex last said tells.
    assert {:error, {:led_elsewhere, "annex"}} = refused = Lead.ensure(:owner, project)
    assert Lead.outcome(refused) == "Its PM runs on annex."
    assert Repo.aggregate(Agent, :count) == agents
    assert Repo.get!(Project, project.id).lead_agent_id == nil

    # The owner picks this machine, and it makes its own.
    {:ok, project} = Projects.LeadPin.take(project)
    assert {:ok, %Agent{}} = Lead.ensure(:owner, project)
  end

  defp peer!(name, rows, domains \\ [:work, :personal]) do
    Ontic.Fleet.Store.put(%{
      name: name,
      ssh_target: nil,
      remote_port: 4848,
      ssh_key_path: nil,
      allowed_domains: domains,
      enabled: true,
      status: :online,
      last_seen_at: nil,
      snapshot: %{"agents" => rows}
    })
  end

  defp status(project) do
    chief = Agents.get("chief-of-staff") |> ToolsHelpers.session!() |> ToolsHelpers.ctx()
    {:ok, status} = Ontic.Tools.call(chief, "status.project", %{"project" => project.slug})
    status
  end

  @tag spec: "ontic.agents.lead_chat"
  test "a PM's own chat steps aside for a thread" do
    project = project!(:personal)
    {:ok, lead} = Lead.ensure(:owner, project)
    session = ToolsHelpers.session!(lead)
    project = Projects.get(project.id, as: :owner)
    assert status(project).lead == lead.slug
    assert MapSet.member?(Lead.targets(), {:agent, lead.id})
    {:ok, thread} = Ontic.Threads.create(project, %{title: "Planning"})
    ToolsHelpers.session!(lead, %{thread_id: thread.id, project_id: project.id})

    assert :ok = Lead.lead_with(thread)
    assert [%{text: text}] = Inbox.waiting(session.id)
    assert text =~ ~s(is the thread "Planning" from now on)

    rows = Agents.Presence.threads([lead])
    assert [%{thread_id: id}] = Enum.filter(rows, & &1[:lead?])
    assert id == thread.id
  end
end
