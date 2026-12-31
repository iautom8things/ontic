Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.PrWatcher.OpenedTest do
  # A chat's, a thread's or a helper's own gh pr create makes a PR watch
  # (ontic.workers.pr_watch_opened), and so does a worker's whose output lost
  # the address (ontic.workers.pr_watch).
  use Ontic.RuntimeCase, async: true

  @moduletag :workers

  import ExUnit.CaptureLog
  import Ontic.ToolsHelpers, only: [ctx: 1, put_env: 2, session!: 2]
  import Ontic.WorkersHelpers, only: [insert_worker!: 1, worker_session!: 1]

  alias Ontic.{Agents, PrWatcher, Repo, Threads, Tools, Workers}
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

  # Notes `call` and gives the log, once the tasks beside the session ended.
  defp noted(session, call) do
    capture_log(fn ->
      before = Task.Supervisor.children(Ontic.Ops.Health.Tasks)
      assert :ok = Opened.note(session, call)

      for task <- Task.Supervisor.children(Ontic.Ops.Health.Tasks) -- before do
        ref = Process.monitor(task)
        assert_receive {:DOWN, ^ref, :process, ^task, _reason}, 5_000
      end
    end)
  end

  # GitHub answers with these open pull requests, or not at all.
  defp github!(answer) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:graphql, Jason.decode!(body)["variables"]})

      if answer == :down do
        Plug.Conn.send_resp(conn, 502, "")
      else
        nodes = for number <- answer, do: %{number: number}
        Req.Test.json(conn, %{data: %{repository: %{pullRequests: %{nodes: nodes}}}})
      end
    end)
  end

  defp checkout!(branch) do
    dir = Ontic.TestTmp.dir!("opened")
    {_, 0} = System.cmd("git", ["init", "-q", "-b", branch, dir])
    origin = "git@github.com:Northwind/work.git"
    {_, 0} = System.cmd("git", ["-C", dir, "remote", "add", "origin", origin])
    dir
  end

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
      noted(session, call())

    assert log =~ "#{@slug}#43: No GitHub account is set"
    assert watches() == []
  end

  @hint "  - See `gh event listen --help` for other event types."

  @tag spec: "ontic.workers.pr_watch_opened"
  test "an output that lost the address: GitHub names the branch's open pull request, once", %{
    seeded: s
  } do
    github!([43])
    session = session!(s.pm, %{thread_id: thread!(s.triage).id})
    folder = checkout!("feat/shelves")

    noted(session, call(@hint, "cd #{folder} && gh pr create --fill 2>&1 | tail -1"))
    assert [%{repo_slug: @slug, pr_number: 43, target_kind: :thread} = watch] = watches()
    assert watch.target_ref == session.thread_id
    assert_received {:graphql, %{"owner" => "northwind", "name" => "work"} = asked}
    assert asked["branch"] == "feat/shelves"

    # The same branch again: no second watch, and one the agent stopped stays so.
    assert {:ok, _} = Tools.call(ctx(session), "pr.unwatch", %{"number" => 43})
    noted(session, call(@hint, "gh pr create -R Northwind/work --head feat/shelves | tail -1"))
    assert_received {:graphql, %{"branch" => "feat/shelves"}}
    assert [%{status: :stopped}] = watches()
    refute_received {:graphql, _}
  end

  @tag spec: "ontic.workers.pr_watch_opened"
  test "no sure answer makes no watch, and one line that says why without the output", %{
    seeded: s
  } do
    session = session!(s.pm, %{thread_id: thread!(s.triage).id})
    named = "gh pr create -R #{@slug} -H feat/shelves | tail -1"

    for {answer, asked, command, why} <- [
          {[], 1, named, "no open pull request"},
          {[43, 44], 1, named, "several open"},
          {:down, 1, named, "GitHub did not say"},
          {[43], 0, "gh pr create -H feat/shelves | tail -1", "its repo is not sure"},
          {[43], 0, "gh pr create -R #{@slug} | tail -1", "its branch is not sure"},
          {[43], 0, "cd /gone && gh pr create | tail -1", "its repo is not sure"}
        ] do
      github!(answer)
      log = noted(session, call("private words", command))

      assert log =~ why
      assert length(String.split(log, "no PR watch")) == 2
      refute log =~ "private words"
      for _ <- List.duplicate(1, asked), do: assert_received({:graphql, _})
      refute_received {:graphql, _}
    end

    assert watches() == []
  end

  @tag spec: "ontic.workers.pr_watch_opened"
  test "with more than one remote the repo is the one gh takes", %{seeded: s} do
    session = session!(s.pm, %{thread_id: thread!(s.triage).id})
    folder = checkout!("feat/shelves")
    git = &({_, 0} = System.cmd("git", ["-C", folder | &1]))
    git.(~w(remote add backup /srv/git/work.git))
    git.(~w(remote add aside git@github.com:Northwind/harbor.git))

    asked = fn ->
      github!([])
      noted(session, call(@hint, "cd #{folder} && gh pr create --fill | tail -1"))
      assert_received {:graphql, %{"owner" => "northwind", "name" => name}}
      name
    end

    assert asked.() == "work"
    git.(~w(remote add upstream git@github.com:Northwind/pine.git))
    assert asked.() == "pine"
    git.(~w(config remote.aside.gh-resolved base))
    assert asked.() == "harbor"
    git.(~w(config remote.aside.gh-resolved northwind/ridge))
    assert asked.() == "ridge"
  end

  # A worker on its own branch, with its session.
  defp worker!(ref, attrs \\ %{}) do
    session = worker_session!(ref)
    worktree = checkout!(ref)

    insert_worker!(
      Map.merge(
        %{
          ticket_ref: ref,
          repo: worktree,
          worktree: worktree,
          domain: :work,
          status: :started,
          session_id: session.id,
          stage: :pr_open
        },
        attrs
      )
    )

    session
  end

  @tag spec: "ontic.workers.pr_watch"
  test "a worker whose output lost the address gets its number and its watch, and one more PR after a merge" do
    github!([43])
    session = worker!("bw-shelves")

    noted(session, call(@hint, "git push && gh pr create --fill 2>&1 | tail -2"))
    assert_received {:graphql, %{"branch" => "bw-shelves", "name" => "work"}}
    refute_received {:graphql, _}
    assert %{stage: :pr_open, pr_number: 43} = Workers.get("bw-shelves")
    assert [%{repo_slug: @slug, pr_number: 43, target_kind: :worker} = watch] = watches()
    assert watch.target_ref == "bw-shelves"

    merged = worker!("bw-second", %{stage: :merged, pr_number: 40, merged_at: DateTime.utc_now()})
    noted(merged, call(@hint, "gh pr create --fill | tail -2"))
    assert %{stage: :pr_open, pr_number: 43, merged_at: nil} = Workers.get("bw-second")
  end

  @tag spec: "ontic.workers.pr_watch"
  test "a worker's lost address changes nothing on its row without one sure answer of its own repo" do
    session = worker!("bw-shelves")
    row = fn -> Map.take(Workers.get("bw-shelves"), [:stage, :pr_number]) end
    before = row.()

    for {answer, command, why} <- [
          {[], "gh pr create | tail -2", "no open pull request"},
          {[43, 44], "gh pr create | tail -2", "several open"},
          {:down, "gh pr create | tail -2", "GitHub did not say"},
          {[43], "gh pr create | tail -2; git switch main", "its branch is not sure"},
          {[43], "cd /gone && gh pr create | tail -2", "its repo is not sure"}
        ] do
      github!(answer)
      log = noted(session, call("private words", command))
      assert log =~ why
      refute log =~ "private words"
      assert row.() == before
    end

    assert watches() == []

    # One it opened in another repo gets its watch, and the row stays about its own.
    github!([7])
    noted(session, call(@hint, "gh pr create -R northwind/tools -H fix/door | tail -2"))
    assert [%{repo_slug: "northwind/tools", pr_number: 7}] = watches()
    assert row.() == before

    # An output that names it is for the track alone.
    noted(session, call())
    assert length(watches()) == 1
  end

  @tag spec: "ontic.workers.pr_watch_opened"
  test "a create says its repo, its branch and its folder, or that they are not sure" do
    look = fn repo, branch, folder ->
      {:look, [%{repo: repo, branch: branch, folder: folder}]}
    end

    for {command, answer} <- [
          {"cd /w && gh pr create --fill", look.(nil, nil, "/w")},
          {"cd /w; cd 'a b'; gh pr create --title \"-H x -w\"", look.(nil, nil, "/w/a b")},
          {"cd /w && bash -lc 'cd sub; gh pr create'", look.(nil, nil, "/w/sub")},
          {"cd /w; bash -c 'mix test'; gh pr create", look.(nil, nil, "/w")},
          {"gh pr create --head='b/1' --repo=https://github.com/Northwind/work",
           look.(@slug, "b/1", :unsure)},
          {"cd $DIR && gh pr create -H $(git branch --show-current)",
           look.(nil, :unsure, :unsure)},
          {"cd /w; gh pr create -H someone:b", look.(nil, :unsure, "/w")},
          {"cd /w; (cd sub && make); gh pr create", look.(nil, nil, :unsure)},
          {"cd /w; gh pr create; git switch main", look.(nil, :unsure, "/w")},
          {"cd /w; gh pr create --web", nil},
          {"gh pr list", nil}
        ] do
      assert {command, Track.unnamed(command, "")} == {command, answer}
    end

    assert {:none, _} = Track.unnamed("gh pr create", "pull request create failed: no")
    assert Track.unnamed("gh pr create", @url) == nil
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
