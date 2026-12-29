defmodule Ontic.Helpers.OpenTest do
  # When an agent's answer is final (ontic.helpers.final_answer): a parent, the
  # helper it asked, and the agent that helper asked, also across a restart.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  alias Ontic.{FakeHarness, Flows, Helpers, Repo, Runtime}
  alias Ontic.Helpers.{Open, Watcher}
  alias Ontic.Runtime.{Inbox, Recovery, Records}
  alias Ontic.Sessions.{Session, Turn}

  # A busy machine needs longer than the usual five seconds.
  defp soon(fun), do: eventually(fun, 20_000)

  setup do
    put_env(Open, every: 50, tell_after: to_timeout(minute: 30))
    put_env(Ontic.Watches, ready: true)
    dir = Ontic.TestTmp.dir!("open")
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))
    :ok
  end

  defp ask!(asker, brief) do
    {:ok, %{session_id: id}} =
      Helpers.ask(Repo.get!(Session, asker), %{brief: brief, harness: "claude"})

    id
  end

  defp said(log, id), do: for(p <- FakeHarness.prompts(log), p["session"] == id, do: p["text"])
  defp heard?(log, id, text), do: Enum.any?(said(log, id), &(&1 =~ text))
  defp waits!(id), do: assert(soon(fn -> Runtime.info(id).status == :waiting end))
  defp go!(id), do: assert(:ok = Runtime.answer_waiting(id, "req-1", :allow))

  defp idle!(id) do
    assert soon(fn ->
             match?(%Turn{ended_at: %DateTime{}}, Records.last_turn(id)) and
               Records.open_turn(id) == nil
           end)
  end

  # Its watcher looks again more often than it takes to call an answer final.
  defp held!(id) do
    [{watcher, _}] = Registry.lookup(Ontic.Runtime.Registry, Watcher.key(id))
    for _ <- 1..4, do: send(watcher, :look_again)
    assert %{held: %{clear?: false}} = :sys.get_state(watcher)
  end

  # A parent, a helper that asked another agent and ended its turn, and that agent.
  defp family!(s, brief) do
    pm = start!(s.pm)
    child = ask!(pm, "!approval Bash\n!reply I asked another agent.")
    waits!(child)
    grandchild = ask!(child, brief)
    waits!(grandchild)
    go!(child)
    idle!(child)
    {pm, child, grandchild}
  end

  @tag spec: "ontic.helpers.final_answer"
  test "a parent gets its helper's answer after the agent that helper asked, never before", %{
    seeded: s,
    log: log
  } do
    {pm, child, grandchild} =
      family!(s, "!approval Bash\n!reply !reply Both checks hold.")

    assert [open] = Open.list(child)
    assert open =~ grandchild
    held!(child)
    refute heard?(log, pm, "answered:")

    go!(grandchild)
    assert soon(fn -> heard?(log, pm, "answered:\n\nBoth checks hold.") end)
    assert heard?(log, child, "answered:\n\n!reply Both checks hold.")
    refute heard?(log, pm, "I asked another agent.")
    assert length(Enum.filter(said(log, pm), &(&1 =~ "answered:"))) == 1
    assert soon(fn -> Repo.get!(Session, child).status == :ended end)
  end

  @tag spec: "ontic.helpers.final_answer"
  test "a helper closes after its answer, also when work it started ends a moment later", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)
    child = ask!(pm, "!approval Bash\n!reply Both checks hold.")
    waits!(child)
    # The agent it asked hands over its answer first and is off the list after that.
    asked = %{work_id: "session:asked", kind: :helper}
    :ok = Runtime.work(child, {:work_started, asked})

    go!(child)
    assert soon(fn -> heard?(log, pm, "answered:\n\nBoth checks hold.") end)
    assert soon(fn -> Watcher.stop(child) == :none end)
    assert %{status: :idle} = Runtime.info(child)

    :ok = Runtime.work(child, {:work_done, Map.put(asked, :status, :completed)})
    assert soon(fn -> Repo.get!(Session, child).status == :ended end)
  end

  @tag spec: "ontic.helpers.final_answer"
  test "a seat on a council answers after the agent it asked", %{seeded: s, log: log} do
    pm = start!(s.pm)

    {:ok, %{members: [%{session_id: seat}, _]}} =
      Helpers.council(Repo.get!(Session, pm), %{
        topic: "the plan",
        brief: "!approval Bash\n!reply I asked another agent.",
        members: [%{"harness" => "claude"}, %{"harness" => "claude"}]
      })

    waits!(seat)
    asked = ask!(seat, "!approval Bash\n!reply !reply The plan holds.")
    waits!(asked)

    for id <- Repo.all(from s in Session, where: not is_nil(s.council_id), select: s.id),
        do: go!(id)

    idle!(seat)
    held!(seat)
    refute heard?(log, pm, "Council on the plan")

    go!(asked)
    assert soon(fn -> heard?(log, pm, "Council on the plan: 2 of 2 answered.") end)
    assert heard?(log, pm, "The plan holds.")
    assert Repo.get!(Session, seat).council_answer_text == "The plan holds."
  end

  @tag spec: "ontic.helpers.final_answer"
  test "a flow's step is done after the agent it asked", %{seeded: s, log: log} do
    pm = start!(s.pm)

    {:ok, run} =
      Flows.start_run(%{
        title: "One step",
        mode: "sequential",
        steps: [%{"name" => "look", "prompt" => "!approval Bash\n!reply I asked another agent."}],
        parent_session_id: pm
      })

    {:ok, _} = Flows.advance(run.id)
    assert [%{session_id: step}] = Flows.get_run(run.id).steps
    waits!(step)
    asked = ask!(step, "!approval Bash\n!reply !reply The step holds.")
    waits!(asked)
    go!(step)
    idle!(step)
    assert %{harvested: []} = Flows.reconcile_stuck()
    assert [%{status: :running}] = Flows.get_run(run.id).steps

    go!(asked)
    assert soon(fn -> hd(Flows.get_run(run.id).steps).status == :completed end)
    assert hd(Flows.get_run(run.id).steps).output == "The step holds."
    refute heard?(log, pm, "I asked another agent.")
  end

  @tag spec: "ontic.helpers.final_answer"
  test "an agent that ends its turn before the one it asked is stopped still answers", %{
    seeded: s,
    log: log
  } do
    {pm, child, grandchild} = family!(s, "!approval Bash\n!hang")
    # Gone without a word, as after a row the owner removed.
    :none = Watcher.stop("no-such-helper")
    :ok = Watcher.stop(grandchild)
    :ok = Runtime.end_session(grandchild)

    Repo.update_all(from(x in Session, where: x.id == ^grandchild),
      set: [ended_at: DateTime.add(DateTime.utc_now(), -120, :second)]
    )

    assert soon(fn -> heard?(log, pm, "answered:\n\nI asked another agent.") end)
    refute Helpers.answering?(child)
  end

  @tag spec: "ontic.helpers.final_answer"
  test "after the set time the parent reads once what is still open, and the answer still comes",
       %{seeded: s, log: log} do
    put_env(Open, every: 50, tell_after: 0)
    {pm, child, grandchild} = family!(s, "!approval Bash\n!reply !reply Done at last.")

    assert soon(fn -> heard?(log, pm, "is not finished. Still open: ") end)
    held!(child)
    assert [note] = Enum.filter(said(log, pm), &(&1 =~ "is not finished."))
    assert note =~ grandchild
    assert note =~ "I asked another agent."
    assert Helpers.answering?(child)

    go!(grandchild)
    assert soon(fn -> heard?(log, pm, "answered:\n\nDone at last.") end)
  end

  @tag spec: "ontic.helpers.final_answer"
  test "a question for the owner holds the answer", %{seeded: s, log: log} do
    pm = start!(s.pm)
    child = ask!(pm, "!approval Bash\n!reply I asked the owner.")
    waits!(child)
    hold = ask_hold!(Repo.get!(Session, child), 71)
    go!(child)
    idle!(child)
    held!(child)
    refute heard?(log, pm, "answered:")
    assert Enum.any?(Open.list(child), &(&1 =~ hold.ref))

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Answered", fn _ ->
        {:ok, hold |> Ecto.Changeset.change(status: :approved) |> Repo.update!()}
      end)

    assert soon(fn -> heard?(log, pm, "answered:\n\nI asked the owner.") end)
  end

  @tag spec: "ontic.helpers.final_answer"
  test "a job left running does not hold the answer, which names it", %{seeded: s, log: log} do
    pm = start!(s.pm)
    ask!(pm, "!job_started j1 shell\n!reply The server runs.")
    assert soon(fn -> heard?(log, pm, "The server runs.") end)
    assert heard?(log, pm, "Still running after this answer: a background command.")
  end

  @tag spec: "ontic.helpers.final_answer"
  test "the answer of an agent whose helper ended goes to the next agent above", %{
    seeded: s,
    log: log
  } do
    {pm, child, grandchild} = family!(s, "!approval Bash\n!reply Not lost.")
    {pid, ref} = monitor!(child)
    :ok = Runtime.end_session(child)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000

    go!(grandchild)
    assert soon(fn -> heard?(log, pm, "answered:\n\nNot lost.") end)
  end

  @tag spec: "ontic.helpers.final_answer"
  test "a helper of a helper is its child, never itself resumed", %{seeded: s} do
    {_pm, child, grandchild} = family!(s, "!approval Bash\n!reply Yes.")
    refute Session.resumed?(Repo.get!(Session, child), Repo.get!(Session, grandchild))
    assert OnticWeb.ThreadLive.Thread.resume_chain(Repo.get!(Session, grandchild)) == [grandchild]
    state = :sys.get_state(Runtime.whereis(child))
    assert Runtime.Session.still_busy?(state)
  end

  @tag spec: "ontic.helpers.final_answer"
  @tag spec: "ontic.deploy.req.in_app_update"
  test "an update waits for the whole family, and the family can finish while it waits", %{
    seeded: s,
    log: log
  } do
    {pm, child, grandchild} = family!(s, "!approval Bash\n!reply !reply Finished first.")
    File.touch!(Ontic.Ops.Quiet.drain_file())
    refute Ontic.Ops.Quiet.report().quiet
    go!(grandchild)
    assert soon(fn -> not Helpers.answering?(child) end)
    # Its watcher leaves the registry before the parent has the answer.
    assert soon(fn -> not Helpers.owed?(Repo.get!(Session, child)) end)
    assert soon(fn -> Ontic.Ops.Quiet.report().quiet end)
    refute heard?(log, pm, "Finished first.")
    assert [%{text: text}] = Inbox.waiting(pm)
    assert text =~ "answered:\n\nFinished first."
  end

  for order <- [:oldest_first, :newest_first] do
    @tag spec: "ontic.helpers.final_answer"
    @tag spec: "ontic.helpers.restart_ends_helper"
    test "after a restart each answer arrives once, recovered #{order}", %{seeded: s, log: log} do
      {pm, child, grandchild} = family!(s, "!approval Bash\n!reply Never said.")

      # Ontic stops: every process goes, the record stays as it was.
      for id <- [child, grandchild] do
        stop_watcher!(id)
        {pid, ref} = monitor!(id)
        :ok = GenServer.stop(pid, :shutdown)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
      end

      assert Repo.get!(Session, child).status == :idle
      refute Session.ended?(Repo.get!(Session, grandchild))

      rows = [Repo.get!(Session, child), Repo.get!(Session, grandchild)]
      rows = if unquote(order) == :oldest_first, do: rows, else: Enum.reverse(rows)

      launch = fn row -> Runtime.start_session(row.agent_id, resume: row) end
      outcomes = Map.new(Recovery.run(rows, launch))
      assert outcomes[grandchild] == :resumed
      assert outcomes[child] in [:idle, :live, :resumed]

      # The fake answers the continue line with "ok", and so does the child.
      assert soon(fn -> heard?(log, child, "answered:\n\nok") end)
      assert soon(fn -> heard?(log, pm, "answered:\n\nok") end)
      assert length(Enum.filter(said(log, child), &(&1 =~ "answered:"))) == 1
      assert length(Enum.filter(said(log, pm), &(&1 =~ "answered:"))) == 1
      refute heard?(log, pm, "I asked another agent.")
    end
  end
end
