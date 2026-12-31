defmodule Ontic.Runtime.SideChatTest do
  # T3C: a /btw side chat beside a thread, on its own :side_chat session
  # that no thread machinery can find, and /btw refused anywhere else.
  use Ontic.RuntimeCase, async: true, group: :logins

  @moduletag :runtime

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Evals, Paths, Repo, Runtime, Threads}
  alias Ontic.Runtime.SideChat
  alias Ontic.Runtime.Session.Core
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context

  defp thread!(project, attrs \\ %{}) do
    {:ok, thread} = Threads.create(project, attrs, by: :owner)
    thread
  end

  defp side_session(thread) do
    pid = SideChat.whereis(thread.id)
    :sys.get_state(pid).session_id
  end

  defp await_view(thread_id, fun, timeout \\ 5_000) do
    receive do
      {:side_chat, ^thread_id, view} ->
        if fun.(view), do: view, else: await_view(thread_id, fun, timeout)
    after
      timeout -> flunk("no side chat view matched")
    end
  end

  describe "a /btw side chat" do
    @tag spec: "ontic.ontology.req.runtime_impact"
    test "admission refuses a prohibited side chat before writing a session", %{
      seeded: s,
      log: log
    } do
      thread = thread!(s.triage, %{harness: :claude, profile: "work"})

      {:ok, _} =
        Ontic.Ontology.capture_agreement(
          :owner,
          s.triage,
          "Account",
          "deny profile claude/work",
          %{}
        )

      before = Repo.aggregate(Session, :count)

      assert {:error, {:refused, _}} =
               Runtime.start_session(s.pm, kind: :side_chat, side_of: thread)

      assert Repo.aggregate(Session, :count) == before
      assert Ontic.FakeHarness.starts(log) == []
    end

    @tag spec: "ontic.runtime.session.req.side_chat"
    test "runs on Claude with reads only, apart from its thread, and streams its answer",
         %{seeded: s, log: log} do
      thread = thread!(s.triage, %{harness: :codex, profile: "work"})

      assert {:ok, %{status: :thinking, turns: [%{question: "!reply Four tests."}]}} =
               SideChat.ask(thread, "!reply Four tests.")

      view = await_view(thread.id, &match?([%{status: :done}], &1.turns))
      assert [%{answer: "Four tests.", status: :done}] = view.turns

      row = Repo.get!(Session, side_session(thread))

      assert {row.kind, row.harness, row.thread_id, row.parent_session_id} ==
               {:side_chat, :claude, nil, nil}

      assert row.cwd == Paths.helper_workdir("triage", row.id)
      refute row.cwd == Paths.thread_workdir("triage", thread.id)
      refute Runtime.live?({:thread, thread.id})

      [start] =
        for %{"session" => id} = start <- Ontic.FakeHarness.starts(log), id == row.id, do: start

      assert ["--tools", ""] in Enum.chunk_every(start["argv"], 2, 1, :discard)

      tools = Context.for_session(row).version.tools
      assert tools != []
      assert Enum.all?(tools, &(&1 in Evals.ToolSet.reads()))
      refute "sources.read" in tools

      [prompt] = for %{"session" => id} = p <- Ontic.FakeHarness.prompts(log), id == row.id, do: p
      assert prompt["text"] =~ "A side question about the conversation"
      assert prompt["text"] =~ "!reply Four tests."

      assert {:ok, _view} = SideChat.ask(thread, "!reply Still four.")
      view = await_view(thread.id, &match?([_, %{status: :done}], &1.turns))
      assert List.last(view.turns).answer == "Still four."
    end

    @tag spec: ["ontic.runtime.session.req.side_chat", "ontic.tools.side_chat_reads"]
    test "runs on its thread's own harness in Ask when no Claude profile works there",
         %{seeded: s, log: log} do
      thread = thread!(s.triage, %{harness: :codex, profile: "work"})

      for {:claude, profile, :work} <- Ontic.Domains.table(),
          do: {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, profile}, true)

      assert {:ok, _view} = SideChat.ask(thread, "!reply From Codex.")
      view = await_view(thread.id, &match?([%{status: :done}], &1.turns))
      assert [%{answer: "From Codex."}] = view.turns

      row = Repo.get!(Session, side_session(thread))

      assert {row.kind, row.harness, row.profile, row.model} ==
               {:side_chat, :codex, "work", thread.model}

      assert Runtime.info(row.id).mode == :ask

      assert Enum.any?(Ontic.FakeHarness.starts(log), &(&1["session"] == row.id))
      tools = Context.for_session(row).version.tools
      assert tools != [] and tools -- Evals.ToolSet.reads() == []
    end

    @tag spec: "ontic.runtime.session.req.side_chat"
    test "is one per thread, and Close and archive end it with its session", %{seeded: s} do
      thread = thread!(s.triage)
      {:ok, _view} = SideChat.ask(thread, "")
      pid = SideChat.whereis(thread.id)
      {:ok, _view} = SideChat.ask(thread, "")
      assert SideChat.whereis(thread.id) == pid

      id = side_session(thread)
      ref = Process.monitor(pid)
      {:ok, _thread} = Threads.archive(thread)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert_receive {:side_chat, _id, :closed}
      assert eventually(fn -> Repo.get!(Session, id).status == :ended end)
      assert SideChat.watch(thread.id) == nil
    end
  end

  describe "its tools" do
    @tag spec: "ontic.tools.side_chat_reads"
    test "a side chat's version grants only reads that write nothing, with no harness tools",
         %{seeded: s} do
      version = Ontic.Agents.current_version(s.pm)
      narrowed = Context.side_chat(version)

      assert narrowed.tools != []
      assert narrowed.tools -- (Evals.ToolSet.reads() -- ["sources.read"]) == []

      assert {narrowed.builtin_tools, narrowed.permission, narrowed.mcpd_mounts} ==
               {false, :run_free, []}

      row = session!(s.pm, %{kind: :side_chat, harness: :claude})
      assert Context.for_session(row).version.tools == narrowed.tools
    end
  end

  describe "the /btw command" do
    @tag spec: "ontic.runtime.session.req.side_chat"
    test "reaching a session starts no turn and never reaches its harness",
         %{seeded: s, log: log} do
      id = start!(s.pm)
      say!(id, "m-btw", "/btw what is this?")

      await_event(id, {:notice, %{text: text}})
      assert text == Core.side_chat_text()
      say!(id, "m-next", "!reply ok")
      await_event(id, {:text_delta, %{text: "ok"}})

      texts = for %{"session" => ^id, "text" => text} <- Ontic.FakeHarness.prompts(log), do: text
      refute Enum.any?(texts, &String.contains?(&1, "/btw"))
    end
  end
end
