defmodule Ontic.Runtime.HandoffCanaryTest do
  # A harness switch hands the next session the previous one's turns in
  # its first prompt only: the text never lands in Postgres.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Agents, ClaudeTranscript, FakeHarness, Repo}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session

  @sentinel "CANARY-HANDOFF-7f3a"

  defp switched!(agent, pointer, hsid) do
    version = Agents.current_version(agent)

    Repo.insert!(%Session{
      agent_id: agent.id,
      agent_version_id: version.id,
      kind: :chat,
      harness: :claude,
      model: version.model,
      profile: version.profile,
      domain: :work,
      project_id: agent.project_id,
      status: :ended,
      end_reason: :harness_switched,
      harness_session_id: hsid,
      pointer: pointer,
      started_at: ~U[2026-12-09 06:41:00.000000Z],
      ended_at: ~U[2026-12-09 07:10:00.000000Z]
    })
  end

  defp tables_holding(text) do
    "SELECT tablename FROM pg_tables WHERE schemaname = 'public'"
    |> Repo.query!()
    |> Map.fetch!(:rows)
    |> List.flatten()
    |> Enum.filter(fn table ->
      %{rows: [[n]]} =
        Repo.query!(~s|SELECT count(*) FROM "#{table}" t WHERE t::text LIKE $1|, ["%#{text}%"])

      n > 0
    end)
  end

  setup do
    # Leave headroom above the 300 ms production cap under partitioned gates.
    Ontic.TestEnv.put(Ontic.Context.Handoff, budget_ms: 2_000)
    :ok
  end

  @tag spec: "ontic.runtime.session.req.handoff"
  @tag spec: "ontic.runtime.session.req.context_block"
  @tag spec: "ontic.runtime.session.scenario.handoff_after_switch"
  test "after a harness switch the first prompt carries the turns and no table holds them", %{
    seeded: s,
    log: log
  } do
    import ClaudeTranscript

    {hsid, pointer} =
      write!(
        [
          prompt("Remember #{@sentinel} for the poller", "2026-12-09T06:41:00Z"),
          said("msg_1", "Noted #{@sentinel}.", "2026-12-09T06:41:10Z")
        ],
        "handoff-canary"
      )

    previous = switched!(s.pm, pointer, hsid)

    # The switch picks another harness; a pick on the same one resumes.
    id = start!(s.pm, harness: :codex, model: "gpt-5.2")
    say!(id, "m-1", "carry on")
    await_status(id, :idle)

    assert List.last(FakeHarness.starts(log))["resume"] == nil
    prompt = List.last(FakeHarness.prompts(log))["text"]
    assert prompt =~ ~r/\A<ontic-context>/
    assert prompt =~ "User: Remember #{@sentinel} for the poller"
    assert prompt =~ "You: Noted #{@sentinel}."
    assert Repo.get!(Session, id).handoff_from_id == previous.id

    # The scan finds what a row does hold: the previous session's id.
    assert "sessions" in tables_holding(hsid)
    assert tables_holding(@sentinel) == []
  end

  @tag spec: "ontic.runtime.session.req.restart"
  test "a restart cannot move waiting messages into another scope" do
    %{agent: agent} = env_pm!()

    previous =
      Ontic.ToolsHelpers.session!(agent, %{
        status: :ended,
        end_reason: :restarted,
        ended_at: DateTime.utc_now(),
        turn: 0
      })

    next = Ontic.ToolsHelpers.session!(agent, %{status: :idle, turn: 0})

    {:ok, row} =
      Inbox.put(previous.id, %{by: :owner, message_id: "pending", text: "Private note"})

    for {field, value} <- [
          agent_id: Ecto.UUID.generate(),
          thread_id: Ecto.UUID.generate(),
          project_id: Ecto.UUID.generate(),
          domain: :work
        ] do
      refute Map.fetch!(next, field) == value
      Inbox.move_after_restart(previous, Map.replace!(next, field, value))
      assert [^row] = Inbox.waiting(previous.id)
      assert Inbox.waiting(next.id) == []
    end

    Inbox.move_after_restart(previous, next)
    assert Inbox.waiting(previous.id) == []
    assert [%{message_id: "pending", text: "Private note"}] = Inbox.waiting(next.id)
  end

  @tag spec: "ontic.runtime.session.req.restart"
  test "restart never reuses the claude session, even for a worker notice" do
    %{agent: agent} = env_pm!()

    {:ok, %{agent: agent}} =
      Agents.update(
        :owner,
        agent,
        %{harness: :claude, model: "opus", instructions: "First"},
        agent.version
      )

    id = start!(agent)
    await_event(id, {:session_started, _})
    original = Repo.get!(Session, id).harness_session_id
    assert is_binary(original)

    {:ok, %{version: saved}} =
      Agents.update(:owner, agent, %{instructions: "Revised"}, agent.version)

    assert :ok = Ontic.Runtime.restart_session(id)
    await_status(id, :ended)
    assert Repo.get!(Session, id).end_reason == :restarted
    assert Ontic.Runtime.lookup({:chat, agent.id}) == nil
    sender = Ontic.ToolsHelpers.session!(agent, %{kind: :worker, ticket_ref: "test-1"})

    assert :ok =
             Ontic.Watches.Deliver.to_session(
               id,
               "Worker notice: ready",
               %{session_id: sender.id, via: "workers.notify"},
               "notice"
             )

    next = Ontic.Runtime.lookup({:chat, agent.id})
    refute next == id
    assert Repo.get!(Session, next).agent_version_id == saved.id
    assert eventually(fn -> match?(%{turn_seq: 1, status: :idle}, Ontic.Runtime.info(next)) end)
    fresh = Repo.get!(Session, next)
    assert is_binary(fresh.harness_session_id)
    refute fresh.harness_session_id == original
    assert is_nil(fresh.parent_session_id)
  end
end
