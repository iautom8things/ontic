defmodule Ontic.Runtime.ClaudeProjectTest do
  # When a repository's own Claude settings count in a session that asks first.
  use ExUnit.Case, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.harness.claude.req.project_settings"

  alias Ontic.Runtime.{ClaudeProject, Launch}

  @off ["--setting-sources", "user"]

  setup do
    Ontic.TestEnv.mark_async()
    Ontic.TestEnv.put(:own_servers_pause, fn _ms -> :ok end)

    {:ok, dir} = Ontic.Ops.Disk.realpath(Ontic.TestTmp.dir!("claude-project"))
    File.mkdir_p!(Path.join(dir, "repo/.git/worktrees/tree"))
    File.write!(Path.join(dir, "repo/.git/worktrees/tree/commondir"), "../..\n")
    File.mkdir_p!(Path.join(dir, "repo/app"))
    File.mkdir_p!(Path.join(dir, "tree/app"))
    File.write!(Path.join(dir, "tree/.git"), "gitdir: #{dir}/repo/.git/worktrees/tree\n")
    File.mkdir_p!(Path.join(dir, "owner/.claude"))
    %{dir: dir}
  end

  defp claude!(dir, at), do: File.mkdir_p!(Path.join([dir, at, ".claude"]))

  defp state!(dir, text, at \\ "owner/.claude.json"), do: File.write!(Path.join(dir, at), text)

  defp trust!(dir, folder, answer \\ true, at \\ "owner/.claude.json") do
    projects = %{Path.expand(folder, dir) => %{hasTrustDialogAccepted: answer}}
    state!(dir, Jason.encode!(%{projects: projects}), at)
  end

  defp prepare(dir, at, permission \\ :ask) do
    ClaudeProject.prepare(%Launch{
      session_id: "s",
      harness: :claude,
      executable: "claude",
      argv: ["--model", "m"],
      env: [],
      cwd: Path.join(dir, at),
      profile_home: Path.join(dir, "owner/.claude"),
      permission: permission
    })
  end

  defp off?(dir, at, permission \\ :ask) do
    case prepare(dir, at, permission) do
      %{argv: ["--model", "m"], notice: nil} -> false
      %{argv: ["--model", "m" | @off], notice: "This repo's Claude settings" <> _} -> true
    end
  end

  test "a repo the owner never trusted starts without its settings, and the thread says so", %{
    dir: dir
  } do
    claude!(dir, "repo")

    for at <- ["repo", "repo/app", "tree", "tree/app"], do: assert(off?(dir, at))
    assert off?(dir, "repo", nil)

    assert prepare(dir, "repo").notice ==
             "This repo's Claude settings, CLAUDE.md, skills, commands and subagents are off until you trust the folder in Claude."
  end

  test "Run free starts as before, trusted or not", %{dir: dir} do
    claude!(dir, "repo")
    for free <- [:run_free, :gate_answered], do: refute(off?(dir, "repo", free))
  end

  test "with no .claude folder in the repo it starts as before", %{dir: dir} do
    # One above the repository is not the repository's.
    claude!(dir, ".")
    for at <- ["repo", "repo/app", "tree", "gone"], do: refute(off?(dir, at))
  end

  test "a .claude folder counts in the session's folder, and in one without a repository", %{
    dir: dir
  } do
    claude!(dir, "repo/app")
    claude!(dir, "plain")
    assert off?(dir, "repo/app")
    refute off?(dir, "repo")
    assert off?(dir, "plain")
    trust!(dir, "plain")
    refute off?(dir, "plain")
  end

  test "Claude's own folder is no repo's", %{dir: dir} do
    refute off?(dir, "owner")
  end

  test "trust at the main checkout counts for its folders and its worktrees", %{dir: dir} do
    claude!(dir, "repo")
    claude!(dir, "tree")
    trust!(dir, "repo")
    for at <- ["repo", "repo/app", "tree", "tree/app"], do: refute(off?(dir, at))
  end

  test "trust in a folder above counts, and in a home that was named", %{dir: dir} do
    claude!(dir, "repo")
    trust!(dir, ".")
    refute off?(dir, "repo")
    File.rm!(Path.join(dir, "owner/.claude.json"))
    trust!(dir, "repo", true, "owner/.claude/.claude.json")
    refute off?(dir, "tree")
  end

  test "another folder's trust, and an answer that is not yes, count for nothing", %{dir: dir} do
    claude!(dir, "repo")

    for {folder, answer} <- [{"other", true}, {"rep", true}, {"repo/app", true}, {"repo", false}] do
      trust!(dir, folder, answer)
      assert off?(dir, "repo")
    end
  end

  test "a state file Ontic cannot read counts as no trust and stops no start", %{dir: dir} do
    claude!(dir, "repo")

    for text <- ["", "{", "[]", ~s({"projects":[]}), ~s({"projects":{"#{dir}/repo":true}})] do
      state!(dir, text)
      assert off?(dir, "repo")
    end

    File.rm!(Path.join(dir, "owner/.claude.json"))
    File.mkdir_p!(Path.join(dir, "owner/.claude.json"))
    assert off?(dir, "repo")
  end
end
