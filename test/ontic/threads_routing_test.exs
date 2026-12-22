defmodule Ontic.ThreadsRoutingTest do
  # What reaches a project thread stays in that thread: visits and since
  # lists, quota items, hold, draft and helper answers to an ended session,
  # agent messages, and the brief's list of the PM's other threads.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Attention, Context, Helpers, Messages, Repo, Runtime, Sessions, Threads}
  alias Ontic.Context.Since
  alias Ontic.Holds.{Draft, Hold}
  alias Ontic.Sessions.Session

  defp thread!(project, attrs \\ %{}) do
    {:ok, thread} = Threads.create(project, attrs, by: :owner)
    thread
  end

  defp ended!(pm, thread, attrs \\ %{}) do
    session!(
      pm,
      Map.merge(
        %{
          thread_id: thread && thread.id,
          status: :ended,
          end_reason: :idle,
          ended_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  defp hold!(session, n, kind) do
    {:ok, {_change, hold}} =
      Ontic.Ledger.transact({:system, :test}, "A hold", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: 9200 + n,
           ref: "h-#{9200 + n}",
           kind: kind,
           tool: "Bash",
           target: "mix test",
           payload: %{},
           agent_id: session.agent_id,
           session_id: session.id,
           project_id: session.project_id
         })}
      end)

    hold
  end

  # The live session the relaunch started: in the thread, with the
  # canonical chat left alone.
  defp relaunched!(pm, thread) do
    assert eventually(fn -> Runtime.lookup({:thread, thread.id}) end)
    id = Runtime.lookup({:thread, thread.id})
    assert Repo.get!(Session, id).thread_id == thread.id
    refute Runtime.live?({:chat, pm.id})
    id
  end

  @tag spec: "ontic.runtime.session.req.since_list"
  @tag spec: "ontic.attention.quota_per_thread"
  test "visits, since lists and quota items stay isolated per thread", %{
    seeded: s
  } do
    a = thread!(s.triage)
    b = thread!(s.triage)
    canonical = session!(s.pm, %{status: :idle})
    in_a = session!(s.pm, %{thread_id: a.id, status: :idle})
    session!(s.pm, %{thread_id: b.id, status: :idle})

    first = DateTime.utc_now()
    second = DateTime.add(first, 60, :second)
    assert Sessions.visit(s.pm, first) == 1
    assert Sessions.visit(s.pm, second, a.id) == 1
    assert Sessions.visit(s.pm, first, a.id) == 0

    assert Repo.get!(Session, canonical.id).last_visit_at == first
    assert Repo.get!(Session, in_a.id).last_visit_at == second
    assert Since.last_visit(s.pm) == first
    assert Since.last_visit(s.pm, a.id) == second
    assert Since.last_visit(s.pm, b.id) == nil

    now = DateTime.add(second, 60, :second)
    assert Since.build(s.pm, now, :work, a.id).from == second
    assert Since.build(s.pm, now, :work, b.id).from == nil
    assert Since.build(s.pm, now, :work).from == first

    c = thread!(s.triage)
    quota_c = ended!(s.pm, c, %{end_reason: :quota})
    ended!(s.pm, b, %{end_reason: :quota})
    session!(s.pm, %{thread_id: b.id, status: :idle})
    ids = for %{kind: :quota, data: %{session: q}} <- Attention.state(cards: []).rows, do: q.id
    assert quota_c.id in ids
  end

  describe "answers to an ended thread session" do
    @tag spec: "ontic.outbox.deny_reaches_agent"
    @tag spec: "ontic.runtime.session.req.project_threads"
    test "a draft's deny and a helper's answer relaunch the thread, not the PM's canonical chat",
         %{seeded: s} do
      thread = thread!(s.triage)
      hold = hold!(ended!(s.pm, thread), 2, :draft)

      assert {:ok, %Hold{status: :denied}} = Draft.denied!(hold, :ontic, nil)
      relaunched!(s.pm, thread)

      other = thread!(s.triage)
      parent = ended!(s.pm, other)
      id = Helpers.deliver(parent.id, "The answer.", Ecto.UUID.generate(version: 7))
      assert id == relaunched!(s.pm, other)
    end
  end

  describe "messages" do
    defp send_to(caller, to, text), do: Messages.send(caller, to, text, "messages.send")

    @tag spec: "ontic.tools.agent_messages"
    test "a message to a thread's id starts, resumes and finds that thread's session", %{
      seeded: s
    } do
      thread = thread!(s.triage)
      canonical = start!(s.pm)
      caller = s.pm |> session!(%{status: :idle}) |> Ontic.Tools.Context.for_session()

      assert {:ok, %{to: %{session: first}}} = send_to(caller, thread.id, "Hello, thread.")
      assert first != canonical
      assert Repo.get!(Session, first).thread_id == thread.id
      assert send_to(caller, thread.id, "Again.") |> elem(1) |> get_in([:to, :session]) == first

      assert eventually(fn -> Repo.get!(Session, first).harness_session_id end)
      {pid, ref} = monitor!(first)
      :ok = Runtime.end_session(first)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 10_000

      assert {:ok, %{delivery: "resumed", to: %{session: resumed}}} =
               send_to(caller, first, "Wake up.")

      assert Repo.get!(Session, resumed).thread_id == thread.id

      # The ended row's thread is live again, so the message goes there,
      # never to the canonical chat.
      assert {:ok, %{delivery: "another session", to: %{session: ^resumed}}} =
               send_to(caller, first, "Once more.")

      assert Runtime.lookup({:chat, s.pm.id}) == canonical
    end
  end

  @tag spec: "ontic.visibility.thread_scope"
  @tag spec: "ontic.runtime.session.req.context_block"
  test "the brief lists the PM's other open threads, never the session's own or an archived one",
       %{seeded: s} do
    a = thread!(s.triage, %{title: "Pricing review"})
    b = thread!(s.triage, %{harness: :codex})
    {:ok, gone} = s.triage |> thread!(%{title: "Old notes"}) |> Threads.archive()
    session!(s.pm, %{thread_id: b.id, status: :running})

    now = DateTime.utc_now()
    canonical = Context.block(s.pm, s.triage, now)
    in_a = Context.block(s.pm, s.triage, now, thread_id: a.id)

    a_line = "- Pricing review (#{a.id}): Claude, no live session"
    b_line = "- Untitled thread (#{b.id}): Codex, working"

    assert canonical =~ "## Active threads\n"
    assert canonical =~ a_line <> "\n" <> b_line
    assert in_a =~ b_line
    refute in_a =~ a.id
    refute canonical =~ gone.id
    refute Context.block(s.pm, s.triage, now, thread_id: b.id) =~ b.id
  end
end
