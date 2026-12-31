defmodule OnticWeb.Peer.SnapshotNewsTest do
  # The hourly log line about the snapshots that linked machines read.
  use ExUnit.Case, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.peer_snapshot_reads"

  import ExUnit.CaptureLog

  alias OnticWeb.Peer.SnapshotNews

  setup do
    Ontic.TestEnv.mark_async()
    name = :"news-#{System.unique_integer([:positive])}"
    Ontic.TestEnv.put(SnapshotNews, name: name)
    Logger.put_module_level(SnapshotNews, :info)
    {:ok, news: start_supervised!({SnapshotNews, name: name})}
  end

  defp read!(peer, snapshot), do: SnapshotNews.read(peer, {SnapshotNews.parts(snapshot), 2048})

  defp line(news) do
    capture_log(fn ->
      send(news, :hour)
      :sys.get_state(news)
    end)
  end

  defp worker(id, action), do: %{"id" => id, "title" => "Secret plan", "last_action" => action}

  test "one line names what had changed for each full read, and nothing of what is in it", %{
    news: news
  } do
    first = %{
      "workers" => [worker("a", "Read"), worker("b", "Edit")],
      "leads" => [],
      "mcpd" => %{}
    }

    step = %{first | "workers" => [worker("a", "Read"), worker("b", "Bash")]}
    fewer = %{step | "workers" => [worker("b", "Bash")], "mcpd" => %{"up" => true}}

    for snapshot <- [first, step, fewer, fewer], do: read!("annex", snapshot)
    SnapshotNews.read("annex", :same)
    # Another machine is compared with what it read itself.
    read!("shed", fewer)

    line = line(news)
    assert line =~ "Linked machines read the snapshot 6 times, 5 in full, 10 KiB. "

    assert line =~
             "Changed: first read 2, mcpd 1, nothing 1, workers 1, workers.last_action 1. " <>
               "Largest: workers 0.1 in 1 rows, mcpd 0.0, leads 0.0"

    refute line =~ "Secret"
    refute line =~ "Bash"

    # The next hour starts at nothing, and an hour with no read has no line.
    refute line(news) =~ "Linked machines"
  end

  test "a field that all rows lose counts too, and a stop writes the line", %{news: news} do
    read!("annex", %{"agents" => [%{"key" => "a", "pinned" => true}]})
    read!("annex", %{"agents" => [%{"key" => "a"}]})
    :sys.get_state(news)

    assert capture_log(fn -> stop_supervised!(SnapshotNews) end) =~ "agents.pinned 1"
  end
end
