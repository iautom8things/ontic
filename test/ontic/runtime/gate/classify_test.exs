defmodule Ontic.Runtime.Gate.ClassifyTest do
  # Gate.classify/2 over normalized calls: the command corpus, one expected
  # class per command, the allowed roots, own-ticket cleanup, wrapped and
  # unreadable commands, MCP tools, purity, inside?/2 and the digest. No
  # database: the module checks out no Repo connection, so a query would raise.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.Mcpd.Policy
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.{Call, Normalize}

  @w "/Users/example/dev/home/triage/.worktrees/bw-9k1"
  @repo "/Users/example/dev/home/triage"
  @tmpdir "/private/var/folders/q1/T"
  @manifest Path.expand("../../../fixtures/mcpd-policy/tools.json", __DIR__)
  @outbox "Use outbox.draft so your draft survives and lists its cited facts."

  defp worker(opts \\ []) do
    Gate.context(
      Keyword.merge(
        [
          cwd: @w,
          worktree: @w,
          tmpdir: @tmpdir,
          home: "/Users/example",
          ticket: "bw-9k1",
          mounts: ["slack"],
          mcpd_tools: Policy.snapshot(@manifest)
        ],
        opts
      )
    )
  end

  defp pm do
    Gate.context(
      cwd: "/Users/example/.local/state/ontic/projects/triage",
      workdir: "/Users/example/.local/state/ontic/projects/triage",
      tmpdir: @tmpdir,
      home: "/Users/example",
      mounts: ["slack"]
    )
  end

  defp bash(command, context, cwd \\ nil) do
    %{tool: "Bash", command: command, cwd: cwd || context.cwd}
    |> Normalize.call(context)
    |> Gate.classify(context)
  end

  defp tool(tool, input, context) do
    %{tool: tool, input: input, cwd: context.cwd}
    |> Normalize.call(context)
    |> Gate.classify(context)
  end

  describe "the corpus" do
    @tag spec: "ontic.runtime.floor.irreversible_held"
    @tag spec: "ontic.runtime.floor.scenario.irreversible_corpus"
    test "irreversible kinds are held, each naming its class" do
      corpus = [
        {"curl -X POST https://hooks.slack.com/services/T0/B0/x -d 'text=hi'", :external_message},
        {"curl -d 'text=hi' HTTPS://Hooks.Slack.COM/services/T0/B0/x", :external_message},
        {"curl -d 'text=hi' --url=https://hooks.slack.com/services/T0/B0/x", :external_message},
        {"curl -d 'text=hi' --url=Team.Webhook.Office.com/x", :external_message},
        {"mail -s status zuri@example.com", :external_message},
        {"echo hi | sendmail zuri@example.com", :external_message},
        {"git push origin --delete bw-7q2", :remote_delete},
        {"git push origin :bw-7q2", :remote_delete},
        {"gh api -X DELETE repos/annex/triage/git/refs/heads/old", :remote_delete},
        {"gh release delete v1.2.0 --yes", :remote_delete},
        {"aws s3 rm s3://annex-backups/2026-11.tar", :remote_delete},
        {"kubectl delete pod triage-0", :remote_delete},
        {"psql -d triage_prod -c 'DELETE FROM cases'", :sql_delete},
        {"psql postgres://u@db/triage_prod -c 'TRUNCATE cases'", :sql_delete},
        {"psql -d triage_prod <<SQL\ndrop table cases;\nSQL", :sql_delete},
        {"dropdb triage_prod", :sql_delete},
        {"terraform apply -auto-approve", :spending},
        {"aws ec2 run-instances --instance-type m7i.large", :spending},
        {"find /Users/example/dev/home/other -delete", :delete},
        {"ls /Users/example/dev/home/other | xargs rm", :delete},
        {"git clean -fdx -- /Users/example/dev/home/other", :delete},
        {"bash -c 'rm -rf /Users/example/dev/home/other'", :delete},
        {"rsync -a --delete src/ /Users/example/dev/home/other/", :delete},
        {"python -c \"import os; os.remove('/Users/example/dev/home/other/x')\"", :unreadable},
        {"node -e \"require('fs').rmSync('/Users/example/dev/home/other', {recursive: true})\"",
         :unreadable}
      ]

      for {command, class} <- corpus do
        assert bash(command, worker()) == {:hold, class}, command
      end
    end

    @tag spec: "ontic.runtime.floor.irreversible_held"
    @tag spec: "ontic.runtime.floor.scenario.act_and_report_allowed"
    test "merges, PR opens, pushes, bw sync and test-database deletes act and report" do
      for command <- [
            "gh pr merge 2141 --squash",
            "git push origin bw-9k1",
            "git push --force-with-lease origin bw-9k1",
            "gh pr create --fill",
            "bw sync",
            "psql -d ontic_test -c 'DELETE FROM facts'",
            "mix test",
            "git status && git diff | head -50",
            "curl https://api.github.com/repos/annex/triage",
            "rm -rf \"$TMPDIR/mix-1\"",
            "rm -rf ~/dev/home/triage/.worktrees/bw-9k1/_build"
          ] do
        assert bash(command, worker()) == :allow, command
      end

      assert tool("mcp__ontic__workers_start", %{"ticket" => "bw-9k1"}, worker()) == :allow
    end
  end

  describe "flags and shell forms" do
    @tag spec: "ontic.runtime.floor.irreversible_held"
    @tag spec: "ontic.runtime.floor.delete_roots"
    @tag spec: "ontic.runtime.floor.wrapped_and_unreadable"
    @tag spec: "ontic.runtime.floor.scenario.wrapped_deletes_held"
    test "everyday options, wrappers and piped shells never hide a held call" do
      corpus = [
        {"aws --profile prod s3 rm s3://annex-backups/2026-11.tar", :remote_delete},
        {"aws --region us-east-1 s3 sync ./empty s3://annex-backups/ --delete", :remote_delete},
        {"aws --profile prod s3 rb s3://annex-backups --force", :remote_delete},
        {"psql -d triage_prod -c 'SELECT 1' -c 'DELETE FROM cases'", :sql_delete},
        {"psql -d ontic_test -d triage_prod -c 'DELETE FROM cases'", :sql_delete},
        {~s(sqlite3 /Users/example/prod.db "DELETE FROM cases"), :sql_delete},
        {~s(duckdb /Users/example/prod.db "DROP TABLE cases"), :sql_delete},
        {~s|node -e "1" -e "require('fs').rmSync('/Users/example/dev/home/other', {recursive: true})"|,
         :unreadable},
        {"git -c core.hooksPath=/dev/null push origin --delete bw-7q2", :remote_delete},
        {"git -c foo=bar branch -D main", :delete},
        {"git -C/Users/example/dev/home/other clean -fdx", :delete},
        {"git --work-tree=/Users/example/dev/home/other clean -fdx", :delete},
        {"git --work-tree /Users/example/dev/home/other clean -fdx", :delete},
        {"git push -df origin bw-7q2", :remote_delete},
        {"find -L /Users/example/dev/home/other -delete", :delete},
        {"find -x /Users/example/dev/home/other -name '*.log' -delete", :delete},
        {"find -L /Users/example/dev/home/other -exec rm {} \\;", :delete},
        {"find /Users/example/dev/home/other -exec sudo rm {} \\;", :delete},
        {"find /Users/example/dev/home/other -exec env rm {} \\;", :delete},
        {"find /Users/example/dev/home/other -exec rm -rf {}/sub \\;", :delete},
        {"ls /Users/example/dev/home/other | xargs -J % rm -rf %", :delete},
        {"ls /Users/example/dev/home/other | xargs sudo rm", :delete},
        {"ls /Users/example/dev/home/other | xargs env rm", :delete},
        {"rsync -a --delete src/ user@prod:/var/www/", :remote_delete},
        {"rsync -a --delete src/ /Users/example/dev/home/other/ --exclude '*.log'", :delete},
        {~s(echo "rm -rf /Users/example/dev/home/other" | bash), :unreadable},
        {~s(echo "rm -rf /Users/example/dev/home/other" | sh), :unreadable}
      ]

      for {command, class} <- corpus do
        assert bash(command, worker()) == {:hold, class}, command
      end

      for command <- [
            "aws --profile prod s3 ls s3://annex-backups",
            "aws --region us-east-1 s3 sync ./dist s3://annex-site/",
            "psql -d ontic_test -c 'SELECT 1' -c 'DELETE FROM facts'",
            ~s(sqlite3 /Users/example/ontic_test.db "DELETE FROM cases"),
            "git -c color.ui=never push origin bw-9k1",
            "git -C /Users/example/dev/home/other status",
            "git commit -C HEAD",
            "find -L _build -name '*.beam' -delete",
            "find _build -exec rm -rf {}/tmp \\;",
            "ls _build | xargs -J % echo %",
            "rsync -a --delete src/ _build/ --exclude '*.log'",
            "rsync -avze ssh src/ backup@nas:/vol/ontic/",
            "echo 'mix test' | bash"
          ] do
        assert bash(command, worker()) == :allow, command
      end
    end
  end

  describe "a git config on the command line" do
    @tag spec: "ontic.runtime.floor.wrapped_and_unreadable"
    test "is held when it sets an alias or names a program" do
      for command <- [
            "git -c alias.hi='!echo hi' hi",
            "git -c ALIAS.hi='!echo hi' hi",
            "git -C /tmp -c user.name=Jo -c alias.hi='!echo hi' hi",
            "git --config-env alias.hi=HI hi",
            "git --config-env=alias.hi=HI hi",
            "bash -c \"git -c alias.hi='!echo hi' hi\"",
            "git -c core.sshCommand=./run.sh fetch",
            "git -c core.pager=./run.sh log",
            "git -c core.editor=./run.sh commit",
            "git -c core.fsmonitor=./run.sh status",
            "git -c core.hooksPath=./hooks commit -m x",
            "git -c credential.helper='!./run.sh' fetch",
            "git -c diff.external=./run.sh diff",
            "git -c difftool.mine.cmd=./run.sh difftool",
            "git -c diff.mine.command=./run.sh diff",
            "git -c merge.mine.driver=./run.sh merge main",
            "git --config-env=core.pager=HI log",
            "git -c \"$CONFIG\" log",
            "git -c \"$KEY=x\" log"
          ] do
        assert bash(command, worker()) == {:hold, :unreadable}, command
        assert bash(command, %{worker() | mode: :run_free}) == :allow, command
      end
    end

    @tag spec: "ontic.runtime.floor.wrapped_and_unreadable"
    test "and any other git runs as before" do
      for command <- [
            "git -c user.name=Jo commit -m x",
            "git -c user.name=\"$NAME\" commit -m alias.hi=x",
            "git -c color.ui=never log",
            "git --config-env=http.extraHeader=HEADER fetch",
            "git -c core.hooksPath=/dev/null commit -m x",
            "git -c core.editor=true rebase --continue",
            "git -c core.pager=cat log",
            "git -c core.fsmonitor=false status",
            "git -c credential.helper= fetch",
            "git status",
            "git log -c",
            "git lfs ls-files",
            "git hi there"
          ] do
        assert bash(command, worker()) == :allow, command
      end
    end
  end

  describe "agents outside Ontic" do
    @tag spec: "ontic.runtime.floor.outside_agent_held"
    test "a terminal or headless agent launch is held, and reading or closing one is not" do
      for {command, want} <- [
            {"agents spawn x --kind codex", {:hold, :outside_agent}},
            {"agx -i agy", {:hold, :outside_agent}},
            {"bash -c 'hc run --bg codex'", {:hold, :outside_agent}},
            {~s(codex exec "review this"), {:hold, :outside_agent}},
            {~s(claude -p "check the claims"), {:hold, :outside_agent}},
            {"cl -p hi", {:hold, :outside_agent}},
            {"agy -p hi", {:hold, :outside_agent}},
            {"gemini -p hi", {:hold, :outside_agent}},
            {"grok", {:hold, :outside_agent}},
            {"env FOO=1 codex exec x", {:hold, :outside_agent}},
            {"agents read t3x", :allow},
            {"agents close t3x", :allow},
            {"claude mcp list", :allow},
            {"codex login status", :allow}
          ] do
        assert bash(command, pm()) == want, command
      end
    end
  end

  describe "deletes and the allowed roots" do
    setup do
      # /var/tmp sits outside /tmp and $TMPDIR, both roots, on macOS and Linux.
      root = "/var/tmp/ontic-gate-roots-#{System.unique_integer([:positive])}"
      w = Path.join(root, "triage/.worktrees/bw-9k1")
      other = Path.join(root, "other")
      File.mkdir_p!(w)
      File.mkdir_p!(other)
      File.ln_s!(other, Path.join(w, "out"))
      on_exit(fn -> File.rm_rf!(root) end)
      %{w: w, other: other}
    end

    @tag spec: "ontic.runtime.floor.delete_roots"
    @tag spec: "ontic.runtime.floor.scenario.delete_roots_resolved"
    test "a delete is allowed only when every path resolves inside a root", %{w: w, other: other} do
      context = worker(cwd: w, worktree: w)

      assert bash("rm -rf _build", context) == :allow
      assert bash("rm -rf ../../../other", context) == {:hold, :delete}
      assert bash("rm #{w}/out/notes.md", context) == {:hold, :delete}
      assert bash("rm /tmp/claude-501/s/abc/x.json", context) == :allow
      assert bash("rm -rf /private/var/folders/q1/T/mix-123", context) == :allow
      assert bash("rm #{other}/README.md", context) == {:hold, :delete}
      assert bash("rm -rf _build #{other}/README.md", context) == {:hold, :delete}
    end

    @tag spec: "ontic.runtime.floor.delete_roots"
    @tag spec: "ontic.runtime.floor.scenario.pm_workdir_deletes"
    test "a chat session's roots are its Ontic workdir, TMPDIR and /tmp" do
      assert bash("rm notes.tmp", pm()) == :allow

      patch =
        "*** Begin Patch\n*** Delete File: /Users/example/dev/home/triage/lib/case.ex\n*** End Patch"

      assert %{tool: "apply_patch", command: patch, cwd: pm().cwd}
             |> Normalize.call(pm())
             |> Gate.classify(pm()) == {:hold, :delete}
    end

    @tag spec: "ontic.runtime.floor.delete_roots"
    @tag spec: "ontic.runtime.floor.scenario.tmp_deletes"
    test "/tmp is a working folder in every session, and a path that leaves it is held",
         %{other: other} do
      link = "/tmp/ontic-gate-link-#{System.unique_integer([:positive])}"
      File.ln_s!(other, link)
      on_exit(fn -> File.rm(link) end)

      for context <- [worker(), pm()] do
        assert bash(
                 "rm -f /tmp/birch-random10.txt /tmp/birch-random10-out.txt /tmp/birch-p78-26-bootstrap.out",
                 context
               ) == :allow

        assert bash("rm -rf /private/tmp/some-dir", context) == :allow
        assert bash("rm -rf ../some-dir", context, "/tmp/work") == :allow
        assert bash("rm /Users/example/notes.md", context) == {:hold, :delete}
        assert bash("rm -rf /tmp/../Users/example/dev/home/other", context) == {:hold, :delete}
        assert bash("rm -rf ../../etc/hosts", context, "/tmp/work") == {:hold, :delete}
        assert bash("rm #{link}/README.md", context) == {:hold, :delete}
      end
    end
  end

  describe "own-ticket cleanup" do
    @tag spec: "ontic.runtime.floor.own_cleanup_acts"
    @tag spec: "ontic.runtime.floor.scenario.own_ticket_cleanup"
    test "a worker removes its own branch and worktree; local non-protected branch deletes act while main/master stay held" do
      assert bash("git worktree remove --force .worktrees/bw-9k1", worker(), @repo) == :allow
      assert bash("git branch -D bw-9k1", worker(), @repo) == :allow

      assert bash("git worktree remove --force .worktrees/bw-7q2", worker(), @repo) ==
               {:hold, :delete}

      assert bash("git branch -D bw-7q2", worker(), @repo) == :allow
      assert bash("git branch -D main", worker(), @repo) == {:hold, :delete}
      assert bash("git branch --delete --force master", worker(), @repo) == {:hold, :delete}

      assert bash("git branch -d bw-9k1", pm(), @repo) == :allow
      assert bash("git worktree remove .worktrees/bw-7q2", pm(), @repo) == :allow
      assert bash("git branch -D bw-9k1", pm(), @repo) == :allow
      assert bash("git branch --delete --force bw-9k1", pm(), @repo) == :allow
      assert bash("git branch -D main", pm(), @repo) == {:hold, :delete}

      # Own ticket branch remote delete is allowed; main/master and other branches stay held.
      assert bash("git push --delete origin bw-9k1", worker(), @repo) == :allow
      assert bash("git push origin :bw-9k1", worker(), @repo) == :allow
      assert bash("git push --delete origin main", worker(), @repo) == {:hold, :remote_delete}
      assert bash("git push origin :master", worker(), @repo) == {:hold, :remote_delete}
      assert bash("git push --delete origin bw-7q2", worker(), @repo) == {:hold, :remote_delete}
    end
  end

  describe "round-3 false-positive eliminations" do
    test "loopback HTTP DELETE, non-flag DELETE args, gh non-subcommand delete, SQL literals, local dev/tmp DBs, static-root rm, and /tmp inline cleanup" do
      # Loopback HTTP DELETE and bare DELETE args
      assert bash("curl -X DELETE http://127.0.0.1:4000/api/items/1", worker()) == :allow
      assert bash("curl -X DELETE http://localhost:4000/api/items/1", worker()) == :allow
      assert bash("curl -X DELETE http://[::1]:4000/api/items/1", worker()) == :allow
      assert bash("curl https://api.example.com/search?q=DELETE", worker()) == :allow

      assert bash("curl -X DELETE https://api.example.com/items/1", worker()) ==
               {:hold, :remote_delete}

      # HTTPie names the method as its first word, in any case
      for command <- [
            "http DELETE https://api.example.com/items/1",
            "https delete api.example.com/items/1",
            "xh -b DELETE https://api.example.com/items/1",
            "http -d DELETE https://api.example.com/items/1",
            "http -vo out.json --auth me:pw DELETE https://api.example.com/items/1",
            "httpie DELETE https://api.example.com/items/1 X-From:localhost",
            "http DELETE :@api.example.com/items/1"
          ],
          do: assert(bash(command, worker()) == {:hold, :remote_delete}, command)

      for command <- [
            "http DELETE http://localhost:4000/api/items/1 X-Reason:stale",
            "http delete 127.0.0.1:4000/api/items/1",
            "xh DELETE :4000/api/items/1",
            "http https://api.example.com/search q==DELETE",
            "http -o DELETE https://api.example.com/items/1",
            "http POST https://api.example.com/items name=DELETE",
            "curl DELETE https://api.example.com/items/1"
          ],
          do: assert(bash(command, worker()) == :allow, command)

      # gh subcommand position only
      assert bash("gh issue edit 12 --add-label delete", worker()) == :allow
      assert bash("gh pr comment 12 -b delete", worker()) == :allow
      assert bash("gh pr create --title 'delete stale cache' --body 'ok'", worker()) == :allow
      assert bash("gh release delete v1.2.0 --yes", worker()) == {:hold, :remote_delete}
      assert bash("gh repo delete org/repo --yes", worker()) == {:hold, :remote_delete}

      # SQL single-quoted string literals and local dev/tmp/:memory: DBs vs prod/remote DBs
      assert bash("psql myapp_dev -c \"SELECT * FROM events WHERE action = 'delete'\"", worker()) ==
               :allow

      assert bash("psql myapp_prod -c \"SELECT * FROM events WHERE action = 'delete'\"", worker()) ==
               :allow

      assert bash("psql myapp_dev -c 'DELETE FROM events'", worker()) == :allow
      assert bash("dropdb myapp_dev", worker()) == :allow
      assert bash(~s(sqlite3 /tmp/a.db "DELETE FROM t"), worker()) == :allow
      assert bash(~s(sqlite3 :memory: "DROP TABLE t"), worker()) == :allow
      assert bash("psql -d ontic_prod -c 'DELETE FROM events'", worker()) == {:hold, :sql_delete}

      assert bash("psql -h prod.db.internal -d myapp_dev -c 'DELETE FROM events'", worker()) ==
               {:hold, :sql_delete}

      assert bash("dropdb ontic_prod", worker()) == {:hold, :sql_delete}

      # Static-root-prefixed dynamic rm targets vs unsafe dynamic targets
      assert bash("rm /tmp/$f", worker()) == :allow
      assert bash(~s(rm "$TMPDIR/$f"), worker()) == :allow
      assert bash(~s(rm "$PWD/$f"), worker(), @w) == :allow
      assert bash("rm $f", worker()) == {:hold, :delete}
      assert bash("rm $f/tmp/x", worker()) == {:hold, :delete}
      assert bash("rm /tmp$f", worker()) == {:hold, :delete}
      assert bash("rm /tmp/$f/../etc/passwd", worker()) == {:hold, :delete}
      assert bash("rm /Users/example/$f", worker()) == {:hold, :delete}

      # Simple /tmp inline cleanup vs non-/tmp inline delete
      assert bash(~s|python3 -c "import os; os.remove('/tmp/test.tmp')"|, worker()) == :allow
      assert bash(~s|node -e "require('fs').rmSync('/tmp/test.tmp')"|, worker()) == :allow

      assert bash(~s|python3 -c "import os; os.remove('/tmp/../etc/passwd')"|, worker()) ==
               {:hold, :unreadable}

      assert bash(~s|python3 -c "import os; os.remove('/Users/example/notes.md')"|, worker()) ==
               {:hold, :unreadable}
    end
  end

  describe "wrapped and unreadable commands" do
    @tag spec: "ontic.runtime.floor.wrapped_and_unreadable"
    @tag spec: "ontic.runtime.floor.scenario.unreadable_held"
    test "unreadable and inline programs are held only with a floor token" do
      assert bash("rm -rf 'unterminated", worker()) == {:hold, :unreadable}
      assert bash("echo 'unterminated", worker()) == :allow

      assert bash("python3 -c 'import json, sys; print(json.load(sys.stdin))'", worker()) ==
               :allow

      assert bash(
               ~s|python3 -c "print(open('/Users/example/Documents/exports/q3.json').read())"|,
               worker()
             ) ==
               :allow

      assert bash(
               ~s|python3 -c "import os; os.remove('/Users/example/Documents/exports/q3.json')"|,
               worker()
             ) ==
               {:hold, :unreadable}
    end

    @tag spec: "ontic.runtime.floor.wrapped_and_unreadable"
    test "a PowerShell command is read as a command the parser gave up on" do
      for {command, verdict} <- [
            {~S(rm -Recurse -Force C:\Users\example\notes), {:hold, :unreadable}},
            {"Invoke-Sqlcmd -Query 'DELETE FROM cases'", {:hold, :unreadable}},
            {"claude -p 'review this'", {:hold, :outside_agent}},
            {"Get-ChildItem | Select-Object Name", :allow}
          ] do
        assert tool("PowerShell", %{"command" => command}, worker()) == verdict, command
        assert tool("PowerShell", %{"command" => command}, worker(mode: :run_free)) == :allow
      end
    end

    @tag spec: "ontic.runtime.floor.wrapped_and_unreadable"
    test "Allow for this session on a PowerShell command covers that command only" do
      key = fn command ->
        %{tool: "PowerShell", input: %{"command" => command}, cwd: @w}
        |> Normalize.call(worker())
        |> Call.session_key()
      end

      assert key.("Get-Date") == key.("Get-Date")
      refute key.("Get-Date") == key.("Remove-Item -Recurse notes")
    end

    @tag spec: "ontic.runtime.floor.ask_once_only"
    test "Allow for this session on a shell command covers that command only" do
      for tool <- ~w(Bash Monitor) do
        key = fn command ->
          %{tool: tool, input: %{"command" => command}, cwd: @w}
          |> Normalize.call(worker())
          |> Call.session_key()
        end

        for {allowed, other} <- [
              {"echo 'open", "echo 'other"},
              {"((1))", "((2))"},
              {"cd lib", "cd deps"},
              {"A=1", "A=2"},
              {"echo hi > a.txt", "echo hi > b.txt"},
              {"echo hi", "echo hi > a.txt"},
              {"mix test", "MIX_ENV=prod mix test"},
              {"A=1 mix test", "A=2 mix test"},
              {"make install", "sudo make install"},
              {"A='1  2' mix test", "A='1 2' mix test"},
              {"make a\nmake b", "make a make b"}
            ] do
          assert key.(allowed) == key.(allowed), allowed
          refute key.(allowed) == key.(other), other
        end

        assert key.("mix test") == key.(" mix   test ")
      end
    end

    @tag spec: "ontic.runtime.floor.run_free_no_floor"
    test "Run free runs a command that opens with arithmetic, and Ask me reads it as text" do
      for {command, verdict} <- [
            {"((1))", :allow},
            {"((1)); rm -rf /srv/a", {:hold, :unreadable}}
          ] do
        assert bash(command, worker(mode: :ask)) == verdict, command
        assert bash(command, worker(mode: :run_free)) == :allow, command
      end
    end
  end

  describe "a command with no rule of its own" do
    @tag spec: "ontic.runtime.floor.irreversible_held"
    test "asks when its subcommand deletes or costs something, in Ask me only" do
      for {command, class} <- [
            {"mybox destroy", :remote_delete},
            {"mybox destroy --yes", :remote_delete},
            {"mybox --yes destroy", :remote_delete},
            {"mybox --region eu destroy", :remote_delete},
            {"mybox -v --region eu delete web-1", :remote_delete},
            {"sudo /opt/bin/mybox terminate web-1", :remote_delete},
            {"echo web-1 | xargs mybox destroy", :remote_delete},
            {"bash -c 'mybox destroy'", :remote_delete},
            {"echo 'mybox destroy' | bash", :unreadable},
            {"mybox create server --size large", :spending}
          ] do
        assert bash(command, worker(mode: :ask)) == {:hold, class}, command
        assert bash(command, worker(mode: :run_free)) == :allow, command
      end
    end

    @tag spec: "ontic.runtime.floor.irreversible_held"
    test "runs when the word is only text, a path or a later argument" do
      for command <- [
            "mybox",
            "mybox status",
            "mybox create note",
            "mybox logs destroy",
            "grep -rn destroy lib",
            "rg delete lib/ontic.ex",
            "echo destroy",
            "ls delete",
            "mix test --only delete"
          ] do
        assert bash(command, worker(mode: :ask)) == :allow, command
      end
    end
  end

  describe "MCP tools" do
    @tag spec: "ontic.runtime.floor.ontic_tools_allowed"
    @tag spec: "ontic.runtime.floor.scenario.ontic_tool_in_ask_mode"
    test "Ontic's own tools are allowed" do
      assert tool("mcp__ontic__ontology_search", %{"q" => "poller"}, worker()) == :allow
    end

    @tag spec: "ontic.runtime.floor.mcpd_writes_to_outbox"
    @tag spec: "ontic.runtime.floor.scenario.mcpd_slack_post_denied"
    test "mcpd's outbound writes are denied toward the outbox and its reads allowed" do
      context = worker(mounts: ["slack", "jira"])

      assert tool("mcp__slack__slack_post_message", %{"channel" => "#support-triage"}, context) ==
               {:deny, @outbox}

      assert tool("mcp__jira__jira_add_comment", %{"key" => "TRI-1"}, context) == {:deny, @outbox}
      assert tool("mcp__slack__slack_search_messages", %{"q" => "poller"}, context) == :allow
      assert tool("mcp__jira__jira_get_issue", %{"key" => "TRI-1"}, context) == :allow
    end

    @tag spec: "ontic.runtime.floor.mcpd_writes_to_outbox"
    test "the installed mount policies honor read hints, domain and mcpd approvals" do
      tools = Policy.snapshot(@manifest)

      corpus = [
        {"datadog", "search_logs", :allow},
        {"sql-mcp", "pg_connect", :allow},
        {"sql-mcp", "pg_submit_write", :allow},
        {"shell-mcp", "set_session_id", :allow},
        {"shell-mcp", "eval", :allow},
        {"jira", "jira_create_meta", :allow},
        {"mcpd-questions", "ask", {:deny, @outbox}},
        {"mcpd-selftest", "hold_release", :allow},
        {"mcpd-selftest", "gated_echo", :allow},
        {"mcpwtr-cedar", "describe_config", :allow},
        {"mcpwtr-maple", "list_backends", :allow},
        {"relay", "ask", {:deny, "relay is reserved for Ontic hold relays."}},
        {"rival-mcp", "list_models", :allow},
        {"rival-mcp-openai", "list_models", :allow},
        {"sentry", "list_projects", :allow},
        {"slack", "slack_mark_read", :allow}
      ]

      mounts = Map.keys(tools)
      assert Enum.sort(mounts) == Enum.sort(Enum.uniq(Enum.map(corpus, &elem(&1, 0))))

      context = worker(mounts: mounts, domain: :work, mcpd_tools: tools)

      for {server, name, verdict} <- corpus do
        assert tool("mcp__#{server}__#{name}", %{}, context) == verdict, "#{server}.#{name}"
      end

      assert tool("mcp__slack__slack_usergroups_me", %{"action" => "list"}, context) == :allow

      assert tool("mcp__slack__slack_usergroups_me", %{"action" => "join"}, context) ==
               {:deny, @outbox}

      assert tool("mcp__slack__slack_reaction_add", %{}, context) == :allow
      assert tool("mcp__slack__slack_reaction_remove", %{}, context) == :allow

      for server <- ~w(rival-mcp rival-mcp-openai) do
        call = "mcp__#{server}__chat"
        assert tool(call, %{}, context) == :allow
        assert tool(call, %{}, %{context | domain: :personal}) == :allow

        assert tool("mcp__#{server}__unlisted", %{}, %{context | domain: :personal}) ==
                 {:hold, :remote_delete}
      end

      for server <- ~w(mcpwtr-cedar mcpwtr-maple) do
        call = "mcp__#{server}__tidewave_execute_sql_query"

        assert tool(call, %{"params" => [%{"query" => "DROP TABLE example"}]}, context) ==
                 {:hold, :sql_delete}

        assert tool(call, %{"query" => "SELECT 1"}, context) == {:hold, :remote_delete}
      end

      assert tool("mcp__mcpwtr-cedar__eval", %{}, context) == {:hold, :remote_delete}

      for server <- ~w(interactive-terminal cua-driver) do
        assert tool("mcp__#{server}__execute", %{}, context) ==
                 {:deny, "#{server} is not mounted for this agent."}
      end
    end

    @tag spec: "ontic.runtime.floor.mcp_set_proof"
    @tag spec: "ontic.runtime.floor.scenario.claude_connector_denied"
    test "a server the definition does not mount is denied by the name the session knows" do
      context = worker(foreign: ["claude.ai Gmail"])

      assert tool("mcp__claude_ai_Gmail__send_message", %{"to" => "zuri@example.com"}, context) ==
               {:deny, "claude.ai Gmail is not mounted for this agent."}

      assert tool("mcp__github__create_issue", %{}, context) ==
               {:deny, "github is not mounted for this agent."}

      assert tool("mcp__slack__slack_search_messages", %{}, context) == :allow
    end
  end

  describe "purity" do
    @tag spec: "ontic.runtime.floor.classify_pure"
    @tag spec: "ontic.runtime.floor.scenario.classify_is_pure"
    test "500 calls classify the same twice, with no query and no Repo checkout" do
      parent = self()
      handler = "classify-pure-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:ontic, :repo, :query],
        fn _, _, _, _ -> if self() == parent, do: send(parent, :query) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      context = worker()

      templates = [
        &"rm -rf #{&1}",
        &"git push origin :#{Path.basename(&1)}",
        &"find #{&1} -delete",
        &"bash -c 'ls #{&1}'",
        &"psql -d #{Path.basename(&1)} -c 'DELETE FROM t'",
        &"curl -X POST https://hooks.slack.com/#{Path.basename(&1)}",
        &"python3 -c 'print(\"#{&1}\")'",
        &"git branch -D #{Path.basename(&1)}",
        &"cat #{&1} | xargs rm",
        &"mix test #{&1}"
      ]

      places = [
        @w,
        "#{@w}/_build",
        "/Users/example/dev/home/other",
        "../x",
        "/tmp/claude-501/s/abc/y",
        @tmpdir
      ]

      calls =
        for n <- 1..500 do
          template = Enum.at(templates, rem(n, length(templates)))
          place = Enum.at(places, rem(div(n, length(templates)), length(places))) <> "/#{n}"
          Normalize.call(%{tool: "Bash", command: template.(place), cwd: @w}, context)
        end

      for call <- calls do
        assert Gate.classify(call, context) == Gate.classify(call, context)
      end

      refute_received :query
    end
  end

  describe "inside?/2 and the digest" do
    @tag spec: "ontic.runtime.floor.one_time_allowance"
    test "the digest stays stable under whitespace and changes with the command, paths or cwd" do
      context = worker()
      digest = &Call.digest(Normalize.call(%{tool: "Bash", command: &1, cwd: &2}, context))

      base = digest.("rm -rf /Users/example/dev/home/other/tmp", @w)
      assert digest.("rm  -rf   /Users/example/dev/home/other/tmp", @w) == base
      assert digest.("  rm -rf\t/Users/example/dev/home/other/tmp  ", @w) == base
      refute digest.("rm -rf /Users/example/dev/home/other/tmp2", @w) == base
      refute digest.("rm -r /Users/example/dev/home/other/tmp", @w) == base
      refute digest.("rm -rf ../tmp", @w) == digest.("rm -rf ../tmp", @repo)
      refute digest.("rm 'a b'", @w) == digest.("rm a b", @w)

      assert {:ok, [%{words: [%{text: "echo"}, %{text: "hi"}]}]} =
               Ontic.Runtime.Gate.Shell.parse("echo hi")
    end
  end
end
