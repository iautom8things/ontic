defmodule Ontic.Tools.LogsToolsTest do
  # The logs family reads Ontic's own log directory and nothing else.
  use Ontic.DataCase, async: true

  @moduletag :tools

  alias Ontic.{Agents, Paths, Tools}
  alias Ontic.Tools.Logs

  setup do
    Ontic.Ontology.Seeds.run!()
    dir = Paths.logs_dir()
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    outside = Path.join(Ontic.TestTmp.dir!("logs-outside"), "secret.txt")
    File.write!(outside, "outside the log dir\n")

    %{dir: dir, outside: outside}
  end

  defp ctx,
    do: "operator" |> Agents.get() |> Ontic.ToolsHelpers.session!() |> Tools.Context.for_session()

  defp read(args), do: Tools.call(ctx(), "logs.read", args)

  @tag spec: "ontic.tools.logs_read_only"
  test "logs.read refuses paths and symlinks outside the log directory and is granted only to logs.* holders",
       %{dir: dir, outside: outside} do
    assert "logs.read" in Enum.map(
             Tools.granted(Agents.current_version(Agents.get("operator"))),
             & &1.name
           )

    refute "logs.read" in Enum.map(
             Tools.granted(Agents.current_version(Agents.get("triage-pm"))),
             & &1.name
           )

    assert Enum.map(Logs.tools(), & &1.name) == ["logs.files", "logs.read"]

    File.write!(Path.join(dir, "ontic.log"), "09:10:00.000 [error] boom\n")
    File.ln_s!(outside, Path.join(dir, "linked.log"))

    for file <- ["../config/secret", outside, "linked.log", "..", "sub/ontic.log"] do
      assert {:error, message} = read(%{"file" => file})
      assert message =~ "reads only the files in Ontic's log directory, #{dir}"
      refute message =~ "outside the log dir"
    end

    assert {:ok, %{files: files}} = Tools.call(ctx(), "logs.files", %{})
    assert Enum.map(files, & &1.name) == ["ontic.log"]
  end

  @tag spec: "ontic.tools.logs_read_only"
  test "logs.read keeps a line with its stack, filters by pattern and time, and dates back from the last write",
       %{dir: dir} do
    path = Path.join(dir, "ontic.log")

    File.write!(path, """
    23:50:00.000 [error] yesterday's error
    09:10:00.000 request_id=F1 [error] ** (RuntimeError) the archive could not be read
        (ontic 0.1.0) lib/ontic/backfill/reader.ex:42: Ontic.Backfill.Reader.read/1
    09:20:00.000 [info] GET /projects/triage
    """)

    today = Date.utc_today()
    File.touch!(path, today |> local(~T[09:30:00]) |> DateTime.to_unix())

    assert {:ok, %{entries: [entry], matched: 1, left_out: 0}} =
             read(%{"pattern" => "error", "since" => since(today, ~T[09:00:00])})

    assert entry.text =~ "the archive could not be read"
    assert entry.text =~ "reader.ex:42"
    assert entry.at == "#{today} 09:10:00.000"

    assert {:ok, %{entries: all}} = read(%{})
    assert [first | _] = all
    assert first.at == "#{Date.add(today, -1)} 23:50:00.000"
    assert length(all) == 3

    assert {:ok, %{entries: [newest], left_out: 2}} = read(%{"limit" => 1})
    assert newest.text =~ "GET /projects/triage"
  end

  @tag spec: "ontic.tools.logs_read_only"
  test "logs.read counts a line with an impossible date as undated and still reads the others",
       %{dir: dir} do
    path = Path.join(dir, "ontic.log")
    bad = "2026-02-30 09:15:00.000 [error] no such day\n    under it"

    File.write!(path, """
    23:50:00.000 [info] the day before
    #{bad}
    09:20:00.000 [info] the last line
    """)

    today = Date.utc_today()
    File.touch!(path, today |> local(~T[09:30:00]) |> DateTime.to_unix())

    assert {:ok, %{entries: [first, undated, last]}} = read(%{})
    assert undated == %{at: nil, text: bad}
    assert last.at == "#{today} 09:20:00.000"
    assert first.at == "#{Date.add(today, -1)} 23:50:00.000"

    assert {:ok, %{entries: [^last], message: message}} =
             read(%{"since" => since(today, ~T[09:00:00])})

    assert message =~ "1 lines carry no time"
  end

  defp local(day, time) do
    {:ok, wall} = NaiveDateTime.new(day, time)
    DateTime.from_naive!(wall, Ontic.Ops.LocalZone.name(), Ontic.Ops.LocalZone)
  end

  defp since(day, time) do
    day
    |> local(time)
    |> DateTime.shift_zone!("Etc/UTC", Ontic.Ops.LocalZone)
    |> DateTime.to_iso8601()
  end
end
