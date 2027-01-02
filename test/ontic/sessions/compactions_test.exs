defmodule Ontic.Sessions.CompactionsTest do
  # What a session keeps of its conversation's compactions once its transcript is read.
  use Ontic.DataCase, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.runtime.session.req.compactions_backfill"

  alias Ontic.{ClaudeTranscript, FakeHarness, Repo, Runtime, ToolsHelpers}
  alias Ontic.CompactionStores, as: Stores
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.{Compactions, Fill, Session}
  alias OnticWeb.ThreadLive.Thread

  @at ~U[2027-01-02 08:00:00.000000Z]

  setup do: %{pm: ToolsHelpers.seed!().pm, home: Ontic.TestTmp.dir!("compactions")}

  defp grok!(c, attrs \\ %{}) do
    pointer = Stores.grok!(c.home, "g-1", [{0, :auto}, {600, :manual}], @at)

    attrs =
      Map.merge(
        %{
          harness: :grok,
          pointer: pointer,
          harness_session_id: "g-1",
          status: :ended,
          started_at: @at
        },
        attrs
      )

    ToolsHelpers.session!(c.pm, attrs)
  end

  defp row(id, at), do: Fill.compaction(%{message_id: id, pre_tokens: 1}, "s", at)
  defp again(%{id: id}), do: Repo.get!(Session, id)
  defp ids(session), do: Enum.map(session.compactions, & &1["id"])

  test "one told live does not stand for the transcript, which is then read once", c do
    session = grok!(c)
    live = %{fill: %{}, row: row("g-1:1", DateTime.add(@at, 600))}
    :ok = Records.apply!(session, {:compacted, live})
    session = again(session)
    assert Compactions.unread?(session)
    assert %{count: 1, state: :reading} = Compactions.shown(session)

    assert Thread.read_compactions(session) == :ok
    session = again(session)
    refute Compactions.unread?(session)
    assert ids(session) == ["g-1:1", "g-1:0"]
    assert session.compactions_total == 2

    assert %{count: 2, state: :read, rows: [%{trigger: :manual}, %{trigger: :auto}]} =
             Compactions.shown(session)
  end

  test "a read that fails keeps nothing, so the next one reads again", c do
    session = grok!(c)
    File.rm!(session.pointer["store"])
    assert {:error, :gone} = Thread.read_compactions(session)
    assert %{compactions: nil, compactions_backfilled_at: nil} = again(session)

    # A chat that has no file before its first reply has none to read.
    fresh =
      grok!(%{c | home: Ontic.TestTmp.dir!("fresh")}, %{
        status: :idle,
        pointer: %{"home" => c.home, "id" => "g-9"}
      })

    assert {:error, :not_live} = Thread.read_compactions(fresh)
    unborn = ToolsHelpers.session!(c.pm, %{status: :ended, harness: :grok})
    assert Thread.read_compactions(unborn) == :ok
    assert %{compactions: [], compactions_total: 0} = again(unborn)
  end

  test "a resumed conversation names the session that ran each one", c do
    first = grok!(c)
    second = DateTime.add(@at, 300)
    resumed = grok!(c, %{parent_session_id: first.id, started_at: second})
    assert Thread.read_compactions(resumed) == :ok
    assert Enum.map(again(resumed).compactions, & &1["session_id"]) == [resumed.id, first.id]
  end

  test "a session that woke up writes what was read beside what it told meanwhile", c do
    owner = self()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    {:ok, id} = Runtime.start_session(c.pm, kind: :chat)
    read = [row("g-1:0", @at)]

    assert Records.compactions_read(id, read) == :live
    assert Repo.get!(Session, id).compactions == nil

    live = %{fill: %{}, row: row("g-1:1", DateTime.add(@at, 600))}
    :ok = Records.apply!(Repo.get!(Session, id), {:compacted, live})
    assert Runtime.compactions_read(id, read) == :ok
    session = Repo.get!(Session, id)
    assert ids(session) == ["g-1:1", "g-1:0"]
    refute Compactions.unread?(session)
  end

  test "an ended session that was read meanwhile is left alone", c do
    session = grok!(c)
    assert Runtime.compactions_read(session.id, [row("g-1:0", @at)]) == :ok
    assert Runtime.compactions_read(session.id, [row("g-1:7", @at)]) == :ok
    assert ids(again(session)) == ["g-1:0"]
  end

  test "a copy has the summary only where its transcript holds it", c do
    gone = %{"from" => "sparebox", "external_path" => "/made-up/unpacked/g-1.jsonl"}
    copy = grok!(c, %{pointer: gone})
    assert Thread.compaction(copy, "g-1:0") == {:error, {:not_copied, "sparebox"}}
    assert {:error, :encrypted} = Thread.compaction(%{copy | harness: :codex}, "t-1:i")
    assert {:error, :gone} = Thread.compaction(%{copy | harness: :claude}, "cb-1")
  end

  test "a summary of an earlier session of the thread is found by its id", c do
    at = DateTime.to_iso8601(@at)

    {id, pointer} =
      ClaudeTranscript.write!([
        %{
          "type" => "system",
          "subtype" => "compact_boundary",
          "uuid" => "cb-1",
          "timestamp" => at
        },
        %{
          "type" => "user",
          "uuid" => "u",
          "isCompactSummary" => true,
          "message" => %{"content" => "Count."}
        }
      ])

    first =
      ToolsHelpers.session!(c.pm, %{
        harness: :claude,
        harness_session_id: id,
        pointer: pointer,
        status: :ended,
        started_at: @at
      })

    second = grok!(c, %{handoff_from_id: first.id, started_at: DateTime.add(@at, 900)})
    assert {:ok, %{summary: "Count."}} = Thread.find_compaction(second, "cb-1")
    assert {:ok, %{summary: "## Goal" <> _}} = Thread.find_compaction(second, "g-1:0")
    assert {:error, :gone} = Thread.find_compaction(second, "g-2:0")
  end

  test "one machine reads a transcript once at a time" do
    test = self()
    wait = fn -> send(test, {:reads, self()}) && receive(do: (:go -> :ok)) end
    asked = Task.async(fn -> Compactions.look("s-look", wait) end)
    assert_receive {:reads, reader}
    assert Compactions.look("s-look", fn -> flunk("read twice") end) == :reading
    send(reader, :go)
    assert Task.await(asked) == :read
    assert Compactions.look("s-look", fn -> {:error, :gone} end) == :failed
  end
end
