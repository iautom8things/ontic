Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Terminals.ConversationTest do
  # Whose a terminal is: a thread's, an agent's own chat's or a worker's, and when it goes.
  use Ontic.RuntimeCase, async: true

  import Ontic.WorkersHelpers

  alias Ontic.{Agents, Repo, Terminals, Threads, Workers}
  alias Ontic.FakeTerminals, as: Fake
  alias Ontic.Terminals.Terminal

  @moduletag :runtime
  @moduletag spec: "ontic.terminals.rows"

  setup do
    Ontic.TestEnv.put(Terminals, backends: [{"fake", Fake}])
    :ok
  end

  defp open!(key) do
    {:ok, terminal} = Terminals.create(key, :work, %{origin: :human, cwd: "/work/app"})
    terminal
  end

  defp ended_worker!(s) do
    ref = "bw-term#{System.unique_integer([:positive])}"
    session = worker_session!(ref, %{project_id: s.triage.id})

    insert_worker!(%{
      ticket_ref: ref,
      repo: "/tmp/triage",
      worktree: "/tmp/triage-#{ref}",
      domain: :work,
      project_id: s.triage.id,
      status: :started,
      session_id: session.id
    })

    session
    |> Ecto.Changeset.change(status: :ended, end_reason: :finished, ended_at: DateTime.utc_now())
    |> Repo.update!()

    ref
  end

  defp agent!(s) do
    slug = "bosun-#{System.unique_integer([:positive])}"
    login = %{harness: :claude, model: "opus", profile: "work", permission: :ask}
    agent = Map.merge(login, %{slug: slug, name: "Bosun", kind: :chat, project_id: s.triage.id})
    {:ok, %{agent: agent}} = Agents.create(:owner, agent)
    agent
  end

  test "a thread, an agent's own chat and a worker each have their own", %{seeded: s} do
    {:ok, thread} = Threads.create(s.triage, %{title: "Tide tables"}, by: :owner)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())

    for key <- ["thread:" <> thread.id, "chat:" <> agent!(s).id, "worker:" <> ended_worker!(s)] do
      %{id: id} = terminal = open!(key)
      assert Terminals.key(terminal) == key
      assert_received {:terminals_changed, ^key}
      assert [%{id: ^id}] = Terminals.list(key)
      assert [%{id: ^id}] = Terminals.shown(key)
    end

    # A row of no conversation, or of two, is none.
    row = %{domain: :work, backend: "fake", backend_ref: %{}, origin: :human}

    for whose <- [%{}, %{thread_id: thread.id, ticket_ref: "bw-1"}],
        do: assert({:error, _} = row |> Map.merge(whose) |> Terminal.new() |> Repo.insert())
  end

  test "an agent's terminals end with the agent, and those of its threads stay", %{seeded: s} do
    agent = agent!(s)
    terminal = open!("chat:" <> agent.id)
    {:ok, thread} = Threads.create(s.triage, %{title: "Tide tables"}, by: :owner)
    other = open!("thread:" <> thread.id)
    {:ok, _archived} = Agents.archive(:owner, agent)
    assert Terminals.get(terminal.id) == nil
    assert {:error, :gone} = Terminals.facts(terminal)
    assert Terminals.get(other.id)
  end

  test "a worker's terminals stay when its session ended, and end when it is stopped", c do
    ref = ended_worker!(c.seeded)
    terminal = open!("worker:" <> ref)
    assert Terminals.get(terminal.id)
    assert {:ok, _} = Workers.stop(Workers.owner(), ref)
    assert Terminals.get(terminal.id) == nil
    assert {:error, :gone} = Terminals.facts(terminal)
  end

  test "a worker's terminals end when its worktree goes", c do
    ref = ended_worker!(c.seeded)
    terminal = open!("worker:" <> ref)
    :ok = Workers.apply_moves(ref, [:branch_deleted], DateTime.utc_now())
    assert Terminals.get(terminal.id)
    :ok = Workers.apply_moves(ref, [:worktree_removed], DateTime.utc_now())
    assert Terminals.get(terminal.id) == nil
  end
end
