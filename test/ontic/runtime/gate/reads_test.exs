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
          "echo '{a,b}' \"{c,d}\" {}",
          "ls lib/{a,b}",
          "ls *.{ex,exs}",
          "cat lib/{a,b}.ex lib/*.ex",
          "git log --oneline @{u}..",
          "git log main@{1}..HEAD~2 && git show HEAD^ v1^{commit}",
          "git describe --tags --match 'v*'",
          "tree -L2 lib",
          "[ a = b ] || [ a != b ]",
          "grep -n 'end$' lib/a.ex; grep \"a$|b$\" lib/a.ex",
          "echo owner/repo#12 50% a+b a:b,c café",
          "printf '%s\\n' lib 'a b' && printf '%-20s %b 100%%' a b",
          "(cd lib; (ls))",
          "grep -rn --include='*.ex' foo .",
          "grep -rn --include=*.ex --include=*.exs foo .",
          "cat ~/app/lib/a.ex > /dev/null 2>&1; ls 2>/dev/null | head",
          "file -b --mime-type lib/a.ex",
          "sed -n '1,5p' lib/a.ex lib/b.ex"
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
          "cat .e{nv,x}",
          "find lib {-delete,-x}",
          "echo {1..3}",
          "echo $['$(touch RAN)']",
          "((1+PATH['$(touch RAN)']))",
          "((1)) # \ntouch RAN",
          "ls; ((1+PATH['$(touch RAN)']))",
          "! ((PATH['$(touch RAN)']))",
          "(\\\n(PATH['$(touch RAN)']))",
          "bash -c '((1))'",
          "echo \"$\\\n(touch RAN)\"",
          "ls \"$\\\n(touch RAN)\"",
          "echo $\\\n(touch RAN)",
          "echo $\\\n['$(touch RAN)']",
          "echo \"$\\\n['$(touch RAN)']\"",
          "echo $HOME\\\n['$(touch RAN)']",
          "echo \"$HOME\\\n['$(touch RAN)']\"",
          "echo $\\\n\\\n{HOME}",
          "echo \"$['$(touch RAN)']\"",
          "rg --hidden KEY $=HOME",
          "rg --hidden KEY $~HOME",
          "rg --hidden KEY $^HOME",
          "rg --hidden KEY $+HOME",
          "rg --hidden KEY $HOME:h",
          "rg --hidden KEY \"$HOME:h\"",
          "rg --hidden KEY $HOME[1]",
          "ls *(egrep ';touch RAN;g')",
          "ls (pwd)",
          "ls @(ls)",
          "rg --hidden KEY ~mz",
          "ls ~+",
          "ls ~-",
          "ls a=~mz",
          "ls =ls",
          "ls ^a",
          "ls a\rb",
          "cd lib && cat $PWD/a",
          "cat $HOME\u00E9",
          "cat a\\"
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
          "sed -n 1p -e '1e id' a",
          "sed -n 1p -i a",
          "tree -P -- -o out .",
          "git diff -S -- --output=f /tmp/y",
          "jq -n --arg a -- -f p.jq",
          "file -f.env",
          "file --comp -m mg",
          "rg -L KEY",
          "printf -v PATH ./bin",
          "printf %d 'PATH[$(id)]'",
          "printf %5.1f 'PATH[$(id)]'",
          "printf '%s %i' a 'PATH[$(id)]'",
          "printf '%*s' 'PATH[$(id)]' a",
          "printf '\\x25d' 'PATH[$(id)]'",
          "printf -- %d 'PATH[$(id)]'",
          "printf %s* 'PATH[$(id)]'",
          "test -v 'a[$(id)]'",
          "[ -t 'PATH[$(id)]' ]",
          "test 'PATH[$(id)]' -eq 1"
        ],
        do: refute(plain?.(command), command)
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "a redirect that goes on behind its target writes a file", %{plain?: plain?} do
    for command <- [
          "echo code >&2'027_a.exs'",
          "echo code >&2\"x\"",
          "echo code >&2$HOME",
          "echo code > /dev/null'x'",
          "echo \\>&1-x/run.sh",
          "echo \\>&1"
        ],
        do: refute(plain?.(command), command)
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "a pattern that can find a file named like an option asks", %{plain?: plain?} do
    for command <- [
          "find . -maxdepth 0 [-]exec ./x.sh \\;",
          "find . -ex* ./x.sh \\;",
          "git grep -e hello *",
          "rg hello *",
          "jq . *",
          "tree ?",
          "sort *",
          "file *",
          "sed -n 1p *",
          "test *",
          "find . \"\"*",
          "cd l* && git status",
          "git -C l* status"
        ],
        do: refute(plain?.(command), command)

    for command <- [
          "ls *",
          "wc -l *.ex",
          "rg hello lib/*.ex",
          "git log -- lib/*",
          "find . -name '*'"
        ],
        do: assert(plain?.(command), command)
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "a command in a folder that nobody knows asks", %{home: home} do
    context = %{cwd: nil, env: %{"HOME" => home}}

    for command <- ["ls", "pwd", "git status", "cat \"$PWD/a\""] do
      call = Normalize.call(%{"tool" => "Bash", "command" => command}, context)
      refute Reads.plain?(call, context), command
    end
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
          "cd ~/.codex-work && cat conf*",
          "cat ~/*/*/hosts.yml",
          "grep -r KEY lib/*",
          "grep -rn KEY --include='*' .",
          "grep -rn KEY --include='*.env' .",
          "grep -rn KEY --include='*.ex' --include='.e*' .",
          "cat /proc/self/envir*"
        ],
        do: refute(plain?.(command), command)

    File.write!(Path.join(home, "app/credentials.json"), "")

    for command <- ["cat cred*", "cat *", "cat *.json"],
        do: refute(plain_in?.(command, Path.join(home, "app")), command)

    assert plain_in?.("cat *.ex", Path.join(home, "app"))
    assert plain?.("ls ~/*")

    above = home |> Path.dirname() |> then(&"cat #{&1}/*/.config/*/secret_key_base")
    refute plain?.(above), above

    for command <- ["rg KEY", "cd && rg KEY", "cd app; rg KEY"],
        do: refute(plain_in?.(command, home), command)

    for command <- ["cd app/lib && rg KEY", "rg KEY app/lib", "cat a | grep KEY", "ls app/*/a.ex"],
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

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "a quoted tilde is a folder of that name", %{plain?: plain?, dir: dir} do
    File.mkdir_p!(Path.join(dir, "~"))
    File.ln_s!(Path.join(dir, ".env"), Path.join(dir, "~/a"))

    for command <- ["cat '~/a'", "cat \"~\"/a", "cat \\~/a"],
        do: refute(plain?.(command), command)

    assert plain?.("grep '~ 1.0' mix.exs")
  end
end
