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

  test "a new one hears the name of its conversation, and which terminals are there", c do
    s = c.seeded
    {:ok, thread} = Threads.create(s.triage, %{title: "Tide tables"}, by: :owner)
    agent = agent!(s)
    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work, :personal])
    first = open!("thread:" <> thread.id)
    assert %{tab: "Tide tables (work)", beside: []} = Fake.spec(first.backend_ref)
    other = open!("chat:" <> agent.id)
    last = first.backend_ref
    assert %{tab: "Bosun (work)", beside: [], last: ^last} = Fake.spec(other.backend_ref)

    # A machine with one domain has no use for its name.
    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work])
    second = open!("thread:" <> thread.id)
    last = other.backend_ref

    assert %{tab: "Tide tables", beside: [beside], last: ^last} = Fake.spec(second.backend_ref)
    assert beside == first.backend_ref
    ref = ended_worker!(s)
    assert %{tab: ^ref} = Fake.spec(open!("worker:" <> ref).backend_ref)
  end

  test "one that ended unseen takes no place from a new one", %{seeded: s} do
    {:ok, thread} = Threads.create(s.triage, %{title: "Tide tables"}, by: :owner)
    key = "thread:" <> thread.id
    [gone | _] = for _ <- 1..Terminals.most(), do: open!(key)
    assert {:error, :full} = Terminals.create(key, :work, %{origin: :human, cwd: "/"})
    Fake.vanish(gone.backend_ref)
    assert {:ok, last} = Terminals.create(key, :work, %{origin: :human, cwd: "/"})
    assert Terminals.get(gone.id) == nil

    Fake.vanish(last.backend_ref)
    assert {:error, :gone} = Terminals.facts(last)
    assert Terminals.get(last.id) == nil
  end

  describe "a Rex that is stopped" do
    # Its command makes the socket of the replayed server appear, and notes that it ran.
    setup do
      alias Ontic.Terminals.Backend.Rex
      dir = Ontic.TestTmp.dir!("stopped")
      server = Ontic.RexReplay.start!()
      rex = Path.join(dir, "rex")
      settings = Ontic.Env.get(Rex, [])
      Ontic.TestEnv.put(Rex, Keyword.merge(settings, socket: Path.join(dir, "s"), program: rex))
      Ontic.TestEnv.put(Terminals, backends: [{"rex", Rex}, {"fake", Fake}])

      does = fn lines ->
        File.write!(rex, "#!/bin/sh\necho \"$*\" >> '#{dir}/ran'\nenv > '#{dir}/env'\n" <> lines)
        File.chmod!(rex, 0o755)
      end

      %{dir: dir, does: does, starts: "ln -s '#{server}' '#{dir}/s'\n"}
    end

    defp key!(s) do
      {:ok, thread} = Threads.create(s.triage, %{title: "Tide tables"}, by: :owner)
      "thread:" <> thread.id
    end

    @tag spec: "ontic.terminals.setup"
    test "is started once for two terminals at the same time, and both open", c do
      c.does.(c.starts)
      keys = [key!(c.seeded), key!(c.seeded)]
      attrs = %{origin: :agent, cwd: "/"}

      opened =
        keys
        |> Enum.map(&Task.async(fn -> Terminals.create(&1, :work, attrs) end))
        |> Task.await_many(20_000)

      assert [{:ok, %{backend: "rex"}}, {:ok, %{backend: "rex"}}] = opened
      assert File.read!(Path.join(c.dir, "ran")) == "server start\n"
      refute File.read!(Path.join(c.dir, "env")) =~ ~r/^(ONTIC|MIX|PG)/m
    end

    @tag spec: "ontic.terminals.setup"
    test "opens nothing on another backend when it fails, and the next request tries again", c do
      c.does.("echo 'error: the disk is full'\nexit 1\n")
      key = key!(c.seeded)
      attrs = %{origin: :agent, cwd: "/"}
      assert {:error, {:stopped, _said}} = Terminals.create(key, :work, attrs)
      assert Terminals.list(key) == []
      assert File.read!(Path.join(c.dir, "ran")) == "server start\n"

      c.does.(c.starts)
      assert {:ok, %{backend: "rex"}} = Terminals.create(key, :work, attrs)
      assert File.read!(Path.join(c.dir, "ran")) == "server start\nserver start\n"
    end
  end

  test "a Rex that is stopped ends no terminal", c do
    alias Ontic.Terminals.Backend.Rex
    Ontic.TestEnv.put(Terminals, backends: [{"rex", Rex}])
    {:ok, thread} = Threads.create(c.seeded.triage, %{title: "Tide tables"}, by: :owner)
    Ontic.RexReplay.start!()
    terminal = open!("thread:" <> thread.id)

    link = {:global, {__MODULE__, make_ref()}}
    Ontic.TestEnv.put(Rex, socket: "/nowhere/s", link: link)
    callers = Ontic.Env.test_callers()
    start_supervised!({Rex.Link, name: link, callers: callers}, id: :stopped)
    assert {:error, :unavailable} = Terminals.facts(terminal)
    assert Terminals.get(terminal.id)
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
