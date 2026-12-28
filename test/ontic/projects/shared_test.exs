defmodule Ontic.Projects.SharedTest do
  # What a link for work may see of the personal domain: one opened project, and nothing that
  # also belongs to a closed one.
  use Ontic.DataCase, async: true

  @moduletag :projects
  @moduletag spec: "ontic.access.req.shared_project"

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, Ledger, Projects, Repo, Threads}
  alias Ontic.Projects.Shared
  alias Ontic.Repo.Dialect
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

  defp former(id) do
    Repo.all(
      from f in "former_projects",
        where: f.thing_id == type(^id, Ecto.UUID),
        select: type(f.project_id, Ecto.UUID)
    )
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

  # The database keeps the list in the statement that changes the project, so this holds for
  # every writer: filing, the move menu, an accepted proposal, a tool, a start of a worker again.
  @tag leak: 20
  test "whatever writes the project of a thing leaves the one before in the list", c do
    thread = thread!(c.closed, c.pm)
    worker = worker!("larkspur-7", c.closed)
    agent = agent!("mover", c.closed)

    for {schema, row, kind, key} <- [
          {Threads.Thread, thread, :thread, thread.id},
          {Worker, worker, :worker, "larkspur-7"},
          {Agents.Agent, agent, :agent, agent.id}
        ] do
      row = from r in schema, where: r.id == ^row.id
      write!(fn -> Repo.update_all(row, set: [project_id: nil]) end)
      write!(fn -> Repo.update_all(row, set: [project_id: c.opened.id]) end)
      refute open?(kind, key), "#{kind}"
      assert former(Repo.one(row).id) == [c.closed.id]
      # Written again without a change, it leaves nothing.
      write!(fn -> Repo.update_all(row, set: [project_id: c.opened.id]) end)
      assert former(Repo.one(row).id) == [c.closed.id]
    end

    refute open?(:thread, thread!(c.opened, agent).id)
  end

  @tag leak: 20
  test "a thread filed away and back, and an agent, stay closed for good", c do
    session = &session!(c.pm, %{thread_id: &1.id, project_id: c.opened.id})
    {:ok, loose} = Threads.create_standalone(%{title: "A plan"}, by: :owner)

    for thread <- [loose, thread!(c.opened, c.pm)] do
      session = session.(thread)
      {:ok, there} = Threads.attach_project(thread, c.closed)
      refute open?(:thread, thread.id)
      {:ok, back} = Threads.attach_project(there, c.opened)
      assert back.project_id == c.opened.id
      refute open?(:thread, thread.id)
      refute open?(:session, session.id)
    end

    assert open?(:agent, c.pm.id)
    {:ok, _} = Agents.update(:owner, c.pm, %{project_id: c.closed.id}, 1)
    {:ok, _} = Agents.update(:owner, Agents.get(c.pm.slug), %{project_id: c.opened.id}, 2)
    refute open?(:agent, c.pm.id)
  end

  @tag leak: 21
  test "a conversation that came from another machine or from the disk closes its thread", c do
    for {was, open?} <- [
          {%{pointer: %{"harness" => "claude", "id" => "a", "from" => "annex"}}, false},
          {%{source: "external", pointer: %{"harness" => "claude", "id" => "b"}}, false},
          {%{pointer: %{"harness" => "claude", "id" => "c"}}, true}
        ] do
      thread = thread!(c.opened, c.pm)
      now = session!(c.pm, %{thread_id: thread.id, project_id: c.opened.id, status: :ended})
      session!(c.pm, Map.merge(was, %{thread_id: thread.id, project_id: nil, status: :ended}))
      assert open?(:thread, thread.id) == open?
      assert open?(:session, now.id) == open?
    end
  end

  test "a thread that arrived with no conversation is closed too, title and all", c do
    pack = %{"title" => "The hedge", "harness" => "claude", "permission" => "ask"}
    move = Ecto.UUID.generate(version: 7)
    assert {:ok, thread} = Threads.Away.arrive(move, pack, c.opened, nil, "studio")
    assert thread.project_id == c.opened.id
    refute open?(:thread, thread.id)
  end

  @tag leak: 20
  test "the chat of an agent that led a closed project stays closed, its threads do not", c do
    thread = thread!(c.opened, c.pm)
    chat = session!(c.pm, %{})
    assert open?(:agent, c.pm.id)
    {:ok, led} = Projects.update(:owner, c.closed, %{lead_agent_id: c.pm.id})
    refute open?(:thread, thread.id)
    {:ok, _} = Projects.update(:owner, led, %{lead_agent_id: c.clerk.id})

    refute open?(:agent, c.pm.id)
    refute open?(:session, chat.id)
    assert open?(:thread, thread.id)
  end

  test "a former project of the link's own domain closes nothing, one that is gone does", c do
    thread = thread!(project!("Bramble", :work), c.pm)
    {:ok, thread} = Threads.attach_project(thread, c.opened)

    thread =
      write!(fn -> thread |> Ecto.Changeset.change(agent_id: c.pm.id) |> Repo.update!() end)

    assert open?(:thread, thread.id)

    gone = %{
      thing_id: Dialect.stored_id(thread.id),
      project_id: Dialect.stored_id(Ecto.UUID.generate())
    }

    Repo.insert_all("former_projects", [gone])
    refute open?(:thread, thread.id)
  end

  test "the general agent leads both, and each of its threads is judged by itself", c do
    plain = Agents.get(Threads.plain_slug())
    assert plain.project_id == nil
    lead = thread!(c.opened, plain)
    other = thread!(c.closed, plain)
    moved = thread!(c.opened, plain)
    session!(plain, %{thread_id: moved.id, project_id: c.closed.id, status: :ended})

    lead_by =
      &elem(Projects.update(:owner, &1, %{lead_agent_id: plain.id, lead_thread_id: &2.id}), 1)

    opened = lead_by.(c.opened, lead)
    lead_by.(c.closed, other)

    assert open?(:thread, lead.id)
    refute open?(:thread, other.id)
    refute open?(:thread, moved.id)
    refute open?(:agent, plain.id)
    refute open?(:project, c.closed.id)
    assert %{target: {:thread, id}} = :work |> Shared.with_link() |> Shared.lead(opened)
    assert id == lead.id

    # With a project of its own it is an agent as every other one.
    write!(fn -> plain |> Ecto.Changeset.change(project_id: c.closed.id) |> Repo.update!() end)
    refute open?(:thread, lead.id)
  end
end
