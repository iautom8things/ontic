defmodule Ontic.StandaloneThreadsTest do
  # Standalone threads (ontic.runtime.session.req.standalone_threads): a
  # chat with no project on the host's general chat agent, which the owner can
  # file under a project later and take out again.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{FakeHarness, Paths, Repo, Runtime, Threads}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  @tag spec: "ontic.runtime.session.req.standalone_threads"
  test "a standalone thread takes the chief's picks, runs on a work login too and archives cleanly",
       %{seeded: s} do
    # A New thread talks to the plain chat agent; these threads name the chief.
    assert Threads.default_agent().slug == "plain"

    assert {:ok, %Thread{} = thread} =
             Threads.create_standalone(%{agent: "chief-of-staff"}, by: :owner)

    version = Ontic.Agents.current_version(s.chief)

    assert {thread.project_id, thread.agent_id} == {nil, s.chief.id}

    assert {thread.harness, thread.profile, thread.model, thread.permission} ==
             {version.harness, version.profile, version.model, version.permission}

    assert Repo.aggregate(from(x in Session, where: x.thread_id == ^thread.id), :count) == 0
    assert Threads.label(thread, s.chief.name) == "New thread"
    assert thread.id in Enum.map(Threads.list_standalone(), & &1.id)
    refute thread.id in Enum.map(Threads.list_for_project(s.triage), & &1.id)

    row = Enum.find(Ontic.Agents.Presence.threads(Ontic.Agents.list()), &(&1.slug == thread.id))
    assert {row.key, row.name, row.presence} == {{:thread, thread.id}, "New thread", :off}

    assert {:ok, %{profile: "work"}} =
             Threads.create_standalone(%{agent: "chief-of-staff", profile: "work"}, by: :owner)

    assert {:error, :no_agent} = Threads.create_standalone(%{agent: "worker"})

    {:ok, _archived} = Threads.archive(thread)
    refute thread.id in Enum.map(Threads.list_standalone(), & &1.id)
    assert thread.id in Enum.map(Threads.list_standalone(archived: true), & &1.id)
  end

  @tag spec: "ontic.runtime.session.req.standalone_threads"
  test "a standalone thread runs under its own key and workdir with no project", %{seeded: s} do
    {:ok, thread} = Threads.create_standalone(%{agent: "chief-of-staff"}, by: :owner)

    id = start!(s.chief, thread_id: thread.id)
    row = Repo.get!(Session, id)

    assert {row.thread_id, row.project_id} == {thread.id, nil}
    assert row.cwd == Paths.thread_workdir("chief", thread.id)
    assert Runtime.lookup({:thread, thread.id}) == id
    refute Runtime.lookup({:chat, s.chief.id}) == id
  end

  @tag spec: "ontic.runtime.session.req.standalone_threads"
  test "filing it under a project keeps its agent and its conversation, and No project takes it out",
       %{seeded: s} do
    {:ok, thread} = Threads.create_standalone(%{agent: "chief-of-staff"}, by: :owner)
    cwd = Paths.thread_workdir("chief", thread.id)

    earlier =
      session!(s.chief, %{
        thread_id: thread.id,
        status: :ended,
        end_reason: :idle,
        ended_at: DateTime.utc_now(),
        harness_session_id: "h-standalone",
        pointer: %{"id" => "h-standalone"},
        cwd: cwd
      })

    assert {:ok, filed} = Threads.attach_project(thread, s.triage)
    assert {filed.project_id, filed.agent_id} == {s.triage.id, s.chief.id}
    assert Threads.list_for_project(s.triage) |> Enum.map(& &1.id) |> Enum.member?(thread.id)

    row = Repo.get!(Session, start!(s.chief, thread_id: thread.id))
    assert {row.project_id, row.parent_session_id, row.cwd} == {s.triage.id, earlier.id, cwd}

    assert {:ok, %Thread{project_id: nil}} = Threads.attach_project(filed, nil)

    # A PM's thread leaves its PM behind.
    pm_thread = elem(Threads.create(s.triage, %{}, by: :owner), 1)
    assert {:ok, out} = Threads.attach_project(pm_thread, nil)
    assert {out.project_id, out.agent_id} == {nil, Threads.default_agent().id}
  end

  @tag spec: "ontic.runtime.session.req.standalone_threads"
  test "filing a work chat under a personal project and back keeps the original transcript clean",
       %{seeded: s, log: log} do
    {:ok, shared} =
      Ontic.Projects.create(:owner, %{
        name: "Shared",
        domain: :personal
      })

    home = Ontic.TestTmp.dir!("roundtrip")
    {agent, thread, original} = work_chat(nil, :idle, home)
    append_turn(home, original.harness_session_id, "work only")
    {:ok, filed} = Threads.attach_project(thread, shared)
    id = start!(agent, thread_id: thread.id)
    await_event(id, {:session_started, _})
    private = Repo.get!(Session, id)
    append_turn(home, private.harness_session_id, "private turn")
    :ok = Runtime.end_session(id, :idle)
    await_status(id, :ended)

    {:ok, _} = Threads.attach_project(filed, s.triage)
    work_id = start!(agent, thread_id: thread.id)
    await_event(work_id, {:session_started, _})
    ctx = Ontic.Tools.Context.for_session(Repo.get!(Session, work_id))

    assert {:ok, %{messages: [%{text: "work only"}]}} =
             Ontic.Tools.Conversations.call(
               "conversations.read",
               %{"session" => original.id},
               ctx
             )

    assert {:error, denial} =
             Ontic.Tools.Conversations.call("conversations.read", %{"session" => id}, ctx)

    assert denial =~ "personal domain"
    assert [%{"resume" => nil}, %{"resume" => nil}] = FakeHarness.starts(log)
    refute private.harness_session_id == original.harness_session_id
    # The conversation goes into the project with its thread, and the project's
    # own text stays there when the thread leaves.
    assert private.handoff_from_id == original.id
    assert is_nil(ctx.session.handoff_from_id)
  end

  defp append_turn(home, id, text) do
    dir = Path.join([home, "projects", "work"])
    File.mkdir_p!(dir)

    line =
      Jason.encode!(%{
        type: "assistant",
        uuid: Ecto.UUID.generate(),
        message: %{
          id: Ecto.UUID.generate(),
          role: "assistant",
          content: [%{type: "text", text: text}]
        }
      })

    File.write!(Path.join(dir, id <> ".jsonl"), [line, "\n"], [:append])
  end

  defp work_chat(project, reason, home) do
    agent = Threads.default_agent()

    {:ok, thread} =
      Threads.create_standalone(
        %{agent: agent, harness: :claude, model: "opus", profile: "work"},
        by: :owner
      )

    thread = if project, do: elem(Threads.attach_project(thread, project), 1), else: thread

    previous =
      session!(agent, %{
        thread_id: thread.id,
        project_id: thread.project_id,
        domain: :work,
        harness: thread.harness,
        model: thread.model,
        profile: thread.profile,
        status: :ended,
        end_reason: reason,
        ended_at: DateTime.utc_now(),
        harness_session_id: "h-work",
        pointer: %{"id" => "h-work", "harness" => "claude", "home" => home},
        cwd: Paths.thread_workdir("chief", thread.id)
      })

    {agent, thread, previous}
  end

  @tag spec: "ontic.runtime.session.req.standalone_threads"
  test "the first message names an untitled standalone thread, cut at a word" do
    {:ok, thread} = Threads.create_standalone(%{agent: "chief-of-staff"}, by: :owner)

    text =
      "\n  Draft the plan   for moving the poller onto the new fleet outbox before Friday\nmore"

    assert {:ok, named} = Threads.name_from_message(thread, text)
    assert named.title == "Draft the plan for moving the poller onto the new fleet…"
    assert {:ok, ^named} = Threads.name_from_message(named, "Something else")

    # A greeting names it until a message says more (ontic.house.req.first_name).
    {:ok, short} = Threads.create_standalone(%{agent: "chief-of-staff"}, by: :owner)

    assert {:ok, %Thread{title: "Hi there"} = short} =
             Threads.name_from_message(short, "Hi there")

    assert {:ok, %Thread{title: "Check the backup ran last night"}} =
             Threads.name_from_message(short, "Check the backup ran last night")
  end
end
