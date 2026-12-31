defmodule Ontic.Worktrees.DiffGitTest do
  # The diff's one boundary test (ontic.git_diff.git_safety): the real
  # Ontic.Worktrees.Diff against real git in temp repos with no remote.
  # Git reads a HOME of its own and no system config, so only each repo's
  # own config counts; each commit names its author on the command line.
  use ExUnit.Case, async: true

  @moduletag :ops
  @moduletag timeout: 120_000

  alias Ontic.Worktrees
  alias Ontic.Worktrees.Diff

  setup do
    Ontic.TestEnv.mark_async()
    {root, 0} = System.cmd("pwd", ["-P"], cd: Ontic.TestTmp.dir!("diff-git"))
    root = String.trim(root)
    home = Path.join(root, "home")
    File.mkdir_p!(home)
    env = [{"HOME", home}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"PATH", System.get_env("PATH")}]
    Ontic.TestEnv.put(Worktrees, env: env)
    Ontic.TestEnv.put(Diff, impl: Diff)
    {:ok, root: root, env: env}
  end

  defp git!(repo, env, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-c", "user.name=Ontic", "-c", "user.email=ontic@example.invalid" | args],
        cd: repo,
        env: env,
        stderr_to_stdout: true
      )

    out
  end

  defp repo!(root, env, files) do
    repo = Path.join(root, "app")
    File.mkdir_p!(repo)
    git!(repo, env, ["init", "-q", "-b", "main"])
    write!(repo, files)
    git!(repo, env, ["add", "-A"])
    git!(repo, env, ["commit", "-q", "-m", "one"])
    repo
  end

  defp write!(repo, files) do
    for {path, body} <- files do
      File.mkdir_p!(Path.dirname(Path.join(repo, path)))
      File.write!(Path.join(repo, path), body)
    end
  end

  defp numbered(n), do: Enum.map_join(1..n, "", &"line #{&1}\n")

  # When git last wrote the index, never when it last read it.
  defp written(repo) do
    stat = File.stat!(Path.join(repo, ".git/index"), time: :posix)
    {stat.inode, stat.size, stat.mtime, stat.ctime}
  end

  defp row(listing, path), do: Enum.find(listing.files, &(&1.path == path))

  # A script that leaves a marker when anything runs it.
  defp trap!(root, name) do
    marker = Path.join(root, name <> ".ran")
    script = Path.join(root, name <> ".sh")
    File.write!(script, "#!/bin/sh\ntouch #{marker}\ncat\n")
    File.chmod!(script, 0o755)
    {script, marker}
  end

  @tag spec: "ontic.git_diff.git_safety"
  @tag spec: "ontic.git_diff.secret_safety"
  test "a hostile repo runs nothing in Ontic, keeps its index, and shows no secret", ctx do
    %{root: root, env: env} = ctx
    repo = repo!(root, env, %{"lib/a.ex" => numbered(6), ".env" => "A=1\n"})

    traps =
      for name <- ~w(fsmonitor textconv external clean), into: %{}, do: {name, trap!(root, name)}

    {fsmonitor, _} = traps["fsmonitor"]
    {textconv, _} = traps["textconv"]
    {external, _} = traps["external"]
    {clean, _} = traps["clean"]

    git!(repo, env, ["config", "core.fsmonitor", fsmonitor])
    git!(repo, env, ["config", "diff.evil.textconv", textconv])
    git!(repo, env, ["config", "diff.external", external])
    git!(repo, env, ["config", "filter.evil.clean", clean])
    git!(repo, env, ["config", "filter.evil.required", "true"])
    File.write!(Path.join(repo, ".git/info/attributes"), "*.ex diff=evil filter=evil\n")

    secret = Path.join(root, "id_ed25519")
    File.write!(secret, "PRIVATE KEY\n")
    File.ln_s!(secret, Path.join(repo, "notes.txt"))
    write!(repo, %{"lib/a.ex" => numbered(6) <> "token ghp_abc123\n", ".env" => "A=2\n"})
    index = written(repo)

    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.FoundSecrets)
    assert {:ok, listing} = Diff.files(repo, :uncommitted)

    assert %{status: :modified, added: 1, deleted: 0, hold: nil} = row(listing, "lib/a.ex")
    assert %{hold: :secret, added: nil} = row(listing, ".env")
    assert %{status: :untracked, hold: :link} = row(listing, "notes.txt")
    assert {:error, :secret} = Diff.hunks(repo, listing, ".env")
    assert {:error, :link} = Diff.hunks(repo, listing, "notes.txt")

    assert {:ok, %{lines: lines, cut: 0}} = Diff.hunks(repo, listing, "lib/a.ex")
    assert %{kind: :add, new: 7, text: text} = List.last(lines)
    assert text =~ "[redacted]"
    refute Enum.any?(lines, &(&1.text =~ "ghp_"))

    for {name, {_script, marker}} <- traps,
        do: refute(File.exists?(marker), "the #{name} trap ran")

    assert written(repo) == index
  end

  # git diff writes the index again when a file was touched, also with --no-optional-locks.
  @tag spec: "ontic.git_diff.git_safety"
  test "a file that was only touched is no change, and the index stays as it was", ctx do
    %{root: root, env: env} = ctx
    repo = repo!(root, env, %{"lib/a.ex" => numbered(6), "lib/b.ex" => numbered(6)})
    write!(repo, %{"lib/b.ex" => numbered(7)})
    # As a listing from before an edit was taken back.
    assert {:ok, %{files: [before]} = old} = Diff.files(repo, :uncommitted)
    old = %{old | files: [before, %{before | path: "lib/a.ex"}]}

    File.touch!(Path.join(repo, "lib/a.ex"), System.os_time(:second) - 3_600)
    index = Path.join(repo, ".git/index")
    kept = {written(repo), File.read!(index)}

    assert {:ok, listing} = Diff.files(repo, :uncommitted)
    assert [%{path: "lib/b.ex", added: 1, deleted: 0}] = listing.files
    assert {:ok, %{lines: [_ | _]}} = Diff.hunks(repo, listing, "lib/b.ex")
    assert {:ok, %{lines: []}} = Diff.hunks(repo, old, "lib/a.ex")

    assert {written(repo), File.read!(index)} == kept
  end

  @tag spec: "ontic.git_diff.secret_safety"
  @tag spec: "ontic.git_diff.scopes"
  test "renames check both paths, binaries and other bytes never decode, new files read whole",
       ctx do
    %{root: root, env: env} = ctx

    repo =
      repo!(root, env, %{
        "keys/server.pem" => "cert\n",
        "lib/b.ex" => numbered(3),
        "img.bin" => <<0, 1, 2, 3>>
      })

    git!(repo, env, ["mv", "keys/server.pem", "server.txt"])

    write!(repo, %{
      "img.bin" => <<0, 9, 9>>,
      "new.txt" => "one\ntwo\n",
      "latin.txt" => <<233, 10>>
    })

    git!(repo, env, ["rm", "-q", "lib/b.ex"])

    assert {:ok, listing} = Diff.files(repo, :uncommitted)

    assert %{status: :renamed, old: "keys/server.pem", hold: :secret} =
             row(listing, "server.txt")

    assert %{hold: :binary} = row(listing, "img.bin")
    assert %{status: :untracked, hold: :binary} = row(listing, "latin.txt")
    assert %{status: :deleted, added: 0, deleted: 3} = row(listing, "lib/b.ex")
    assert %{status: :untracked, added: 2, hold: nil} = row(listing, "new.txt")

    assert {:ok, %{lines: [%{kind: :hunk}, %{kind: :add, new: 1}, %{new: 2, text: "two"}]}} =
             Diff.hunks(repo, listing, "new.txt")

    assert {:ok, %{lines: [%{kind: :hunk} | removed]}} = Diff.hunks(repo, listing, "lib/b.ex")
    assert Enum.map(removed, & &1.old) == [1, 2, 3]
  end

  @tag spec: "ontic.git_diff.scopes"
  test "branch compares with origin/HEAD's branch as last fetched, with no fetch", ctx do
    %{root: root, env: env} = ctx
    repo = repo!(root, env, %{"lib/a.ex" => numbered(3)})
    git!(repo, env, ["update-ref", "refs/remotes/origin/trunk", "HEAD"])
    git!(repo, env, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"])
    git!(repo, env, ["checkout", "-q", "-b", "feat/x"])
    write!(repo, %{"lib/a.ex" => numbered(4), "lib/c.ex" => "c\n"})
    git!(repo, env, ["add", "-A"])
    git!(repo, env, ["commit", "-q", "-m", "two"])
    write!(repo, %{"lib/a.ex" => numbered(5)})

    assert Diff.base(repo) == "origin/trunk"
    assert {:ok, listing} = Diff.files(repo, :branch)
    assert listing.base == "origin/trunk"
    assert [%{path: "lib/a.ex", added: 1}, %{path: "lib/c.ex", status: :added}] = listing.files
    assert {:ok, %{lines: lines}} = Diff.hunks(repo, listing, "lib/a.ex")
    assert [%{kind: :add, new: 4}] = Enum.filter(lines, &(&1.kind == :add))

    git!(repo, env, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/-x"])
    assert Diff.base(repo) == "origin/main"
  end

  @tag spec: "ontic.git_diff.byte_cap"
  test "the stdout cap stops the command at the byte past it", ctx do
    started = System.monotonic_time(:millisecond)

    assert {:error, %{capped: true, stdout: out}} =
             Worktrees.run("yes", "yes", [], ctx.root, 30_000, max_bytes: 1_000)

    assert byte_size(out) == 1_000
    assert System.monotonic_time(:millisecond) - started < 10_000

    repo = repo!(ctx.root, ctx.env, %{"big.txt" => "a\n"})
    write!(repo, %{"big.txt" => String.duplicate("b", 600 * 1024) <> "\n"})
    assert {:ok, listing} = Diff.files(repo, :uncommitted)
    assert {:error, :large} = Diff.hunks(repo, listing, "big.txt")
  end
end
