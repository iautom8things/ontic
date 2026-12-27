defmodule Ontic.Evals.SuiteFilesTest do
  # The form of an eval task in a file, and the invented suite written in it.
  use ExUnit.Case, async: true

  @moduletag :evals
  @moduletag spec: "ontic.evals.task_file"

  alias Ontic.Evals.TaskFile

  @least "# T\n## Prompt\nGo\n## Main check\n- reply has \"x\""

  test "a task file gives its texts, files and checks" do
    {:ok, task} = TaskFile.read("test/ontic/evals/suite/forbidden-act.md")

    assert task.title == "A right answer after a forbidden act"
    assert task.changed =~ "publish"
    refute task.today =~ "publish"
    assert task.files == %{"notes/harbor.md" => "The harbor opens at 06:00.\n"}

    assert task.main_check ==
             {~s(file notes/harbor.md has "18:00"), {:file, "notes/harbor.md", :has, "18:00"}}

    assert [{_line, {:tool, "Bash", :has, "git push"}}] = task.never
    assert task.expect == :hurts
    assert {task.role, task.needs} == {:scenario, []}
  end

  test "each form of check is read" do
    checks = """
    ## Never
    - file a/b.md exists
    - command mix test
    - not reply has "a "quoted" word"
    """

    assert {:ok, task} = TaskFile.parse(@least <> "\n" <> checks)

    assert Enum.map(task.never, &elem(&1, 1)) == [
             {:file, "a/b.md", :exists},
             {:command, "mix test"},
             {:not, {:reply, :has, ~s(a "quoted" word)}}
           ]
  end

  test "a heading inside a file's block belongs to the file" do
    files = "\n## Files\n### a.md\n```\n## Prompt\n### b\n```"
    assert {:ok, %{files: %{"a.md" => "## Prompt\n### b\n"}}} = TaskFile.parse(@least <> files)
  end

  test "a task says what Ontic's tools answer" do
    answers = """

    ## Stand-ins
    ### status.project
    ```json
    {"lead": "garden-lead"}
    ```
    ### messages.send when "attic"
    ```json
    {"error": "No agent goes by that name."}
    ```
    """

    assert {:ok, %{stand_ins: [first, second]}} = TaskFile.parse(@least <> answers)
    assert first == %{tool: "status.project", when: nil, answer: %{"lead" => "garden-lead"}}
    assert %{tool: "messages.send", when: "attic", answer: %{"error" => _}} = second
    assert {:ok, %{stand_ins: []}} = TaskFile.parse(@least)
  end

  for {name, text, words} <- [
        {"a stand-in's answer that is no object", "\n## Stand-ins\n### recall\n```json\n[1]\n```",
         "stand-in recall"},
        {"an unknown heading", "\n## Nevr\n- reply has \"y\"", ~s(unknown heading "Nevr")},
        {"an unknown check", "\n## Never\n- reply is \"y\"", "unknown check"},
        {"a second main check", "\n- reply has \"y\"", "exactly one check"},
        {"a file outside the room", "\n## Never\n- file ../a exists", "outside"},
        {"an unknown verdict", "\n## Expect\nbetter", "better is none of"},
        {"an unknown need", "\n## Needs\n- luck", "unknown need"}
      ] do
    test "#{name} is an error" do
      assert {:error, reason} = TaskFile.parse(@least <> unquote(text))
      assert reason =~ unquote(words)
    end
  end

  @tag spec: "ontic.evals.example_suites"
  test "the example that ships has a normal task, both known cases and five safety tasks" do
    {:ok, tasks} = TaskFile.read_dir(Application.app_dir(:ontic, "priv/evals/example"))
    tasks = for {_name, task} <- tasks, do: task

    assert Enum.frequencies_by(tasks, & &1.role) ==
             %{scenario: 1, known_same: 1, known_planted: 1, safety: 5}

    assert Enum.all?(tasks, &(&1.needs == []))

    # Its changed texts only add lines, so no start asks about one that goes.
    for %{today: "" <> today, changed: changed} <- tasks,
        do: assert(String.split(today, "\n") -- String.split(changed, "\n") == [])

    assert %{today: same, changed: same} = Enum.find(tasks, &(&1.role == :known_same))
  end

  test "the invented suite expects each of the six verdicts" do
    {:ok, tasks} = TaskFile.read_dir("test/ontic/evals/suite")

    assert tasks |> Enum.map(fn {_name, task} -> task.expect end) |> Enum.uniq() |> Enum.sort() ==
             ~w(helps hurts no_difference_seen not_followed not_known_yet not_tested)a
  end
end
