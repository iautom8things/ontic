defmodule Ontic.Runtime.Gate.ReadsTest do
  # Which shell commands Ask me lets through without a question.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.Runtime.Gate.{Normalize, Reads}

  setup do
    dir = Ontic.TestTmp.dir!("gate-reads")
    File.write!(Path.join(dir, ".env"), "A=1")
    File.ln_s!(Path.join(dir, ".env"), Path.join(dir, "notes.md"))
    File.mkdir_p!(Path.join(dir, ".git"))
    File.mkdir_p!(Path.join(dir, "lib"))
    home = Ontic.TestTmp.dir!("gate-reads-home")

    for path <- [".codex-work/config.toml", ".config/gh/hosts.yml", "app/lib/a.ex"] do
      File.mkdir_p!(Path.dirname(Path.join(home, path)))
      File.write!(Path.join(home, path), "")
    end

    context = %{cwd: dir, env: %{"HOME" => home}}

    plain? = fn command, cwd ->
      %{"tool" => "Bash", "command" => command, "cwd" => cwd}
      |> Normalize.call(context)
      |> Reads.plain?(context)
    end

    {:ok, plain?: &plain?.(&1, dir), plain_in?: plain?, dir: dir, home: home}
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "plain reads go through, alone, in a line and in a pipe", %{plain?: plain?} do
    for command <- [
          "ls -la lib",
          "cd lib && cat ../AGENTS.md | head -40",
          "git status --short; git log --oneline -5",
          "git -C sub --no-pager diff main...HEAD -- lib",
          "git branch --show-current",
          "grep -rn 'def call' lib 2>/dev/null | wc -l",
          "find . -name '*.ex' 2>&1 | sort -u",
          "sed -n '1,80p' mix.exs",
          "bash -lc 'pwd && ls'",
          "jq -r '.scripts | keys[]' package.json",
          "jq -c --tab '.include' tsconfig.json",
          "find lib -maxdepth 2 -type f -mtime -3 -not -path '*/x/*' -print",
          "rg -n --type elixir -C3 'def (a|b)' lib",
          "rg -g '*.ex' -e '-ok'",
          "git log -5 --since=yesterday --format='%h %s' -S'def call' -- lib",
          "git diff --stat HEAD~2 && git show -U10 HEAD:mix.exs",
          "git grep -n -e call -- lib",
          "git blame -L 1,20 mix.exs",
          "tree -L 2 -I deps lib",
          "cd lib && { ls; }",
          "echo '{a,b}' \"{c,d}\" {}"
        ],
        do: assert(plain?.(command), command)
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "what writes, runs something else or can show a secret still asks", %{plain?: plain?} do
    for command <- [
          "mix test",
          "ls && rm -r lib",
          "echo hi > lib/a.ex",
          "cat a >> b",
          "cat a > /dev/null.txt",
          "ls $(rm a)",
          "find . -delete",
          "find . -exec rm {} +",
          "sed -i s/a/b/ lib/a.ex",
          "sort -o a b",
          "sort -uo a b",
          "rg --pre ./run.sh x",
          "git diff --output=a",
          "git -c core.pager=./run.sh log",
          "git branch new",
          "git push",
          "PAGER=./run.sh git log",
          "sudo cat a",
          "ls | xargs rm",
          "cat .env",
          "cat notes.md",
          "cat < .env",
          "cat <<< $(cat .env)",
          "jq . .env",
          "jq -n env",
          "jq -n '$ENV.API_KEY'",
          "jq -nf print.jq",
          "cat .e*",
          "git show main:.env",
          "cd ~/.ssh && cat id_ed25519",
          "bash -lc 'cat .env'"
        ],
        do: refute(plain?.(command), command)
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "a word that the shell writes anew asks", %{plain?: plain?} do
    for command <- [
          "find . -maxdepth 0 {-exec,echo,hi,\\;}",
          "find . -maxdepth 0 $'-exec' echo hi \\;",
          "find . -maxdepth 0 $\"-exec\" echo hi \\;",
          "rg --{pre=./x.sh,no-config} hello a.txt",
          "cat ~/.ss{h,}/id_rs{a,}",
          "cat ~/$'.ssh'/$'id_rsa'",
          "echo $'it\\'s' hi",
          "ls lib/{a,b}"
        ],
        do: refute(plain?.(command), command)
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "an option that is not known to read asks", %{plain?: plain?} do
    for command <- [
          "rg --hostname-bin ./x.sh hello a.txt",
          "rg --search-zip hello",
          "rg -nz hello",
          "git grep --open=./x.sh hello",
          "git grep -lO./x.sh hello",
          "git grep -n --open-files-in-pager hello",
          "git diff --outpu=a",
          "git diff --no-index a b",
          "git log --textconv",
          "find . -fprint a",
          "find . -files0-from a",
          "tree -o a",
          "tree -R -H . -L 1",
          "jq --from-file a.jq b.json",
          "jq -n 'import \"a\" as $a; $a'",
          "printf -v PATH ./bin",
          "test -v 'a[$(id)]'"
        ],
        do: refute(plain?.(command), command)
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "git asks where a folder itself is the git directory", %{plain?: plain?, dir: dir} do
    bare = Path.join(dir, "data/b")
    for sub <- ["objects", "refs", "sub"], do: File.mkdir_p!(Path.join(bare, sub))
    File.write!(Path.join(bare, "HEAD"), "ref: refs/heads/main")

    for command <- [
          "git -C data/b status",
          "git -C data -C b/sub status",
          "cd data/b && git log",
          "cd data/b; false && cd ../..; git status",
          "cd data/b && (cd ../..) && git status",
          "! cd . && cd data/b && git branch"
        ],
        do: refute(plain?.(command), command)

    assert plain?.("git -C data status")
    assert plain?.("cd lib && git status")
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "a search through a folder that holds a secret asks",
       %{plain?: plain?, plain_in?: plain_in?, home: home} do
    for command <- [
          "grep -r KEY .",
          "grep -rn KEY",
          "grep --recursive KEY ./",
          "rg --hidden KEY",
          "rg -uu KEY .",
          "rg -g '*' KEY",
          "rg KEY ~",
          "rg KEY ~/.config",
          "rg KEY ~/.codex-work",
          "rg KEY /",
          "grep -r KEY --include='*.yml' ~/.config",
          "diff -r lib ~/.config",
          "git diff lib ~/.config",
          "cat ~/.config/*/hosts.yml",
          "cat ~/.codex-work/conf*",
          "cat /proc/self/envir*"
        ],
        do: refute(plain?.(command), command)

    for command <- ["rg KEY", "cd && rg KEY", "cd app; rg KEY"],
        do: refute(plain_in?.(command, home), command)

    for command <- ["cd app && rg KEY", "rg KEY app", "cat a | grep KEY", "ls app/*/a.ex"],
        do: assert(plain_in?.(command, home), command)

    for command <- ["rg KEY", "rg --hidden KEY lib", "grep -rn -A 3 KEY lib", "cat lib/*.ex"],
        do: assert(plain?.(command), command)
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "the sign-in files of Claude and Codex and a program's environment ask", %{plain?: plain?} do
    for path <- [
          "~/.claude.json",
          "~/.claude-work/.claude.json",
          "~/.claude.json.backup",
          "~/.claude/.credentials.json",
          "~/.codex/config.toml",
          "~/.codex-work/config.toml",
          "/proc/1/environ",
          "/proc/self/task/1/environ"
        ],
        do: refute(plain?.("cat #{path}"), path)

    assert plain?.("cat config.toml lib/environ")
  end
end
