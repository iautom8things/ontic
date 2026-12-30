defmodule Ontic.PrWatcher.OpenedTest do
  # A chat's, a thread's or a helper's own gh pr create makes a PR watch
  # (ontic.workers.pr_watch_opened).
  use Ontic.RuntimeCase, async: true

  @moduletag :workers

  import ExUnit.CaptureLog
  import Ontic.ToolsHelpers, only: [ctx: 1, put_env: 2, session!: 2]

  alias Ontic.{Agents, PrWatcher, Repo, Threads, Tools}
  alias Ontic.Harness.Claude
  alias Ontic.PrWatcher.{Opened, Watch}
  alias Ontic.Runtime.Launch
  alias Ontic.Workers.Track

  @slug "northwind/work"
  @url "https://github.com/Northwind/work/pull/43"

  defp call(output \\ @url, command \\ "git push && gh pr create --fill"),
    do: %{name: "Bash", input: %{"command" => command}, output: output}

  defp thread!(project) do
    {:ok, thread} = Threads.create(project, %{title: "Shelves"}, by: :owner)
    thread
  end

  defp watches, do: Repo.all(from w in Watch, order_by: w.inserted_at)

  # The one watch, once the task beside the session has made it.
  defp watched! do
    assert eventually(fn -> watches() != [] end)
    assert [watch] = watches()
    watch
  end

  @tag spec: "ontic.workers.pr_watch_opened"
  test "a chat that runs gh pr create in its shell gets one watch on the new pull request", %{
    seeded: s,
    fake: fake
  } do
    id = start!(s.pm)

    replay = fn name, output ->
      path = Path.join(Path.dirname(fake.log), name <> ".jsonl")

      events = [
        %{
          event: "tool_started",
          call_id: name,
          name: "Bash",
          summary: "git push",
          input: %{command: "git push && gh pr create --fill"}
        },
        %{event: "tool_updated", call_id: name, status: "completed", summary: "", output: output}
      ]

      File.write!(path, Enum.map_join(events, "\n", &Jason.encode!/1))
      say!(id, name, "!replay " <> path)
      await_event(id, {:tool_updated, %{call_id: ^name}})
      await_status(id, :idle)
    end

    replay.("first", "branch pushed\n#{@url}\n")
    pm = s.pm.id
    assert %{repo_slug: @slug, pr_number: 43, status: :active} = watch = watched!()
    assert {watch.target_kind, watch.target_ref} == {:agent, pm}
    assert watch.wake_on == Watch.default_wake_on()
  end

  # Claude answers a script's REPL call before its commands ran, and reports each command
  # as a call of its own once their output is there.
  @tag spec: "ontic.workers.pr_watch_opened"
  test "gh pr create inside a REPL script counts, though its address comes in a later result", %{
    seeded: s
  } do
    use_of = fn id, name, input ->
      %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}
    end

    said = fn id, block ->
      %{
        "type" => "assistant",
        "parent_tool_use_id" => nil,
        "message" => %{"id" => id, "role" => "assistant", "content" => [block]}
      }
    end

    result = fn id, text ->
      block = %{"type" => "tool_result", "tool_use_id" => id, "content" => text}

      %{
        "type" => "user",
        "parent_tool_use_id" => nil,
        "message" => %{"role" => "user", "content" => [block]}
      }
    end

    script = %{"code" => "self.log(await $`gh pr create --fill`.text())"}

    lines = [
      said.("msg_1", use_of.("toolu_1", "REPL", script)),
      result.("toolu_1", "(dispatched #1)"),
      said.("msg_1", use_of.("toolu_2", "Poll", %{})),
      result.("toolu_2", "<event kind=\"repl-eval\"><log>#{@url}</log></event>"),
      said.("msg_2", use_of.("toolu_cc_1", "Bash", %{"command" => "gh pr create --fill"})),
      result.("toolu_cc_1", @url)
    ]

    {_writes, state} =
      Claude.handshake(%Launch{
        session_id: Ecto.UUID.generate(),
        harness: :claude,
        executable: "/shims/claude",
        argv: [],
        env: [],
        cwd: "/tmp/ontic-work",
        profile: "personal",
        profile_home: "/tmp/claude-personal",
        permission: :run_free,
        mcpd_mounts: []
      })

    {events, _state} =
      Enum.flat_map_reduce(lines, state, fn line, state ->
        {events, _replies, state} = Claude.handle_line(Jason.encode!(line), state)
        {events, state}
      end)

    session = session!(s.pm, %{thread_id: thread!(s.triage).id})
    started = for {:tool_started, call} <- events, into: %{}, do: {call.call_id, call}

    for {:tool_updated, %{call_id: id, output: output}} <- events, call = started[id] do
      assert :ok = Opened.note(session, Map.put(call, :output, output))
    end

    assert %{pr_number: 43, target_kind: :thread, target_ref: ref} = watched!()
    assert ref == session.thread_id
  end

  @tag spec: "ontic.workers.pr_watch_opened"
  test "a helper's pull request, and one of its own helper, is watched for the thread that asked",
       %{seeded: s} do
    parent = session!(s.pm, %{thread_id: thread!(s.triage).id})
    helper = Agents.get("helper")
    asked = session!(helper, %{kind: :helper, parent_session_id: parent.id})
    deeper = session!(helper, %{kind: :helper, parent_session_id: asked.id})

    assert :ok = Opened.note(deeper, call())
    assert %{target_kind: :thread, target_ref: ref} = watched!()
    assert ref == parent.thread_id
  end

  @tag spec: "ontic.workers.pr_watch_opened"
  test "a watch the agent made or stopped stays as it left it", %{seeded: s} do
    session = session!(s.pm, %{thread_id: thread!(s.triage).id})
    target = {:thread, session.thread_id}
    args = %{"repo" => @slug, "number" => 43, "wake_on" => ["approved"]}

    assert {:ok, _} = Tools.call(ctx(session), "pr.watch", args)
    assert {:ok, kept} = PrWatcher.watch_opened(target, @slug, 43)
    assert {[kept.id], ["approved"]} == {Enum.map(watches(), & &1.id), kept.wake_on}

    assert {:ok, _} = Tools.call(ctx(session), "pr.unwatch", %{"number" => 43})
    assert {:ok, _} = PrWatcher.watch_opened(target, @slug, 43)
    assert [%{status: :stopped}] = watches()
  end

  @tag spec: "ontic.workers.pr_watch_opened"
  test "with no GitHub account for the repo there is no watch, and one line in the log", %{
    seeded: s
  } do
    put_env(:github_accounts, %{})
    session = session!(s.pm, %{thread_id: thread!(s.triage).id})

    log =
      capture_log(fn ->
        before = Task.Supervisor.children(Ontic.Ops.Health.Tasks)
        assert :ok = Opened.note(session, call())

        for task <- Task.Supervisor.children(Ontic.Ops.Health.Tasks) -- before do
          ref = Process.monitor(task)
          assert_receive {:DOWN, ^ref, :process, ^task, _reason}, 5_000
        end
      end)

    assert log =~ "no PR watch for #{@slug}#43: No GitHub account is set"
    assert watches() == []
  end

  @tag spec: "ontic.workers.pr_watch_opened"
  test "only a pull request that was really created counts" do
    made = [{"northwind/work", 43}]
    hint = "hint: gh event listen --resource #{@url} --event review"
    next = "https://github.com/northwind/work/pull/44"

    for {command, output, opened} <- [
          {"gh pr create --fill", @url, made},
          {"cd /w && GH_PAGER= gh pr create -t 'a; b' 2>&1 | tail -3", "#{@url}\n#{hint}", made},
          {"git push && \\\ngh pr create \\\n  --fill", @url <> "\r\n", made},
          {"url=$(gh pr create --fill); echo $url", @url, made},
          {"gh pr create --fill >/dev/null; gh pr view --json url", ~s({"url":"#{@url}"}), made},
          {"gh pr create -b \"$(cat <<'E'\nSee gh pr list\nE\n)\"", @url, made},
          {"env -i bash -lc 'git push; gh pr create -t \"a\" | tail -1'", @url, made},
          {"gh pr create -H a; gh pr create -H b", "#{@url}\n#{next}",
           made ++ [{"northwind/work", 44}]},
          # Mentions, listings and quoted text.
          {"gh pr view 43", @url, []},
          {"gh pr list --json url -q '.[].url'", @url, []},
          {"echo 'gh pr create --fill' && cat notes", @url, []},
          {"cat <<E\ngh pr create --fill\nE", @url, []},
          {"rg 'x && gh pr create' docs", @url, []},
          {"echo \"bash -c 'gh pr create'\"", @url, []},
          # GitHub made none, or it is not clear which.
          {"gh pr create --fill", "", []},
          {"gh pr create --fill; true",
           ~s(a pull request for branch "x" into branch "main" already exists:\n#{@url}), []},
          {"gh pr create --fill; gh pr list --json url -q '.[].url'",
           "#{@url}\nhttps://github.com/northwind/work/pull/42", []}
        ] do
      assert {command, Track.opened(command, output)} == {command, opened}
    end
  end
end
