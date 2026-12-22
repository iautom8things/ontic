Code.require_file("../worktrees/fixtures.exs", __DIR__)

defmodule Ontic.Threads.MoveTest do
  # MODELS1: a New thread talks to the plain chat agent, may run on any
  # mapped profile, and moves into a project when its agent asks and
  # the owner says yes.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  import Ontic.WorktreeFixtures

  alias Ontic.{Agents, Domains, Pending, Projects, Threads, Tools}
  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.Jobs.WorktreeCreate
  alias Ontic.Threads.Move

  defp plain_thread!(attrs \\ %{}) do
    {:ok, thread} = Threads.create_standalone(attrs, by: :owner)
    thread
  end

  defp propose(thread, slug, reason \\ "This is the retry work.") do
    session = Ontic.ToolsHelpers.session!(Agents.get("plain"), %{thread_id: thread.id})

    Tools.call(Ontic.ToolsHelpers.ctx(session), "thread.propose_project", %{
      "project" => slug,
      "reason" => reason
    })
  end

  defp lone_project!(domain) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Lone #{u}", slug: "lone-#{u}", domain: domain})

    project
  end

  @tag spec: "ontic.runtime.session.req.plain_thread"
  test "a New thread talks to the plain agent, which has no chat of its own and wears its harness's mark" do
    plain = Agents.get("plain")
    thread = plain_thread!()

    assert thread.agent_id == plain.id
    assert Threads.default_agent().slug == "plain"

    assert Agents.current_version(plain).tools == [
             "thread.*",
             "projects.list",
             "status.threads",
             "status.sessions",
             "status.instances",
             "conversations.read",
             "watches.*",
             "helpers.*",
             "decisions.*",
             "commitments.*"
           ]

    assert Agents.current_version(plain).mcpd_mounts in [nil, []]
    assert Icon.mark_for(plain) == :harness

    rows = Presence.threads(Agents.list())
    refute Enum.any?(rows, &(&1.key == {:chat, plain.id}))

    assert %{mark: :harness, name: "New thread"} =
             Enum.find(rows, &(&1.key == {:thread, thread.id}))

    # The chief of staff's own standalone threads keep their agent.
    {:ok, chief} = Threads.create_standalone(%{agent: "chief-of-staff"}, by: :owner)
    assert chief.agent_id == Agents.get("chief-of-staff").id
  end

  @tag spec: "ontic.domains.req.plain_thread_any_profile"
  test "a plain thread may run on a work profile; the chief's thread still may not" do
    thread = plain_thread!()

    assert Domains.allowed?(:plain, {:claude, "work"})

    assert Domains.refusal(:plain, {:claude, "nope"}) ==
             "nope has no domain yet, so it counts as work."

    assert {:ok, %{profile: "work"}} =
             Threads.update(thread, %{profile: "work"}, by: :owner)

    {:ok, chief} = Threads.create_standalone(%{agent: "chief-of-staff"}, by: :owner)

    assert {:error, {:refused, _rule}} =
             Threads.update(chief, %{profile: "work"}, by: :owner)
  end

  @tag spec: "ontic.tools.propose_project"
  @tag spec: "ontic.runtime.session.req.move_into_project"
  test "the agent's ask is one open item per thread, which waits on the owner's row" do
    thread = plain_thread!()
    project = lone_project!(:personal)

    assert {:ok, %{proposal_id: first, asked: "Asked Owner." <> _}} =
             propose(thread, project.slug)

    assert {:ok, %{proposal_id: second}} = propose(thread, project.slug, "Newer reason.")

    assert %{status: :settled} = Pending.get(first)

    assert %{status: :open, kind: :thread_move, refs: %{"reason" => "Newer reason."}} =
             Pending.get(second)

    row = Enum.find(Presence.threads(Agents.list()), &(&1.key == {:thread, thread.id}))
    assert row.waiting == 1

    assert {:error, "No project has the slug nowhere" <> _} = propose(thread, "nowhere")

    {:ok, filed} = Threads.create(project_with_pm!(), %{}, by: :owner)
    assert {:error, _} = Move.propose(:owner, filed, project.slug, "x")
  end

  @tag spec: "ontic.runtime.session.req.move_into_project"
  test "yes files the thread under the project and hands it to the PM; the project's rule decides the profile" do
    thread = plain_thread!(%{profile: "work"})
    project = project_with_pm!(:personal)
    {:ok, %{proposal_id: id}} = propose(thread, project.slug)

    # work is a work profile, which never runs a personal project.
    assert {:error, "Work profiles never run personal projects."} = Move.accept(id)
    assert %{project_id: nil} = Threads.get(thread.id)

    assert {:ok, moved} = Move.accept(id, {:claude, "personal"})
    assert moved.project_id == project.id
    assert moved.agent_id == project.lead_agent_id
    assert {moved.harness, moved.profile} == {:claude, "personal"}
    assert moved.worktree_state == nil
    assert %{status: :settled, receipt: "Attached to " <> _} = Pending.get(id)
    assert {:error, "This ask was already answered."} = Move.accept(id)
  end

  @tag spec: "ontic.runtime.session.req.move_into_project"
  test "a repo project binds the thread to a new worktree on thread/<id>, never the main checkout" do
    repo = repo!()
    %{project: project} = project!(repo)
    thread = plain_thread!()
    {:ok, %{proposal_id: id}} = propose(thread, project.slug)

    assert {:ok, moved} = Move.accept(id)
    branch = Move.branch(thread)
    assert branch =~ ~r/\Athread\/[0-9a-f]{6}\z/
    assert %{worktree_state: :pending, worktree_branch: ^branch, worktree: nil} = moved

    assert_enqueued(
      worker: WorktreeCreate,
      args: %{repo: repo, branch: branch, stack: false, thread_id: thread.id}
    )
  end

  defp project_with_pm!(domain \\ :work) do
    u = System.unique_integer([:positive])
    project = lone_project!(domain)

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "move-pm-#{u}",
        name: "Move PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    project
  end
end
