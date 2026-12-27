defmodule Ontic.Runtime.PlacesTest do
  # How many turns of started agents run at once, and who goes next
  # (ontic.runtime.session.req.turns_at_once).
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{FakeHarness, Helpers, Repo, Runtime, Workers}
  alias Ontic.Helpers.Open
  alias Ontic.Runtime.{Inbox, Places, Recovery}
  alias Ontic.Sessions.Session

  # A busy machine needs longer than the usual five seconds.
  defp soon(fun), do: eventually(fun, 20_000)

  setup do
    put_env(Workers, cap: 1)
    put_env(Open, every: 50, tell_after: to_timeout(minute: 30))
    dir = Ontic.TestTmp.dir!("places")
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))
    assert Places.limit() == 2
    :ok
  end

  defp ask(asker, brief) do
    {:ok, answer} =
      Helpers.ask(%{Repo.get!(Session, asker) | kind: :chat}, %{brief: brief, harness: "claude"})

    answer
  end

  defp ask!(asker, brief), do: ask(asker, brief).session_id
  defp said(log, id), do: for(p <- FakeHarness.prompts(log), p["session"] == id, do: p["text"])
  defp heard?(log, id, text), do: Enum.any?(said(log, id), &(&1 =~ text))
  defp runs!(id), do: assert(soon(fn -> match?(%{turn: 1}, Runtime.info(id)) end))
  defp idle!(id), do: assert(soon(fn -> Repo.get!(Session, id).status == :idle end))

  # Holds a place until its process ends.
  defp holder(id) do
    me = self()

    pid =
      spawn_link(fn ->
        Ontic.Env.adopt_callers([me])
        Places.take(id)
        send(me, {:holds, id})
        receive(do: (:stop -> :ok))
      end)

    assert_receive {:holds, ^id}
    pid
  end

  @tag spec: "ontic.runtime.session.req.turns_at_once"
  test "an agent woken by an answer goes before one that has not begun" do
    a = holder("a")
    b = holder("b")
    assert Places.ask("new", :new) == :wait
    assert Places.ask("woken", :woken) == :wait
    assert Places.book() == :full

    send(a, :stop)
    assert soon(fn -> Places.ask("woken", :woken) == :go end)
    assert Places.ask("new", :new) == :wait
    # Asking again keeps its place, and a turn that ends gives it on.
    assert Places.ask("later", :new) == :wait
    send(b, :stop)
    assert soon(fn -> Places.ask("new", :new) == :go end)
    assert Places.ask("later", :new) == :wait
    Places.give("woken")
    assert Places.ask("later", :new) == :go
  end

  @tag spec: "ontic.runtime.session.req.turns_at_once"
  test "a helper without a place waits in line with no program, says so, and starts by itself",
       %{seeded: s, log: log} do
    pm = start!(s.pm)
    [one, two] = for _ <- 1..2, do: ask!(pm, "!hang")
    for id <- [one, two], do: runs!(id)

    answer = ask(pm, "!reply My turn came.")
    assert answer.message =~ "All 2 places for agents on this machine are taken, so it waits"
    id = answer.session_id
    assert Runtime.whereis(id) == nil
    assert Repo.get!(Session, id).status == :starting
    assert Helpers.answering?(id)
    assert Helpers.only_waits?(Repo.get!(Session, id))

    :ok = Runtime.stop_turn(one)
    assert soon(fn -> heard?(log, pm, "answered:\n\nMy turn came.") end)
    assert [brief] = said(log, id)
    assert brief =~ "sent this with helpers.ask."
  end

  @tag spec: "ontic.runtime.session.req.turns_at_once"
  test "agents that wait for each other hold no place, so a line longer than the places ends",
       %{seeded: s, log: log} do
    pm = start!(s.pm)

    # Each asks the next one and ends its turn: five deep on two places.
    line =
      Enum.scan(1..5, pm, fn n, asker ->
        brief = if n == 5, do: "!hang", else: "!approval Bash\n!reply I asked the next one."
        id = ask!(asker, brief)

        if asker != pm do
          :ok = Runtime.answer_waiting(asker, "req-1", :allow)
          idle!(asker)
        end

        if n == 5,
          do: runs!(id),
          else: assert(soon(fn -> match?(%{status: :waiting}, Runtime.info(id)) end))

        id
      end)

    :ok = Runtime.stop_turn(List.last(line))
    assert soon(fn -> heard?(log, pm, "answered:\n\nok") end)
    for id <- line, do: refute(Helpers.answering?(id))
  end

  @tag spec: "ontic.runtime.session.req.turns_at_once"
  test "the owner's message runs at once on a full machine, an agent's waits", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)
    holders = [holder("a"), holder("b")]

    waiting = ask!(pm, "!reply Mine.")
    :ok = Runtime.send_peer(pm, "From an agent.", %{session_id: waiting, via: "messages.send"})
    assert [%{text: text}] = Inbox.waiting(pm)
    assert text =~ "From an agent."
    refute heard?(log, pm, "From an agent.")

    :ok = Runtime.send_message(pm, "m-owner", "From the owner.")
    assert soon(fn -> heard?(log, pm, "From the owner.") end)
    refute heard?(log, waiting, "Mine.")

    for pid <- holders, do: send(pid, :stop)
    assert soon(fn -> heard?(log, pm, "answered:\n\nMine.") end)
  end

  @tag spec: "ontic.runtime.session.req.turns_at_once"
  @tag spec: "ontic.deploy.req.in_app_update"
  test "an update does not wait for a helper in line, which lines up again after the restart", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)
    holders = [holder("a"), holder("b")]
    id = ask!(pm, "!reply After the restart.")
    refute Enum.any?(Ontic.Ops.Quiet.report().waiting_on, &(&1 =~ "helper"))

    # Ontic stops: the line and the watcher go, the record stays.
    [{watcher, _}] = Registry.lookup(Runtime.Registry, Helpers.Watcher.key(id))
    :ok = DynamicSupervisor.terminate_child(Helpers.Watchers, watcher)
    Places.give(id)

    row = Repo.get!(Session, id)
    assert [{^id, :idle}] = Recovery.run([row], fn _ -> flunk("it waits in line") end)
    assert Runtime.whereis(id) == nil

    for pid <- holders, do: send(pid, :stop)
    assert soon(fn -> heard?(log, pm, "answered:\n\nAfter the restart.") end)
    assert length(said(log, id)) == 1
  end

  @tag spec: "ontic.runtime.session.req.turns_at_once"
  test "a helper ended while it waits in line never starts", %{seeded: s, log: log} do
    pm = start!(s.pm)
    holders = [holder("a"), holder("b")]
    id = ask!(pm, "!reply Never.")

    ctx = Ontic.ToolsHelpers.ctx(Repo.get!(Session, pm))
    assert {:ok, %{status: "ended"}} = Helpers.settle(ctx, id)
    for pid <- holders, do: send(pid, :stop)
    assert soon(fn -> heard?(log, pm, "ended without an answer") end)
    assert said(log, id) == []
    assert Places.ask("next", :new) == :go
  end
end
