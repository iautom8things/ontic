defmodule Ontic.Runtime.Gate.ReadsTest do
  # Which shell commands Ask me lets through without a question.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.Runtime.Gate.{Normalize, Reads}

  setup do
    dir = Ontic.TestTmp.dir!("gate-reads")
    File.write!(Path.join(dir, ".env"), "A=1")
    File.ln_s!(Path.join(dir, ".env"), Path.join(dir, "notes.md"))
    context = %{cwd: dir, env: %{"HOME" => "/home/example"}}

    plain? = fn command ->
      %{"tool" => "Bash", "command" => command, "cwd" => dir}
      |> Normalize.call(context)
      |> Reads.plain?(context)
    end

    {:ok, plain?: plain?}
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
          "jq -r '.scripts | keys[]' package.json"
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
end
