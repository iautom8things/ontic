Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Sentry.NarrowTest do
  # The worker that an answer to a Sentry question starts (ontic.sentry.worker), and what it does
  # not get (ontic.sentry.narrow), on the fake harness with a temp board and the fake bw and git.
  # async: false -- contends on shared worker ticket_ref unique index
  use Ontic.RuntimeCase, async: false
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :workers

  import Ontic.SentryRows, only: [incident!: 3, link!: 1]
  import Ontic.WorkersHelpers

  alias Ontic.{Agents, FakeHarness, Helpers, OwnServers, Repo, Runtime, Tools, Workers}
  alias Ontic.Jobs.SentryStart
  alias Ontic.Sentry.{Ask, Incident, Narrow}
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context

  @start "6f7f3c52-5d0e-5c7a-8a55-0c1d2a7b9e14"

  setup %{seeded: s} do
    link = link!(%{status: :active})
    t = boards!(%{"checkout" => [project: "checkout", tickets: ~w(chk-5 chk-6)]})
    board = t.boards["checkout"]
    link = Repo.update!(Ecto.Changeset.change(link, board: board))

    template!(%{
      mcpd_mounts: ["jira", "sentry"],
      tools: ~w(bw.* watches.* messages.* workers.* helpers.* local.sentry_lookup),
      permission: :run_free,
      profile: "work"
    })

    {:ok, link: link, board: board, pm: Ontic.ToolsHelpers.session!(s.pm)}
  end

  defp asked!(c, more \\ %{}) do
    incident!(
      c.link,
      1,
      Map.merge(
        %{
          state: :being_fixed,
          start_id: @start,
          answer: %{"by" => "session:" <> c.pm.id, "note" => "Look at the empty cart."},
          ticket_board: c.board,
          ticket_id: "chk-5",
          ticket_want: :open
        },
        more
      )
    )
  end

  defp again(row), do: Repo.get!(Incident, row.id)
  defp run(more \\ []), do: perform_job(SentryStart, %{start_id: @start}, more)
  defp session(ref), do: Repo.get!(Session, worker!(ref).session_id)
  defp launch(id), do: :sys.get_state(Runtime.whereis(id)).launch
  defp names(session), do: for(t <- Tools.list(Context.for_session(session)), do: t["name"])

  @tag spec: "ontic.sentry.worker"
  test "it starts once on the ticket, as the PM that answered, with a brief of its own", c do
    row = asked!(c)
    assert :ok = run()
    assert again(row).worker_ref == "chk-5"
    worker = worker!("chk-5")
    assert {worker.started_by_session_id, worker.notify_starter} == {c.pm.id, true}
    follow_idle!(worker.session_id)

    assert [prompt | _] = for(p <- FakeHarness.prompts(c.log), do: p["text"])
    assert prompt =~ "This ticket comes from Sentry."
    assert prompt =~ "Do not merge it, and deploy nothing."
    assert prompt =~ "The PM's note: Look at the empty cart."

    assert :ok = run()
    Repo.update!(Ecto.Changeset.change(again(row), worker_ref: nil))
    assert :ok = run()
    assert worker!("chk-5").session_id == worker.session_id
    assert again(row).worker_ref == "chk-5"
  end

  @tag spec: "ontic.sentry.narrow"
  test "it has no way to Sentry that Ontic gives, and another worker keeps all of them", c do
    asked!(c)
    :ok = OwnServers.set(:owner, :all, true)
    for ref <- ~w(chk-5 chk-6), do: {:ok, _} = Workers.start(Workers.owner(), ref)
    [narrow, other] = for ref <- ~w(chk-5 chk-6), do: session(ref)

    assert launch(narrow.id).mcpd_mounts == ["jira"]
    assert launch(other.id).mcpd_mounts == ["jira", "sentry"]
    assert OwnServers.chain(narrow) == []
    assert OwnServers.on?(other)

    barred = Enum.map(Narrow.barred(), &Tools.wire_name/1)
    assert barred -- names(narrow) == barred
    assert "workers_start" in names(other)
    assert ~w(bw_show watches_create messages_send) -- names(narrow) == []
    context = Context.for_session(narrow)
    refute "local.sentry_lookup" in context.version.tools
    assert {:error, _unknown} = Tools.call(context, "workers.start", %{"ticket_ref" => "chk-6"})
  end

  @tag spec: "ontic.sentry.narrow"
  test "a resume, a retry and a helper of it are narrow too", c do
    asked!(c)
    {:ok, _} = Workers.start(Workers.owner(), "chk-5")
    first = session("chk-5")
    follow_idle!(first.id)

    {:ok, %{session_id: helper}} =
      Helpers.ask(first, %{brief: "!hang", harness: "claude", profile: "work"})

    assert eventually(fn -> Runtime.whereis(helper) != nil end)
    assert "sentry" not in launch(helper).mcpd_mounts
    assert Narrow.session?(Repo.get!(Session, helper))
    assert OwnServers.chain(%{kind: :helper, id: helper, agent_id: first.agent_id}) == []

    finish = fn id ->
      :ok = Runtime.end_session(id)
      assert eventually(fn -> Runtime.whereis(id) == nil end)
    end

    finish.(first.id)
    assert {:ok, resumed} = Runtime.resume_for_message(Repo.get!(Session, first.id))
    assert launch(resumed).mcpd_mounts == ["jira"]
    finish.(resumed)
    assert {:ok, _} = Workers.retry(Workers.owner(), "chk-5")
    assert launch(session("chk-5").id).mcpd_mounts == ["jira"]
    # The template itself keeps its mounts.
    assert Agents.current_version(Agents.get("worker")).mcpd_mounts == ["jira", "sentry"]
  end

  describe "a start that waits or fails" do
    @describetag spec: "ontic.sentry.worker"

    test "waits for the ticket, longer each time", c do
      row = asked!(c, %{ticket_id: nil})
      assert {:snooze, 30} = run()
      assert {:snooze, 120} = run(meta: %{"snoozed" => 2})
      assert again(row).state == :being_fixed

      done = %{ticket_gen: 1, ticket_done_gen: 1, ticket_error: "chk-1 names this issue already."}
      Repo.update!(Ecto.Changeset.change(row, done))
      assert :ok = run()
      assert %{state: :new, start_id: nil, answer: %{"failed" => why}} = again(row)
      assert why == "Its ticket could not be written. chk-1 names this issue already."
    end

    test "asks the PM again after the third failure, and the question says why", c do
      row = asked!(c, %{answer: %{"by" => "session:" <> Ecto.UUID.generate()}})
      assert {:error, "The conversation that answered is gone."} = run()
      assert again(row).state == :being_fixed
      assert :ok = run(attempt: 3, max_attempts: 3)
      row = again(row)
      assert {row.state, row.ticket_id} == {:new, "chk-5"}

      entry = Ask.entry(row, %{pulls: [], tickets: [], workers: []})

      question = %Ontic.Sentry.Question{
        code: "q-1",
        incidents: [entry],
        remind_at: DateTime.utc_now(),
        ticket_at: DateTime.utc_now()
      }

      assert Ask.text(c.link, question) =~
               "No worker could be started for it. The conversation that answered is gone."
    end

    test "is made again by the sweep, and gone once somebody closed the incident", c do
      row = asked!(c)
      SentryStart.reconcile()
      SentryStart.reconcile()
      assert [_one] = all_enqueued(worker: SentryStart)
      Repo.update!(Ecto.Changeset.change(row, state: :closed))
      assert :ok = run()
      assert Workers.get("chk-5") == nil
    end
  end
end
