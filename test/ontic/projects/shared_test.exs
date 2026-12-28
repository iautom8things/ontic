defmodule Ontic.Projects.SharedTest do
  # What a link for work may see of the personal domain: one opened project, and nothing that
  # also belongs to a closed one.
  use Ontic.DataCase, async: true

  @moduletag :projects
  @moduletag spec: "ontic.access.req.shared_project"

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, Ledger, Projects, Repo, Threads}
  alias Ontic.Projects.Shared
  alias Ontic.Workers.Worker

  setup do
    Ontic.ToolsHelpers.seed!()
    opened = project!("Larkspur", :personal)
    {:ok, opened} = Projects.update_autonomy(:owner, opened, %{"linked_messages" => true})
    closed = project!("Quillfeather", :personal)
    pm = agent!("larkspur-pm", opened)
    {:ok, opened: opened, closed: closed, pm: pm, clerk: agent!("quillfeather-pm", closed)}
  end

  defp project!(name, domain) do
    {:ok, project} =
      Projects.create(:owner, %{name: name, slug: String.downcase(name), domain: domain})

    project
  end

  defp agent!(slug, project) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug,
        name: slug,
        kind: :chat,
        project_id: project && project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    agent
  end

  defp thread!(project, agent, fields \\ %{}) do
    {:ok, thread} = Threads.create(project, %{title: "A plan"}, by: :owner)

    write!(fn ->
      thread |> Ecto.Changeset.change(Map.put(fields, :agent_id, agent.id)) |> Repo.update!()
    end)
  end

  defp worker!(ref, project) do
    write!(fn ->
      Repo.insert!(%Worker{
        ticket_ref: ref,
        project_id: project && project.id,
        domain: :personal,
        repo: "/tmp/one",
        status: :started,
        queued_at: DateTime.utc_now()
      })
    end)
  end

  defp write!(run) do
    {:ok, {_change, row}} =
      Ledger.transact({:system, :test}, "A fixture", fn _change -> {:ok, run.()} end)

    row
  end

  defp open?(kind, id, only \\ :work), do: only |> Shared.with_link() |> Shared.open?(kind, id)

  test "the opened project and what is its alone", %{opened: opened, pm: pm} do
    thread = thread!(opened, pm)
    session = session!(pm, %{thread_id: thread.id})
    helper = session!(pm, %{kind: :helper, parent_session_id: session.id, project_id: nil})
    worker!("larkspur-7", opened)
    chat = session!(pm, %{})

    for {kind, id} <- [
          project: opened.id,
          agent: pm.id,
          thread: thread.id,
          session: session.id,
          session: helper.id,
          session: chat.id,
          worker: "larkspur-7"
        ] do
      assert open?(kind, id), "#{kind}"
      refute open?(kind, id, nil)
      # A link for personal has it anyway, and shares nothing of its own domain this way.
      refute open?(kind, id, :personal)
    end

    {:ok, _} = Projects.update_autonomy(:owner, opened, %{"linked_messages" => false})
    refute open?(:project, opened.id)
    refute open?(:thread, thread.id)
  end

  test "a closed project, and what has none", %{closed: closed, clerk: clerk, opened: opened} do
    thread = thread!(closed, clerk)
    worker!("quillfeather-7", closed)
    worker!("loose-7", nil)
    loose = agent!("loose", nil)
    session = session!(loose, %{project_id: nil})

    for {kind, id} <- [
          project: closed.id,
          agent: clerk.id,
          agent: loose.id,
          thread: thread.id,
          session: session.id,
          worker: "quillfeather-7",
          worker: "loose-7",
          thread: Ecto.UUID.generate(),
          thread: nil
        ],
        do: refute(open?(kind, id), "#{kind}")

    # Leading an opened project alone does not open a chat with none of its own.
    {:ok, _} = Projects.update(:owner, opened, %{lead_agent_id: loose.id})
    refute open?(:agent, loose.id)
    assert open?(:thread, thread!(opened, loose).id)
  end

  @tag leak: 8
  test "an agent that also leads a closed project closes all of its things", c do
    thread = thread!(c.opened, c.pm)
    worker!("larkspur-7", c.opened)
    session = session!(c.pm, %{kind: :worker, ticket_ref: "larkspur-7"})
    {:ok, _} = Projects.update(:owner, c.closed, %{lead_agent_id: c.pm.id})

    refute open?(:agent, c.pm.id)
    refute open?(:thread, thread.id)
    refute open?(:session, session.id)
    refute open?(:worker, "larkspur-7")
    assert open?(:project, c.opened.id)
  end

  @tag leak: 3
  test "a thread that an agent of a closed project runs in the opened one", c do
    thread = thread!(c.opened, c.clerk)
    refute open?(:thread, thread.id)
    refute open?(:session, session!(c.clerk, %{thread_id: thread.id, project_id: c.opened.id}).id)
  end

  @tag leak: 5
  test "a thread, a chat and a worker that came from a closed project", c do
    moved = thread!(c.opened, c.pm)
    now = session!(c.pm, %{thread_id: moved.id, project_id: c.opened.id})
    assert open?(:thread, moved.id)
    session!(c.pm, %{thread_id: moved.id, project_id: c.closed.id, status: :ended})
    refute open?(:thread, moved.id)
    refute open?(:session, now.id)

    assert open?(:agent, c.pm.id)
    session!(c.pm, %{project_id: c.closed.id, status: :ended})
    refute open?(:agent, c.pm.id)

    worker!("larkspur-7", c.opened)
    assert open?(:worker, "larkspur-7")
    template = Agents.get("worker")
    session!(template, %{kind: :worker, ticket_ref: "larkspur-7", project_id: c.closed.id})
    refute open?(:worker, "larkspur-7")
  end
end
