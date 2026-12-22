Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.ReaderTest do
  # Ontic.Backfill.Reader on archive files written here: it opens the files
  # itself, so each answer is the files' text as stored.
  use ExUnit.Case, async: true

  @moduletag :backfill

  import Ontic.BackfillHelper, only: [record: 2, record: 3, uuid: 1]

  alias Ontic.Archive.{ArchiveFile, Import}
  alias Ontic.Backfill.{Reader, Records}

  # An archive of files named as given, each holding its records as JSONL.
  defp archive!(files) do
    dir = Ontic.TestTmp.dir!("reader")

    %Import{
      files:
        for {name, records} <- files do
          path = Path.join(dir, name)
          File.write!(path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")))
          %ArchiveFile{name: name, path: path, size: File.stat!(path).size}
        end
    }
  end

  defp uuids(records), do: Enum.map(records, & &1.uuid)

  @tag spec: "ontic.backfill.archive_tools_one_archive"
  @tag spec: "ontic.visibility.transcripts_as_stored"
  test "records reads every file in name order, each record once, as stored" do
    key = "ghp_" <> for(_ <- 1..36, into: "", do: <<Enum.random(?a..?z)>>)
    a = [record(1, "turn 1"), record(2, "the deploy key is #{key}")]
    # b.jsonl resumed the session, so it repeats record 2 before going on.
    b = [record(2, "the deploy key is #{key}"), record(3, "turn 3")]
    archive = archive!([{"b.jsonl", b}, {"a.jsonl", a}])

    assert {:ok, records} = Reader.records(archive)
    assert uuids(records) == [uuid(1), uuid(2), uuid(3)]
    assert Enum.at(records, 1).text == "the deploy key is #{key}"

    same = Enum.map_join(a ++ b, "\n", &Jason.encode!/1)
    assert records == Records.parse(same)
  end

  @tag spec: "ontic.backfill.archive_tools_one_archive"
  test "search matches in any case, through JSON escapes and beyond ASCII, and caps" do
    archive =
      archive!([
        {"s1.jsonl",
         [
           record(1, ~s(Zuri said "move the poller")),
           record(2, "L'école ferme à midi"),
           record(3, "the POLLER again"),
           record(4, [%{"type" => "tool_result", "tool_use_id" => "t", "content" => "poller ok"}],
             role: "user"
           )
         ]}
      ])

    assert {:ok, %{matches: [said], left_out: 0}} = Reader.search(archive, ~s(SAID "Move), 5)
    assert said.uuid == uuid(1)

    assert {:ok, %{matches: [ecole]}} = Reader.search(archive, "ÉCOLE", 5)
    assert ecole.uuid == uuid(2)

    assert {:ok, %{matches: two, left_out: 1}} = Reader.search(archive, "poller", 2)
    assert uuids(two) == [uuid(1), uuid(3)]
  end
end
