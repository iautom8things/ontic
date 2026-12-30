defmodule Ontic.Ops.KeptTest do
  # What Ontic keeps on the disk: its sizes, and who waits for them.
  use Ontic.DataCase, async: true

  @moduletag :ops
  @moduletag spec: "ontic.platform.kept_on_disk"

  import Ontic.ClaudeTranscript

  alias Ontic.Ops.Kept
  alias Ontic.ToolsHelpers

  test "a transcript counts once, one that is gone not at all, and the backups by name" do
    dir = Ontic.TestTmp.dir!("kept")
    Ontic.TestEnv.put(Ontic.Jobs.Backup, dir: dir, keep: 3)
    ext = if Application.fetch_env!(:ontic, :db) == :sqlite, do: "db", else: "dump"
    File.write!(Path.join(dir, "nightly-2026-12-29.#{ext}"), "12345")
    File.write!(Path.join(dir, "before-the-move.#{ext}"), "123")

    s = ToolsHelpers.seed!()
    at = &DateTime.add(~U[2026-12-01 08:00:00.000000Z], &1, :day)
    store = fn -> write!([prompt("Where is it?", DateTime.to_iso8601(at.(0)))]) end

    session = fn {id, pointer}, day ->
      ToolsHelpers.session!(s.pm, %{
        harness: :claude,
        harness_session_id: id,
        pointer: pointer,
        started_at: at.(day)
      })
    end

    gone = {_id, %{"store" => path}} = store.()
    session.(gone, 0)
    File.rm!(path)

    here = {_id, %{"store" => path}} = store.()
    session.(here, 2)
    session.(here, 4)

    kept = Kept.measure()
    assert kept.transcripts == File.stat!(path).size
    assert kept.conversations == 1
    assert kept.oldest == at.(2)
    assert %{backups: 8, nights: 1, keep: 3, newest_backup: %DateTime{}} = kept
    assert kept.database > 0

    # What crosses a link comes back as it was, and what makes no sense is unknown.
    json = kept |> Kept.to_json() |> Jason.encode!() |> Jason.decode!()
    assert Kept.from_json(json) == kept
    assert Kept.from_json(%{"database" => -1, "oldest" => 4}).database == nil
    assert Kept.from_json(nil) == nil
  end

  test "one reading answers all who ask within the hour, and a snapshot never waits for it" do
    test = self()

    read = fn ->
      send(test, {:reading, self()})
      receive do: (:go -> %{Kept.from_json(%{}) | database: 7})
    end

    server = start_supervised!({Kept, name: :"kept-#{System.unique_integer()}", read: read})
    assert Kept.current(server).database == nil
    assert_receive {:reading, reader}

    waits = Task.async(fn -> Kept.read(server) end)
    assert Kept.current(server).database == nil
    send(reader, :go)
    assert Task.await(waits).database == 7
    assert Kept.current(server).database == 7
    assert Kept.read(server).database == 7
    refute_received {:reading, _again}
  end

  test "a reading that breaks leaves every size unknown" do
    read = fn -> exit(:broken) end
    server = start_supervised!({Kept, name: :"kept-#{System.unique_integer()}", read: read})
    assert Kept.read(server) == Kept.from_json(%{})
  end
end
