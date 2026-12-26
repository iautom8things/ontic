defmodule Ontic.CommandRoutines.LogTest do
  # What a page, the database and an agent read of a command's files
  # (ontic.command_routines.req.log). The files are written by hand here. The host
  # tests let the runner write them.
  use ExUnit.Case, async: true

  alias Ontic.CommandRoutines.{Exec, Limits, Log, Run}

  @moduletag :runtime
  @moduletag spec: "ontic.command_routines.req.log"

  setup do
    run = %Run{id: Ecto.UUID.generate(), attempt: 1}
    dir = Exec.dir(run.id, 1)
    File.mkdir_p!(dir)
    on_exit(fn -> Exec.remove(run.id) end)
    %{run: run, dir: dir}
  end

  defp write!(dir, name, bytes), do: File.write!(Path.join(dir, name), bytes)

  describe "clean/1" do
    test "drops colours, titles, links and cursor moves" do
      assert Log.clean("\e[1;31mred\e[0m \e]0;title\aok \e]8;;https://x.test\e\\link\e]8;;\e\\") ==
               "red ok link"

      assert Log.clean("\e[2K\e[1Gdone\e(B\e=") == "done"
    end

    test "an unfinished title takes no later line with it" do
      assert Log.clean("\e]0;half a title\nnext") == "\nnext"
    end

    test "keeps the last state of a line drawn again" do
      assert Log.clean("10%\r50%\r100%\r\nnext\r\n") == "100%\nnext\n"
      assert Log.clean("abc\rxy") == "xy"
    end

    test "drops NUL and control characters, keeps tabs, and makes bad UTF-8 valid" do
      assert Log.clean("a\0b\tc\x07\x7F\u0085é") == "ab\tcé"
      assert Log.clean(<<"ok ", 0xFF, 0xFE, " ok">>) == "ok �� ok"
      assert String.valid?(Log.clean(:crypto.strong_rand_bytes(4096)))
    end
  end

  describe "tail/2" do
    test "gives the last lines and says whether there are earlier ones", %{run: run, dir: dir} do
      write!(dir, "output.log", "one\ntwo\nthree\n")

      assert %{text: "two\nthree", more?: true, cut?: false, bytes: 14, at: %DateTime{}} =
               Log.tail(run, 2)

      assert %{text: "one\ntwo\nthree", more?: false} = Log.tail(run, 3)
    end

    test "an empty log and a missing one have no text and no time", %{run: run, dir: dir} do
      none = %{text: "", more?: false, cut?: false, bytes: 0, at: nil}
      assert Log.tail(run, 10) == none
      write!(dir, "output.log", "")
      assert Log.tail(run, 10) == none
    end

    test "after a cut it goes on in the part before it", %{run: run, dir: dir} do
      write!(dir, "output.log.start", "first\n")
      write!(dir, "output.log.before", "8\n9\n")
      write!(dir, "output.log", "10\n")

      assert %{text: "9\n10", more?: true, cut?: true} = Log.tail(run, 2)
      assert %{text: "8\n9\n10", more?: true, cut?: true} = Log.tail(run, 10)

      # What came in the moment of the cut is lost, so the next line is another one.
      write!(dir, "output.log.before", "8\nhalf a li")
      assert %{text: "half a li\n10"} = Log.tail(run, 2)
    end

    test "a long log starts at a whole line", %{run: run, dir: dir} do
      line = String.duplicate("é", 40)
      write!(dir, "output.log", String.duplicate(line <> "\n", 5_000))

      assert %{text: text, more?: true} = Log.tail(run, 2_000)
      assert text |> String.split("\n") |> Enum.uniq() == [line]
      assert length(String.split(text, "\n")) == 2_000
    end

    test "one endless line can't fill a page", %{run: run, dir: dir} do
      write!(dir, "output.log", String.duplicate("x", 1_000_000))
      assert %{text: text, more?: true} = Log.tail(run, 10)
      assert byte_size(text) == 64 * 1024
    end
  end

  test "last_line/1 is the last line with text, in 200 characters", %{run: run, dir: dir} do
    assert Log.last_line(run) == nil
    write!(dir, "output.log", "\n \n")
    assert Log.last_line(run) == nil
    write!(dir, "output.log", "early\n\e[31mlate\e[0m  \n\n")
    assert Log.last_line(run) == "late"
    write!(dir, "output.log", String.duplicate("é", 300))
    assert Log.last_line(run) == String.duplicate("é", 200)
  end

  describe "result/1" do
    test "is what the script wrote, without blank lines around it", %{run: run, dir: dir} do
      write!(dir, "result.md", "\n \n  - a\n  - b\n\n")
      assert Log.result(run) == "  - a\n  - b"
    end

    test "nothing, blanks and a missing file are quiet", %{run: run, dir: dir} do
      assert Log.result(run) == ""
      write!(dir, "result.md", "")
      assert Log.result(run) == ""
      write!(dir, "result.md", " \n\e[0m\n")
      assert Log.result(run) == ""
    end

    test "something else than a plain file is quiet", %{run: run, dir: dir} do
      File.mkdir!(Path.join(dir, "result.md"))
      assert Log.result(run) == ""
    end

    test "a long one is cut at a line end and names its file", %{run: run, dir: dir} do
      write!(dir, "result.md", String.duplicate("a line of text\n", 2_000))
      path = Path.join(dir, "result.md")

      assert [text, note] = run |> Log.result() |> String.split("\n\n")
      assert note == "Cut at 16 KB. The whole text is in #{path}."
      assert byte_size(text) <= Limits.result_bytes()
      assert String.ends_with?(text, "\na line of text")
    end

    test "a long line is cut between two characters", %{run: run, dir: dir} do
      write!(dir, "result.md", "x" <> String.duplicate("é", 20_000))
      assert [text, _note] = run |> Log.result() |> String.split("\n\n")
      assert String.valid?(text)
      assert text =~ ~r/\Axé+\z/u
    end
  end
end
