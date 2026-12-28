defmodule OnticWeb.ThreadStartingTest do
  # A thread opened while its next session still starts, here and from a linked machine
  # (ontic.web.threads.req.history_across_sessions).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{FakeHarness, Runtime, Threads}
  alias OnticWeb.ThreadLive.{Remote, Thread}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    history = [
      %{message_id: "q", role: :user, text: "Which rate applies?", tools: [], at: at(1)},
      %{message_id: "a", role: :assistant, text: "The rate of the day.", tools: [], at: at(2)}
    ]

    FakeHarness.put_env(FakeHarness, history: fn -> history end)
    {:ok, thread} = Threads.create(seeded.triage, %{title: "Rates"}, by: :owner)

    ended =
      session!(seeded.pm, %{
        thread_id: thread.id,
        status: :ended,
        end_reason: :idle,
        harness_session_id: "rates",
        pointer: %{"id" => "rates"}
      })

    %{s: seeded, thread: thread, ended: ended}
  end

  defp at(minute),
    do: ~U[2026-12-09 07:00:00Z] |> DateTime.add(minute, :minute) |> DateTime.to_iso8601()

  # A session as it is before its harness answered: no id and no pointer.
  defp starting!(ctx, attrs),
    do:
      session!(
        ctx.s.pm,
        Map.merge(%{thread_id: ctx.thread.id, status: :starting, turn: 0}, attrs)
      )

  defp said(session), do: for(m <- Thread.window(session, nil, nil).messages, do: m.text)

  @tag spec: "ontic.web.threads.req.history_across_sessions"
  test "the conversation stays while the session that goes on with it starts", ctx do
    starting = starting!(ctx, %{parent_session_id: ctx.ended.id})
    assert said(starting) == ["Which rate applies?", "The rate of the day."]

    # A start that never got an answer stands between them.
    again = starting!(ctx, %{parent_session_id: starting.id})
    assert said(again) == ["Which rate applies?", "The rate of the day."]

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
    assert eventually(fn -> render(view) =~ "The rate of the day." end, 5_000)

    {page, _state, _id} = Remote.page(Thread.load(ctx.thread.id))
    assert Jason.encode!(page["entries"]) =~ "The rate of the day."
  end

  @tag spec: "ontic.web.threads.req.history_across_sessions"
  test "the message that starts the session stands below, before the harness answers", ctx do
    FakeHarness.put_env(
      FakeHarness,
      FakeHarness |> Ontic.Env.get([]) |> Keyword.put(:answers, false)
    )

    {:ok, id} = Runtime.start_session(ctx.s.pm, thread_id: ctx.thread.id)
    :ok = Runtime.send_message(id, Ecto.UUID.generate(), "And on Friday?\n!hang")
    assert eventually(fn -> match?(%{current_turn: %{seq: 1}}, Runtime.info(id)) end, 5_000)
    assert %{harness_session_id: nil, pointer: nil} = Thread.session(id)

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
    assert eventually(fn -> render(view) =~ "And on Friday?" end, 5_000)

    assert [_before, below] =
             view |> element("#entries") |> render() |> String.split("The rate of the day.")

    assert below =~ "And on Friday?"

    {page, _state, _id} = Remote.page(Thread.load(ctx.thread.id))
    said = for %{"type" => "you", "text" => text} <- page["entries"], do: text
    assert said == ["Which rate applies?", "And on Friday?\n!hang"]
  end

  @tag spec: "ontic.web.threads.req.history_across_sessions"
  test "a session shows no conversation it does not go on with", ctx do
    {:ok, other} = Threads.create(ctx.s.triage, %{title: "Fees"}, by: :owner)

    assert said(starting!(ctx, %{})) == []
    assert said(starting!(ctx, %{thread_id: other.id, parent_session_id: ctx.ended.id})) == []
  end
end
