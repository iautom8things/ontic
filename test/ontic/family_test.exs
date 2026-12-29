defmodule Ontic.FamilyTest do
  # What Stop offers to stop: what an agent started, at any depth, and nothing
  # else (ontic.helpers.stop_what_it_started).
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Family, FakeHarness, Flows, Helpers, Repo, Runtime, Workers}
  alias Ontic.Helpers.Open
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  # A busy machine needs longer than the usual five seconds.
  defp soon(fun), do: eventually(fun, 20_000)

  setup do
    # Stop ends a helper's watcher. One that is ended while it reads the database takes
    # this test's only connection with it, so here none looks on a timer.
    put_env(Open, every: to_timeout(minute: 30), tell_after: to_timeout(minute: 30))
    put_env(Ontic.Watches, ready: true)
    dir = Ontic.TestTmp.dir!("family")
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))
    :ok
  end

  defp ask!(asker, brief) do
    {:ok, %{session_id: id}} =
      Helpers.ask(Repo.get!(Session, asker), %{brief: brief, harness: "claude"})

    id
  end

  defp said(log, id), do: for(p <- FakeHarness.prompts(log), p["session"] == id, do: p["text"])
  defp waits!(id), do: assert(soon(fn -> match?(%{status: :waiting}, Runtime.info(id)) end))
  defp status(id), do: Repo.get!(Session, id).status
  defp kinds(id, opts \\ []), do: id |> Family.below(opts) |> Enum.map(& &1.kind) |> Enum.sort()

  defp worker!(ref, starter) do
    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Queued #{ref}", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           repo: "octocat/app",
           harness: :claude,
           permission: :ask,
           status: :queued,
           queued_at: DateTime.utc_now(),
           started_by_session_id: starter,
           notify_starter: true
         })}
      end)
  end

  defp opened!(starter, title) do
    {:ok, %{session_id: id, thread_id: thread}} =
      Ontic.ThreadGroups.Open.open(%{session_id: starter, domain: :work}, %{
        "title" => title,
        "brief" => "!approval Bash",
        "project" => "triage"
      })

    waits!(id)
    {thread, id}
  end

  @tag spec: "ontic.helpers.stop_what_it_started"
  test "stops what an agent started at any depth, nothing else, and wakes nobody",
       %{seeded: s, log: log} do
    pm = start!(s.pm)
    child = ask!(pm, "!approval Bash\n!reply I asked another agent.")
    waits!(child)
    grandchild = ask!(child, "!approval Bash")
    waits!(grandchild)
    :ok = Runtime.answer_waiting(child, "req-1", :allow)
    assert soon(fn -> status(child) == :idle end)

    {:ok, run} =
      Flows.start_run(%{
        title: "One step",
        mode: "sequential",
        steps: [%{"name" => "look", "prompt" => "!approval Bash"}],
        parent_session_id: pm
      })

    {:ok, _} = Flows.advance(run.id)
    [%{session_id: step}] = Flows.get_run(run.id).steps
    waits!(step)
    of_step = ask!(step, "!approval Bash")
    waits!(of_step)
    worker!("app-1", grandchild)
    {_thread, opened} = opened!(child, "Opened below")
    {_mine, mine} = opened!(pm, "The owner wrote here")
    {:ok, _} = Inbox.put(mine, %{message_id: "mine", by: :owner, text: "Go on."})

    # Somebody else's helper and worker.
    other = start!(s.chief)
    stranger = ask!(other, "!approval Bash")
    waits!(stranger)
    worker!("app-2", other)

    assert kinds(pm) == [:flow, :helper, :helper, :helper, :thread, :worker]
    assert kinds(pm, only: :helper) == [:helper, :helper, :thread, :worker]
    before = length(said(log, pm))

    assert {6, []} = Family.stop(pm)

    for id <- [child, grandchild, step, of_step], do: assert(soon(fn -> status(id) == :ended end))
    assert Flows.get_run(run.id).status == :cancelled
    assert %{status: :dequeued, stopped_at: %DateTime{}} = Workers.get("app-1")
    assert soon(fn -> status(opened) == :idle end)

    assert status(mine) == :waiting
    assert status(stranger) == :waiting
    assert Workers.get("app-2").status == :queued
    refute Runtime.whereis(pm) == nil

    # No answer started a turn, and nothing holds the parent's own answer open.
    assert length(said(log, pm)) == before
    assert Inbox.waiting(pm) == []
    assert Open.list(pm) == []
    assert {0, []} = Family.stop(pm)
  end

  @tag spec: "ontic.helpers.stop_what_it_started"
  test "the agent reads once, with its next prompt, what was stopped", %{seeded: s, log: log} do
    pm = start!(s.pm)
    say!(pm, "m-1", "!reply Asked.")
    await_status(pm, :idle)
    id = ask!(pm, "!approval Bash")
    waits!(id)
    assert {1, []} = Family.stop(pm)

    for n <- 2..3 do
      say!(pm, "m-#{n}", "!reply Fine.")
      assert soon(fn -> length(said(log, pm)) == n and status(pm) == :idle end)
    end

    told = Enum.filter(said(log, pm), &(&1 =~ "stopped agents you started"))
    assert [text] = told
    assert text =~ id
    assert text =~ "!reply Fine."
  end

  @tag spec: "ontic.helpers.stop_what_it_started"
  test "a helper that waits in line leaves it and never starts", %{seeded: s, log: log} do
    put_env(Runtime.Places, limit: 2)
    pm = start!(s.pm)
    running = for _ <- 1..2, do: ask!(pm, "!hang")
    for id <- running, do: assert(soon(fn -> match?(%{turn: 1}, Runtime.info(id)) end))
    queued = ask!(pm, "!reply My turn came.")
    assert status(queued) == :starting

    assert {3, []} = Family.stop(pm)
    for id <- [queued | running], do: assert(soon(fn -> status(id) == :ended end))
    assert said(log, queued) == []
    assert Ontic.Runtime.Places.ask("next", :new) == :go
  end

  @tag spec: "ontic.helpers.stop_what_it_started"
  test "a council that is stopped sends no message", %{seeded: s, log: log} do
    pm = start!(s.pm)

    {:ok, %{members: members}} =
      Helpers.council(Repo.get!(Session, pm), %{
        topic: "the plan",
        brief: "!approval Bash",
        members: [%{"harness" => "claude"}, %{"harness" => "claude"}]
      })

    for m <- members, do: waits!(m.session_id)
    assert {2, []} = Family.stop(pm)

    for m <- members do
      assert soon(fn -> status(m.session_id) == :ended end)
      assert Repo.get!(Session, m.session_id).council_outcome == :ended
    end

    refute Enum.any?(said(log, pm), &(&1 =~ "Council on the plan"))
  end
end
