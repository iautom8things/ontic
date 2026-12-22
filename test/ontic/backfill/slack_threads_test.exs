Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.SlackThreadsTest do
  # A Slack backfill chunk reads thread replies through
  # Sources.slack_entries/4, as refresh does: the channel mark moves by
  # top-level messages only, each thread keeps its own mark, a later chunk
  # follows a thread whose parent it no longer sees, and Slack's rate limit
  # part way through the threads keeps what was read.
  use Ontic.DataCase, async: true

  @moduletag :backfill

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.{Backfill, Sources}
  alias Ontic.Backfill.Work
  alias Ontic.BackfillHelper.{FakeExtractor, FakeMcpd}
  alias Ontic.People.Account

  @channel "C07THREADS"

  setup do
    %{triage: project} = fresh_project!()

    approved_sources!(project, [
      %{"kind" => "slack", "id" => @channel, "name" => "#threads", "reason" => "Discussion"}
    ])

    put_env(Ontic.Mcpd.Client, impl: FakeMcpd)
    put_env(Backfill, extractor: FakeExtractor)
    put_env(FakeExtractor, test: self(), script: fn _chunk, _ctx -> :ok end)
    %{project: project, run: run!(project)}
  end

  defp ts(seconds_ago),
    do: "#{DateTime.to_unix(DateTime.add(DateTime.utc_now(), -seconds_ago, :second))}.000100"

  # mcpd's full layout, newest first, with a "↗N replies" mark on parents.
  defp history(messages) do
    "conversations.history — count=#{length(messages)} has_more=false\n\n" <>
      Enum.map_join(messages, "\n\n", fn {user, ts, text, replies} ->
        mark = if replies > 0, do: " ↗#{replies} replies", else: ""
        "─── @#{user}  ts=#{ts}#{mark} ───\n#{text}"
      end)
  end

  defp replies(parent, messages) do
    "conversations.replies — count=#{length(messages) + 1} has_more=false\n\n" <>
      Enum.map_join([{"U0ANA00001", parent, "the parent"} | messages], "\n\n", fn {user, ts, text} ->
        "─── @#{user}  ts=#{ts}#{if ts != parent, do: " ↳#{parent}", else: ""} ───\n#{text}"
      end)
  end

  defp slack!(answer), do: put_env(FakeMcpd, test: self(), answer: answer)

  defp ids(chunk), do: for(item <- Repo.reload!(chunk).items, do: item["id"])

  @tag spec: "ontic.backfill.slack_thread_replies"
  @tag spec: "ontic.backfill.scn.slack_chunk_reads_threads"
  test "a chunk reads thread replies, and a later one follows the thread past its parent",
       %{project: project, run: run} do
    parent = ts(5 * 3600)
    reply1 = ts(4 * 3600)
    top = ts(3 * 3600)
    reply2 = ts(3600)
    late = ts(600)

    slack!(fn
      "slack_conversations_history", _ ->
        {:ok,
         history([
           {"U0ZURI0001", top, "the poller is back", 0},
           {"U0ANA00001", parent, "who owns it?", 2}
         ])}

      "slack_conversations_replies", %{"thread_ts" => ^parent} ->
        {:ok, replies(parent, [{"U0ZURI0001", reply1, "I do"}, {"U0BEA00001", reply2, "me too"}])}
    end)

    first = chunk!(run, :slack, 0, [], target: @channel, status: :pending)
    assert :ok = Work.perform(first.id)

    assert ids(first) == [parent, top, reply1, reply2]
    [_, _, _, item] = Repo.reload!(first).items
    assert item["locator"] == %{"channel" => @channel, "ts" => reply2, "thread_ts" => parent}
    assert %Account{id: bea} = Repo.get_by!(Account, external_id: "U0BEA00001")
    assert item["author_account_id"] == bea

    # A reply newer than every top-level message leaves the channel mark at
    # the newest top-level one; the thread keeps its own.
    marks = Sources.marks(project)
    assert marks[Sources.mark_key(%{"kind" => "slack", "id" => @channel})] == top
    assert Sources.slack_threads(project, @channel) == %{parent => {reply2, 2}}

    # The next chunk no longer sees the parent, and still reads its new reply.
    slack!(fn
      "slack_conversations_history", _ ->
        {:ok, history([])}

      "slack_conversations_replies", %{"thread_ts" => ^parent} ->
        {:ok,
         replies(parent, [
           {"U0ZURI0001", reply1, "I do"},
           {"U0BEA00001", reply2, "me too"},
           {"U0ZURI0001", late, "moved it"}
         ])}
    end)

    second = chunk!(run, :slack, 1, [], target: @channel, status: :pending)
    assert Work.since(second) == top
    assert Work.thread_marks(second) == %{parent => {reply2, 2}}
    assert :ok = Work.perform(second.id)

    assert_received {:mcpd_call, "slack_conversations_replies", %{"thread_ts" => ^parent}}
    assert ids(second) == [late]
    assert Sources.slack_threads(project, @channel) == %{parent => {late, 3}}
  end

  @tag spec: "ontic.backfill.slack_thread_replies"
  test "Slack's rate limit part way through the threads keeps what was read, and the next read takes the rest",
       %{project: project, run: run} do
    old = ts(5 * 86_400)
    new = ts(5 * 3600)
    reply = ts(3600)
    old_reply = ts(4 * 86_400)

    slack!(fn
      "slack_conversations_history", _ ->
        {:ok,
         history([{"U0ANA00001", new, "newer thread", 1}, {"U0ANA00001", old, "older thread", 1}])}

      "slack_conversations_replies", %{"thread_ts" => ^new} ->
        {:ok, replies(new, [{"U0ZURI0001", reply, "read"}])}

      "slack_conversations_replies", %{"thread_ts" => ^old} ->
        {:error, "conversations.replies failed: :rate_limited"}
    end)

    chunk = chunk!(run, :slack, 0, [], target: @channel, status: :pending)
    assert :ok = Work.perform(chunk.id)

    assert ids(chunk) == [old, new, reply]

    # The thread Slack kept us from reading starts at its parent, so the
    # next read follows it though the channel mark has moved past it.
    assert Sources.marks(project)[Sources.mark_key(%{"kind" => "slack", "id" => @channel})] == new
    assert Sources.slack_threads(project, @channel) == %{new => {reply, 1}, old => {old, 0}}

    # The refresh asks for the last day only, so it no longer sees `old`.
    slack!(fn
      "slack_conversations_history", %{"limit" => "1d"} ->
        {:ok, history([{"U0ANA00001", new, "newer thread", 1}])}

      "slack_conversations_replies", %{"thread_ts" => ^old} ->
        {:ok, replies(old, [{"U0ZURI0001", old_reply, "late to the old thread"}])}
    end)

    assert {:ok, %{added: [added], rate_limited: false}} =
             Sources.refresh(Repo.reload!(project), actor: :owner, kinds: ["slack"])

    assert added.locator["ts"] == old_reply
    assert added.locator["thread_ts"] == old
    assert Sources.slack_threads(project, @channel) == %{new => {reply, 1}, old => {old_reply, 1}}
  end

  @tag spec: "ontic.backfill.slack_thread_replies"
  test "past the 50 thread cap each new thread gets its start, and a start never takes back a newer mark",
       %{project: project, run: run} do
    parents = for i <- 1..52, do: ts(3600 + i * 60)

    slack!(fn
      "slack_conversations_history", _ ->
        {:ok, history(for p <- parents, do: {"U0ANA00001", p, "thread #{p}", 1})}

      "slack_conversations_replies", %{"thread_ts" => parent} ->
        {:ok,
         replies(parent, [{"U0ZURI0001", String.replace(parent, ".000100", ".000200"), "ok"}])}
    end)

    # The oldest two are past the cap: no read, but a start each.
    [older, oldest] = Enum.take(parents, -2)
    assert {:ok, read} = Sources.slack_entries(@channel, nil, %{})
    refute read.rate_limited?
    assert map_size(read.thread_marks) == 52
    assert read.thread_marks[older] == {older, 0}
    assert read.thread_marks[oldest] == {oldest, 0}

    # A scheduled refresh read `older` while the chunk ran: its newer mark stays.
    newer = String.replace(older, ".000100", ".000200")
    key = Sources.thread_key(@channel, older)
    Sources.put_marks!(project, %{key => {newer, 1}})

    chunk = chunk!(run, :slack, 0, [], target: @channel, status: :pending)
    assert :ok = Work.perform(chunk.id)

    threads = Sources.slack_threads(project, @channel)
    assert threads[oldest] == {oldest, 0}
    assert threads[older] == {newer, 1}
    assert map_size(threads) == 52

    Sources.start_marks!(project, %{key => {older, 0}})
    assert Sources.slack_threads(project, @channel)[older] == {newer, 1}
  end
end
