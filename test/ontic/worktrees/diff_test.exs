defmodule Ontic.Worktrees.DiffTest do
  # Ontic.Worktrees.Diff's caps, secret paths, screening and excerpts over
  # the stub, so nothing forks git (the real git is diff_git_test.exs).
  use ExUnit.Case, async: true

  @moduletag :ops

  alias Ontic.Worktrees.Diff

  setup do: Ontic.TestEnv.mark_async()

  @root "/tmp/diff-test-wt"

  defp answer(answer), do: Ontic.TestEnv.put(Diff, impl: Diff.Stub, answers: %{@root => answer})

  defp patch(lines), do: Enum.join(["diff --git a/x b/x", "--- a/x", "+++ b/x" | lines], "\n")

  @tag spec: "ontic.git_diff.drawer"
  @tag spec: "ontic.git_diff.secret_safety"
  @tag :capture_log
  test "hunks initially show 1,500 lines, never decode other bytes and stay hidden unscreened" do
    long = patch(["@@ -1,0 +1,2000 @@" | for(n <- 1..2000, do: "+row #{n}")])

    answer(%{
      uncommitted: [%{path: "long.txt"}, %{path: "latin.txt"}, %{path: "a.ex"}],
      patches: %{"long.txt" => long, "latin.txt" => <<"@@ -1 +1 @@\n+", 233>>, "a.ex" => "x"}
    })

    {:ok, listing} = Diff.files(@root, :uncommitted)
    assert {:ok, %{lines: lines, cut: cut}} = Diff.hunks(@root, listing, "long.txt")
    assert length(lines) + 3 + cut == 2004
    assert {:ok, %{lines: all, cut: 0}} = Diff.hunks(@root, listing, "long.txt", 3000)
    assert %{text: "row 2000", new: 2000} = List.last(all)
    assert {:error, :binary} = Diff.hunks(@root, listing, "latin.txt")

    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.UnfinishedSecrets)

    assert {:error, "Ontic could not check this diff for secrets" <> _} =
             Diff.hunks(@root, listing, "a.ex")
  end

  @tag spec: "ontic.git_diff.drawer"
  test "files stand by path, with numbers read as numbers" do
    paths = ~w(lib/step_10.ex lib/step_2.ex 9.md lib/step_1.ex lib/a/b.ex step_2b.ex)

    assert paths |> Enum.map(&%{path: &1}) |> Diff.in_order() |> Enum.map(& &1.path) ==
             ~w(9.md lib/a/b.ex lib/step_1.ex lib/step_2.ex lib/step_10.ex step_2b.ex)
  end

  @tag spec: "ontic.git_diff.comment_chip"
  test "an excerpt comes from the shown lines, on the side that still has them, screened" do
    lines =
      Diff.parse(
        patch([
          "@@ -1,3 +1,3 @@ defmodule A",
          " keep",
          "-old ghp_x",
          "+new",
          "@@ -10,2 +10,1 @@",
          "-gone one",
          "-gone two",
          "\\ No newline at end of file"
        ])
      )

    assert [
             %{kind: :hunk},
             %{kind: :ctx, old: 1, new: 1},
             %{kind: :del, old: 2},
             %{kind: :add, new: 2},
             %{kind: :hunk},
             %{kind: :del, old: 10},
             %{kind: :del, old: 11},
             %{kind: :note}
           ] = lines

    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.FoundSecrets)

    assert {:ok, %{from: 1, to: 2, side: :new, body: " keep\n-old [redacted]x\n+new"}} =
             Diff.excerpt(lines, 1, 3)

    assert Diff.span(lines, 0, 0) == {0, 3}
    assert Diff.span(lines, 3, 5) == :error
    assert {:ok, %{from: 10, to: 11, side: :old}} = Diff.excerpt(lines, 4, 4)
    assert :error = Diff.excerpt(lines, 2, 99)
  end
end
