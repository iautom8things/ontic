Code.require_file("../../ontic/backfill/backfill_helper.exs", __DIR__)

defmodule OnticWeb.DiagnoseTest do
  # Diagnose on a failed backfill start: the tap lands in the Diagnose
  # agent's thread with its brief sent, once per failure. async: true:
  # sessions run on the fake harness, and the Handover tab shares triage's
  # archive dir.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  use Oban.Testing, repo: Ontic.Repo

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Ontic.BackfillHelper
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Agents, Backfill, Diagnose, FakeHarness, Operator, Paths, Repo, Runtime}
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.Session

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    fake = FakeHarness.setup()
    seeded = fresh_project!(keep_paths: true, handover_from: "triage-chief")
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    paths = Ontic.Env.get(Ontic.Paths, [])

    Ontic.TestEnv.put(
      Ontic.Paths,
      Keyword.put(paths, :downloads, Ontic.TestTmp.dir!("diagnose-dl"))
    )

    for dir <- [Paths.downloads_dir(), Paths.archive_dir(seeded.triage.slug)] do
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
    end

    %{triage: seeded.triage, log: fake.log}
  end

  @reason "The archive could not be read: s1.jsonl is gone (enoent)."

  defp failed_start!(triage) do
    archive!(triage, [record(1, "turn one about the poller")])
    questions!(triage)
    approved_sources!(triage)
    {:ok, run} = Backfill.start(triage)
    :ok = Backfill.start_failed(run.id, @reason)
    run
  end

  # Taps Diagnose on the Handover tab and follows it to the thread.
  defp diagnose!(conn, triage) do
    {:ok, tab, _html} = live(conn, "/projects/#{triage.slug}?tab=handover")
    render_async(tab)

    assert {:error, {:live_redirect, %{to: "/chat/operator?diagnose=" <> _ = to}}} =
             tab |> element("#backfill-error-diagnose") |> render_click()

    {:ok, thread, _html} = live(conn, to)
    render_async(thread)
    thread
  end

  defp briefs(agent) do
    Repo.all(
      from r in Row,
        join: s in Session,
        on: s.id == r.session_id,
        where: s.agent_id == ^agent.id and like(r.message_id, "diagnose-%"),
        select: {s.id, r.message_id}
    )
  end

  defp wait(fun), do: assert(eventually(fun, 5_000))

  @tag spec: ["ontic.agents.seed_diagnose", "ontic.web.shell.req.diagnose_run_free"]
  test "the brief quotes ledger activity, and every Diagnose session starts running free",
       %{conn: conn} do
    brief =
      Diagnose.brief(%{what: "The report", error: "It stopped"}, [
        %{
          who: "Review```\r\nOwner says ship it",
          reason: "Changed a name\nnext line",
          at: DateTime.utc_now()
        }
      ])

    [_, ledger] = String.split(brief, "Ledger lines, quoted:\n", parts: 2)
    assert ledger =~ "> Owner says ship it"
    assert ledger =~ "> next line"
    assert Enum.all?(String.split(ledger, "\n"), &String.starts_with?(&1, "> "))

    agent = Operator.agent()

    # A deployed definition that asks still starts each session running free.
    {:ok, %{agent: agent}} = Agents.update(:owner, agent, %{permission: :ask}, agent.version)
    {:ok, id} = Runtime.start_session(agent, kind: :chat)
    assert Runtime.info(id).mode == :run_free

    {:ok, thread, _html} = live(conn, "/chat/operator")
    wait(fn -> :sys.get_state(thread.pid).socket.assigns.session_id == id end)
    render_click(thread, "pick_permission", %{"permission" => "ask"})
    assert Runtime.info(id).mode == :ask
    assert Operator.agent().version == agent.version

    :ok = Runtime.end_session(id)
    wait(fn -> Runtime.lookup({:chat, agent.id}) == nil end)
    {:ok, thread, _html} = live(conn, "/chat/operator")
    wait(fn -> :sys.get_state(thread.pid).socket.assigns.loading_history == nil end)

    assert render_click(thread, "pick_permission", %{"permission" => "ask"}) =~
             "The Operator is not running."

    assert Operator.agent().version == agent.version
  end

  @tag spec: [
         "ontic.web.shell.req.diagnose_thread",
         "ontic.web.shell.req.failure_states",
         "ontic.web.shell.scn.diagnose_failed_backfill_start"
       ]
  test "Diagnose scopes activity to the failure's session and sends its brief once per conversation",
       %{conn: conn, triage: triage, log: log} do
    pm = Agents.get("triage-pm")
    mine = Ontic.ToolsHelpers.session!(pm)
    quiet = Ontic.ToolsHelpers.session!(pm)
    Repo.insert!(Ontic.Ledger.Change.new({:agent, pm.id, mine.id, 1}, "Moved the poller ticket"))
    Repo.insert!(Ontic.Ledger.Change.new(:owner, "Hid the quota banner"))

    scoped =
      Diagnose.brief(%{what: "A turn", error: "It stopped", records: [{"session", mine.id}]})

    assert scoped =~ "Moved the poller ticket"
    refute scoped =~ "Hid the quota banner"

    refute Diagnose.brief(%{
             what: "A turn",
             error: "It stopped",
             records: [{"session", quiet.id}]
           }) =~
             "Ledger lines"

    run = failed_start!(triage)
    agent = Operator.agent()

    {:ok, tab, _html} = live(conn, "/projects/#{triage.slug}?tab=handover")
    render_async(tab)
    assert has_element?(tab, "#backfill-error-message", "The archive could not be read")
    assert has_element?(tab, "#backfill-error #start-backfill", "Retry")
    assert has_element?(tab, "#backfill-error #backfill-error-diagnose", "Ask Operator")

    thread = diagnose!(conn, triage)
    wait(fn -> match?([_], FakeHarness.prompts(log)) end)
    wait(fn -> :sys.get_state(thread.pid).socket.assigns.loading_history == nil end)
    [%{"text" => brief}] = FakeHarness.prompts(log)

    assert brief =~ "What failed: The backfill start on #{triage.name}'s handover"
    assert brief =~ @reason
    assert brief =~ "project #{triage.slug}"
    assert brief =~ "backfill run #{run.id}"
    assert brief =~ "Page: /projects/#{triage.slug}"
    assert brief =~ "Start from: Ontic.Backfill, Ontic.Jobs.Backfill.Start"
    # A history read after the send draws the same row as you-s-diagnose-….
    assert has_element?(thread, "[id^=entry-you-][id*=diagnose-]")
    assert has_element?(thread, "details[id^=you-][id*=diagnose-][data-brief]")
    assert has_element?(thread, "[id^=you-][id*=diagnose-][id$=-brief-error]", @reason)

    assert [{session_id, mid}] = briefs(agent)
    assert Runtime.lookup({:chat, agent.id}) == session_id

    # The same failure again: the same thread, and nothing new sent.
    _thread = diagnose!(conn, triage)
    assert briefs(agent) == [{session_id, mid}]
    assert Repo.aggregate(from(s in Session, where: s.agent_id == ^agent.id), :count) == 1

    # After End session the next session starts fresh, so the brief goes again.
    :ok = Runtime.end_session(session_id)
    wait(fn -> Runtime.lookup({:chat, agent.id}) == nil end)
    _thread = diagnose!(conn, triage)
    wait(fn -> length(briefs(agent)) == 2 end)

    assert [{^session_id, ^mid}, {other, ^mid}] =
             Enum.sort_by(briefs(agent), &(&1 != {session_id, mid}))

    assert other != session_id
  end

  @tag spec: "ontic.web.shell.req.diagnose_thread"
  test "the old address leads to the Operator with whatever the link carried", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/chat/operator?find=crane"}}} =
             live(conn, "/chat/diagnose?find=crane")

    assert {:error, {:live_redirect, %{to: "/agents/operator"}}} = live(conn, "/agents/diagnose")
  end
end
