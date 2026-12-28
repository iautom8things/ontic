defmodule Ontic.Evals.FoldersTest do
  use Ontic.DataCase, async: true

  alias Ontic.Evals.{Folders, Suite}

  @moduletag :evals
  @moduletag spec: "ontic.studio.folders"

  @task "# Tide\n## Prompt\nWhen?\n## Main check\n- reply has \"09:10\""

  test "a folder is read in its own domain, once, and only that domain takes it off" do
    path = Ontic.TestTmp.dir!("folders")
    File.write!(Path.join(path, "tide.md"), @task)

    for _ <- 1..2, do: assert({:ok, %{tasks: [_]}} = Folders.add(:work, path))
    assert [{folder, {:ok, _suite}}] = Folders.read(:work)
    assert Folders.read(:personal) == []

    Folders.remove(:personal, folder.id)
    assert [_] = Folders.read(:work)
    Folders.remove(:work, folder.id)
    assert Folders.read(:work) == []
  end

  test "a path may start at the home directory" do
    assert {:error, words} = Folders.add(:work, "~/no-such-folder-of-tasks")
    assert words =~ Path.join(Ontic.Paths.home(), "no-such-folder-of-tasks")
  end

  test "two folders of one name stay two" do
    for {title, dir} <- [{"Tide", "a"}, {"Wind", "b"}] do
      path = Path.join([Ontic.TestTmp.dir!("folders"), dir, "tasks"])
      File.mkdir_p!(path)
      File.write!(Path.join(path, "t.md"), String.replace(@task, "Tide", title))
      {:ok, _suite} = Folders.add(:work, path)
    end

    assert ["Tide", "Wind"] =
             for({_folder, {:ok, %{tasks: [task]}}} <- Folders.read(:work), do: task.name)
  end

  test "an empty, a missing and a half written path save nothing" do
    suites = Repo.all(Suite)
    empty = Ontic.TestTmp.dir!("folders")
    missing = Path.join(empty, "gone")

    for {path, words} <- [
          {empty, "has no task"},
          {missing, "no such file or directory"},
          {"evals/tasks", "Write the whole path"}
        ] do
      assert {:error, reason} = Folders.add(:work, path)
      assert reason =~ words
    end

    assert Folders.read(:work) == []
    assert Repo.all(Suite) == suites
  end
end
