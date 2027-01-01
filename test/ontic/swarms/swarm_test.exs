Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Swarms.SwarmTest do
  # A swarm with real workers on the fake harness (ontic.swarms).
  # async: false -- drives the global Workers.Server singleton
  use Ontic.RuntimeCase, async: false
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :workers

  import Ecto.Query, only: [from: 2]
  import Ontic.WorkersHelpers

  alias Ontic.{Attachments, FakeHarness, Ledger, Repo, Runtime, Swarms, ToolsHelpers, Workers}
  alias Ontic.Holds.Hold
  alias Ontic.Jobs.{SwarmQuiet, SwarmWake}
  alias Ontic.Pending.Item
  alias Ontic.Sessions.Session
  alias Ontic.Swarms.{Mention, Post, Swarm, Wakes}
  alias Ontic.Watches.Deliver
  alias Ontic.Worktrees.Diff

  @members [
    %{handle: "api", ticket_ref: "bw-9k1"},
    %{handle: "ui", ticket_ref: "bw-7q2", role: :reviewer}
  ]

  setup %{seeded: s} do
    t = boards!(%{"triage" => [project: "triage", tickets: ~w(bw-9k1 bw-7q2 bw-3m8)]})
    %{session: pm} = caller!(s.pm)
    # Its conversation has no program here, so a wake starts one.
    pm = pm |> Ecto.Changeset.change(status: :ended, end_reason: :finished) |> Repo.update!()
    {:ok, pm: caller(pm), t: t}
  end

  defp caller(%Session{} = session) do
    ctx = ToolsHelpers.ctx(session)

    %{
      actor: ctx.actor,
      agent_id: ctx.agent.id,
      session_id: session.id,
      project: session.project_id && Repo.get(Ontic.Projects.Project, session.project_id)
    }
  end

  defp caller(ref), do: caller(Repo.get!(Session, worker!(ref).session_id))

  defp swarm!(pm, members \\ @members) do
    {:ok, %{swarm: id, members: answers}} =
      Swarms.start(pm, %{goal: "Ship the importer", members: members})

    for %{session_id: session} when is_binary(session) <- answers, do: follow_idle!(session)
    id
  end

  defp waiting_jobs, do: all_enqueued(worker: SwarmWake)

  # What the queue does with the wakes that wait.
  defp wake! do
    for job <- waiting_jobs() do
      answer = Wakes.deliver(job.args["mention_id"])
      Repo.delete!(job)
      answer
    end
  end

  defp read(log, ref) do
    id = worker!(ref).session_id
    for p <- FakeHarness.prompts(log), p["session"] == id, do: p["text"]
  end

  defp idle!(ref) do
    id = worker!(ref).session_id
    assert eventually(fn -> Repo.get!(Session, id).status == :idle end)
  end

  defp states(swarm) do
    Repo.all(
      from t in Mention,
        join: p in Post,
        on: p.id == t.post_id,
        where: p.swarm_id == ^swarm,
        order_by: [asc: p.n],
        select: {p.n, t.state}
    )
  end

  @tag spec: "ontic.swarms.members"
  test "members start as workers that know their handle, the others and the goal", %{
    pm: pm,
    log: log
  } do
    {:ok, %{swarm: id, members: [api, ui]}} =
      Swarms.start(pm, %{goal: "Ship the importer", members: @members})

    assert %{handle: "api", ref: "bw-9k1", session_id: session} = api
    follow_idle!(session)
    follow_idle!(ui.session_id)

    assert [first] = read(log, "bw-9k1")
    assert first =~ "You are @api in a swarm"
    assert first =~ "Beside you work @ui (reviews)."
    assert first =~ "The goal of the swarm: Ship the importer"
    assert hd(read(log, "bw-7q2")) =~ "change no file"
    refute worker!("bw-9k1").notify_starter
    assert Swarms.handles(["bw-9k1", "bw-7q2"]) == %{"bw-9k1" => "api", "bw-7q2" => "ui"}

    assert {:error, "You run a swarm already" <> _} = Swarms.start(pm, %{goal: "Another"})

    assert {:error, "@api is in the swarm already" <> _} =
             Swarms.add(pm, nil, [%{handle: "api", ticket_ref: "bw-3m8"}])

    assert {:ok, %{swarm: ^id, members: [%{handle: "two", error: "bw-9k1 has a worker" <> _}]}} =
             Swarms.add(pm, nil, [%{handle: "two", ticket_ref: "bw-9k1"}])

    assert length(Swarms.members(id)) == 3
  end

  @tag spec: "ontic.swarms.members"
  test "a bad member refuses the whole start, and work of the other domain never joins", %{pm: pm} do
    bad = [
      %{handle: "Api", ticket_ref: "bw-9k1"},
      %{handle: "coordinator", ticket_ref: "bw-9k1"},
      %{handle: "api"},
      %{handle: "api", ticket_ref: "bw-none"}
    ]

    for member <- bad do
      assert {:error, "@" <> _} = Swarms.start(pm, %{goal: "Ship", members: [member]})
    end

    assert {:error, why} = Swarms.Roster.check(pm, :personal, [hd(@members)])
    assert why =~ "A swarm has one domain."
    assert Repo.aggregate(Swarm, :count) == 0
    assert Workers.get("bw-9k1") == nil
  end

  @tag :capture_log
  @tag spec: "ontic.swarms.members"
  test "a member whose worktree takes long sends no worker notice, and its failure is on the board",
       %{pm: pm, t: t} do
    workers_supervisor!()
    env = Ontic.Env.get(Workers, [])
    ToolsHelpers.put_env(Workers, Keyword.put(env, :sync_start_wait_ms, 40))
    go = slow_git!(t, "api")

    {:ok, %{swarm: id, members: [%{status: "starting"}]}} =
      Swarms.start(pm, %{goal: "Ship the importer", members: [hd(@members)]})

    File.touch!(go)
    assert eventually(fn -> worker!("bw-9k1").session_id != nil end)
    idle!("bw-9k1")
    refute worker!("bw-9k1").notify_starter

    go = slow_git!(t, "ui", [{"FAKE_GIT_EXIT", "128"}, {"FAKE_GIT_SAYS", "fatal: no space"}])
    {:ok, _} = Swarms.add(pm, nil, [List.last(@members)])
    File.touch!(go)
    assert eventually(fn -> worker!("bw-7q2").status == :failed end)
    refute worker!("bw-7q2").notify_starter

    assert eventually(fn -> Wakes.look(id) == :quiet end)
    assert [%{from: :ontic, text: text}] = Swarms.posts(id)
    assert text =~ "@ui did not start or broke off."
  end

  # Git waits for the file this answers.
  defp slow_git!(t, name, more \\ []) do
    go = Path.join(t.root, "#{name}-go")
    ready = Path.join(t.root, "#{name}-ready")
    fake_env!([{"FAKE_GIT_READY_FILE", ready}, {"FAKE_GIT_WAIT_FILE", go} | more])
    go
  end

  @tag spec: "ontic.swarms.post"
  test "a post that breaks a rule is not written", %{pm: pm, seeded: s} do
    id = swarm!(pm)
    api = caller("bw-9k1")

    for {who, text, handles, why} <- [
          {pm, "Hi", ["doc"], "The swarm has no @doc"},
          {api, "Hi", ["api"], "You named yourself"},
          {api, "Hi", ["ui", "coordinator", "a", "b"], "The swarm has no @a, @b"},
          {api, String.duplicate("a", 8_001), [], "The post has 8001 characters"},
          {api, "  ", [], "The post is empty."},
          {caller(ToolsHelpers.session!(s.chief)), "Hi", [], "You are in no running swarm"}
        ] do
      assert {:error, said} = Swarms.post(who, nil, text, handles)
      assert said =~ why
    end

    outsider = caller(ToolsHelpers.session!(s.chief))
    assert {:error, "You are in no such swarm."} = Swarms.post(outsider, id, "Hi")
    assert Swarms.posts(id) == []
    assert waiting_jobs() == []
  end

  @tag spec: "ontic.swarms.post"
  test "a secret is taken out, also when the scanner gives no verdict", %{pm: pm} do
    id = swarm!(pm)
    put_env(Ontic.Secrets, impl: Ontic.UnfinishedSecrets)
    key = "AKIA" <> "IOSFODNN7EXAMPLQ"
    assert {:ok, %{note: note}} = Swarms.post(pm, nil, "The key is #{key}", ["api"])
    assert note =~ "A secret was taken out"
    assert [%{text: text}] = Swarms.posts(id)
    refute text =~ key
    assert {:ok, %{note: nil}} = Swarms.post(pm, nil, "No key here", ["api"])
  end

  @tag spec: "ontic.swarms.wakes"
  test "a crash between the post and the wake loses nothing and doubles nothing", %{
    pm: pm,
    log: log
  } do
    id = swarm!(pm)
    assert {:ok, %{post: 1, woke: ["api"]}} = Swarms.post(pm, nil, "Use `@doc` there", ["@api"])
    # Written again by a turn that was cut, it is the same post.
    assert {:ok, %{post: 1, woke: ["api"]}} = Swarms.post(pm, nil, "Use `@doc` there", ["api"])
    assert length(read(log, "bw-9k1")) == 1

    # The program is gone after the post. What is left is the row and its job.
    assert [%{args: %{"mention_id" => mention}}] = waiting_jobs()
    assert :ok = Wakes.deliver(mention)
    assert eventually(fn -> length(read(log, "bw-9k1")) == 2 end)

    # The job dies after the message went out and before it said so.
    Repo.update_all(Mention, set: [state: :waiting])
    assert :ok = Wakes.deliver(mention)
    idle!("bw-9k1")

    assert [_brief, text] = read(log, "bw-9k1")
    assert text =~ "@coordinator wrote post #1 on the swarm's board, for you:"
    assert text =~ "[Ontic: Swarm board. Not from"
    assert length(read(log, "bw-7q2")) == 1
    assert states(id) == [{1, :woken}]
  end

  @tag spec: "ontic.swarms.wakes"
  test "a post without a name wakes the coordinator, and further ones join that wake", %{pm: pm} do
    id = swarm!(pm)
    api = caller("bw-9k1")
    ui = caller("bw-7q2")

    assert {:ok, %{woke: [], note: nil}} = Swarms.post(pm, nil, "The plan is on the board.")
    assert {:ok, %{woke: ["coordinator"]}} = Swarms.post(api, nil, "The table is there.")
    assert {:ok, %{woke: ["coordinator"]}} = Swarms.post(ui, nil, "I read it.")
    assert [_one] = waiting_jobs()

    # It counts in the rounds like a mention.
    assert [%Mention{named: false, depth: 1}] = Repo.all(Mention)
    assert [%{to: []}, %{to: []}, %{to: []}] = Swarms.posts(id)

    assert [:ok] = wake!()
    assert %Session{} = lead = Deliver.newest({:agent, pm.agent_id})
    follow_idle!(lead.id)

    # Read, so the next one wakes again.
    assert {:ok, %{woke: ["coordinator"]}} = Swarms.post(api, nil, "Done.")
    assert [_next] = waiting_jobs()
  end

  @tag spec: "ontic.swarms.rounds"
  test "two members who answer each other stop after 6 rounds, and the coordinator hears it once",
       %{pm: pm} do
    id = swarm!(pm)

    # Until a post wakes nobody. Each answer comes from the turn its wake started.
    answer = fn turn ->
      Stream.cycle([{"bw-9k1", "ui"}, {"bw-7q2", "api"}])
      |> Enum.reduce_while(0, fn {ref, other}, rounds ->
        {:ok, %{woke: woke}} = Swarms.post(caller(ref), nil, "#{turn} #{rounds}", [other])

        if woke == [] do
          {:halt, rounds}
        else
          wake!()
          for ref <- ["bw-9k1", "bw-7q2"], do: idle!(ref)
          {:cont, rounds + 1}
        end
      end)
    end

    {:ok, _} = Swarms.post(pm, nil, "Agree on a name", ["api"])
    wake!()
    idle!("bw-9k1")

    # The coordinator's own mention was the first round.
    assert answer.("first") == 5
    assert %{from: :ontic, text: "Post #7 woke nobody." <> _} = List.last(Swarms.posts(id))
    assert [%{args: %{"mention_id" => mention}}] = waiting_jobs()
    assert Repo.get!(Mention, mention).depth == 0

    # Told once, not for each post.
    {:ok, %{woke: [], note: note}} = Swarms.post(caller("bw-7q2"), nil, "But", ["api"])
    assert note =~ "after 6 rounds"
    assert length(waiting_jobs()) == 1
    refute Repo.exists?(from i in Item, where: like(i.summary, "%6 rounds%"))

    # The coordinator goes on. The second time the owner gets one line.
    wake!()
    lead = Deliver.newest({:agent, pm.agent_id})
    follow_idle!(lead.id)
    {:ok, %{woke: ["api"]}} = Swarms.post(caller(lead), nil, "Once more", ["api"])
    wake!()
    idle!("bw-9k1")
    assert answer.("second") == 5
    assert waiting_jobs() == []
    assert [item] = Repo.all(from i in Item, where: like(i.summary, "%6 rounds%"))
    assert item.summary =~ "Ship the importer"

    # It has nothing to approve, so Home shows it as a note.
    rows = Ontic.Attention.state(fleet: false).notes
    assert %{kind: :note} = Enum.find(rows, &(&1.data[:item] == item))
  end

  @tag spec: "ontic.swarms.wake_job"
  test "a member that waits for a place is woken when it runs", %{pm: pm, log: log} do
    cap!(0)

    {:ok, %{members: [%{session_id: nil}]}} =
      Swarms.start(pm, %{goal: "Ship", members: [hd(@members)]})

    {:ok, %{woke: ["api"]}} = Swarms.post(pm, nil, "Begin with the table", ["api"])
    [%{args: %{"mention_id" => mention}}] = waiting_jobs()
    assert {:snooze, _} = Wakes.deliver(mention)

    cap!(4)
    Workers.promote()
    assert eventually(fn -> Workers.get("bw-9k1").session_id != nil end)
    idle!("bw-9k1")
    assert eventually(fn -> Wakes.deliver(mention) == :ok end)
    assert eventually(fn -> length(read(log, "bw-9k1")) == 2 end)
    assert [brief, post] = read(log, "bw-9k1")
    assert brief =~ "You are @api" and post =~ "Begin with the table"
  end

  @tag spec: "ontic.swarms.end"
  test "a stop in the middle of a wake leaves nobody running", %{pm: pm, log: log} do
    id = swarm!(pm)
    session = worker!("bw-9k1").session_id
    :ok = Runtime.close(session)
    assert eventually(fn -> Repo.get!(Session, session).status == :ended end)
    {:ok, _} = Swarms.post(pm, nil, "One more thing", ["api"])
    [%{args: %{"mention_id" => mention}}] = waiting_jobs()

    # The stop comes after the wake has checked the swarm, right before it opens the session.
    test = self()

    :telemetry.attach(
      "stop-in-wake",
      [:ontic, :repo, :query],
      fn _event, _measured, %{query: query, source: source}, _config ->
        if self() == test and source == "sessions" and query =~ "updated_at\" DESC" and
             Process.get(:stopped) == nil do
          Process.put(:stopped, true)
          {:ok, %{status: :stopped}} = Swarms.stop(pm, id)
        end
      end,
      nil
    )

    assert :ok = Wakes.deliver(mention)
    :telemetry.detach("stop-in-wake")
    assert Process.get(:stopped)

    assert eventually(fn -> Workers.live_session("bw-9k1") == nil end)
    assert worker!("bw-9k1").stopped_at
    assert length(read(log, "bw-9k1")) == 1
    assert states(id) == [{1, :skipped}]
    assert {:error, "You are in no running swarm" <> _} = Swarms.post(pm, nil, "Hello?", ["api"])
    assert {:error, "This swarm is stopped" <> _} = Swarms.post(pm, id, "Hello?", ["api"])
  end

  @tag spec: "ontic.swarms.end"
  test "finish keeps the workers, takes waiting mail back and names what is open", %{pm: pm} do
    id = swarm!(pm)
    keep_busy!(worker!("bw-7q2").session_id)
    {:ok, _} = Swarms.post(pm, nil, "One more thing", ["api"])

    assert {:error, "Only @coordinator finishes" <> _} =
             Swarms.finish(caller("bw-9k1"), nil, "Done")

    assert {:ok, %{status: :finished, open: open}} = Swarms.finish(pm, nil, "The importer runs.")
    assert Enum.sort(open) == ["api", "ui"]
    assert [:ok] = wake!()
    assert states(id) == [{1, :skipped}]
    assert Workers.live_session("bw-9k1")
    assert %{status: :finished, summary: "The importer runs."} = Swarms.get(id)
    assert {:ok, %{status: :finished, posts: [%{n: 1}]}} = Swarms.read(caller("bw-9k1"), id)
    assert Wakes.look(id) == :quiet
    assert length(Swarms.posts(id)) == 1
  end

  @tag spec: "ontic.swarms.quiet"
  test "the coordinator hears once when nobody works or has mail", %{pm: pm} do
    id = swarm!(pm)
    assert [_one] = all_enqueued(worker: SwarmQuiet)
    {:ok, _} = Swarms.post(pm, nil, "Look at this", ["api"])
    assert Wakes.look(id) == :busy

    wake!()
    idle!("bw-9k1")
    Ontic.Repo.delete_all(from j in Oban.Job, where: j.worker == "Ontic.Jobs.SwarmQuiet")
    assert eventually(fn -> Wakes.look(id) == :quiet end)
    assert [_post, %{from: :ontic, text: "The swarm is quiet" <> _}] = Swarms.posts(id)
    assert [:ok] = wake!()

    # Nothing follows a swarm at rest.
    assert all_enqueued(worker: SwarmQuiet) == []
  end

  @tag spec: "ontic.swarms.quiet"
  test "a member that waits for the owner reads so, and the coordinator hears it once", %{pm: pm} do
    id = swarm!(pm)
    hold = ask!("bw-9k1", 9001)

    state = fn ->
      Enum.find(elem(Swarms.read(pm, nil), 1).members, &(&1.handle == "api")).state
    end

    assert state.() == "waits for the owner"

    assert Wakes.look(id) == :busy

    assert [%{from: :ontic, text: "The swarm stands still: @api waits for " <> _}] =
             Swarms.posts(id)

    assert [:ok] = wake!()

    # The coordinator's own turn does not make it news again.
    assert Wakes.look(id) == :busy
    assert eventually(fn -> Repo.get!(Swarm, id).waits_told and Wakes.look(id) == :busy end)
    assert length(Swarms.posts(id)) == 1

    # Answered, and somebody works. A later question is told again.
    settle!(hold)
    api = Repo.get!(Session, worker!("bw-9k1").session_id)
    api |> Ecto.Changeset.change(status: :running) |> Repo.update!()
    assert Wakes.look(id) == :busy
    api |> Repo.reload!() |> Ecto.Changeset.change(status: :idle) |> Repo.update!()
    ask!("bw-9k1", 9002)
    ask!("bw-7q2", 9003)
    assert eventually(fn -> Wakes.look(id) == :busy and length(Swarms.posts(id)) == 2 end)
    assert List.last(Swarms.posts(id)).text =~ "@api, @ui wait for "
  end

  defp ask!(ref, n) do
    hold = %Hold{
      n: n,
      ref: "h-#{n}",
      kind: :question,
      status: :pending,
      session_id: worker!(ref).session_id
    }

    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "Ask", fn _change -> {:ok, Repo.insert!(hold)} end)

    hold
  end

  defp settle!(hold) do
    {:ok, _} =
      Ledger.transact({:system, :test}, "Answer", fn _change ->
        {:ok, hold |> Ecto.Changeset.change(status: :approved) |> Repo.update!()}
      end)
  end

  @tag spec: "ontic.swarms.end"
  test "stop also ends who still runs in a finished swarm, and keeps its summary", %{pm: pm} do
    id = swarm!(pm)
    {:ok, _} = Swarms.finish(pm, nil, "The importer runs.")
    refute worker!("bw-9k1").stopped_at
    assert {:error, "Only @coordinator stops" <> _} = Swarms.stop(caller("bw-9k1"), id)

    assert {:ok, %{status: :stopped, members: ["api", "ui"]}} = Swarms.stop(pm, nil)
    assert worker!("bw-9k1").stopped_at
    assert %{status: :stopped, summary: "The importer runs."} = Swarms.get(id)
    assert {:error, "This swarm is stopped already."} = Swarms.finish(pm, id, "Again")
  end

  @tag spec: "ontic.swarms.quiet"
  test "a swarm whose workers were all stopped wakes nobody", %{pm: pm} do
    id = swarm!(pm)
    for ref <- ["bw-9k1", "bw-7q2"], do: Workers.stop(Workers.owner(), ref)
    assert Wakes.look(id) == :quiet
    assert Swarms.posts(id) == []

    assert {:ok, %{woke: [], note: "@api was stopped" <> _}} =
             Swarms.post(pm, nil, "Hello?", ["api"])
  end

  @tag spec: "ontic.swarms.read"
  test "the board gives one line for each new post, and the whole text by its number", %{pm: pm} do
    id = swarm!(pm)
    long = "First line\n" <> String.duplicate("word ", 100)
    {:ok, _} = Swarms.post(pm, nil, long, ["api"])
    api = caller("bw-9k1")

    assert {:ok, %{goal: "Ship the importer", posts: [%{n: 1, text: line}], more: 0} = board} =
             Swarms.read(api, nil)

    assert String.length(line) == 200
    assert %{handle: "api", state: :idle} = Enum.find(board.members, &(&1.handle == "api"))
    assert {:ok, %{posts: []}} = Swarms.read(api, nil)
    assert {:ok, %{posts: [%{n: 1}]}} = Swarms.read(api, id, after: 0)
    assert {:ok, %{text: text}} = Swarms.read(api, nil, post: 1)
    assert text == String.trim(long)
    assert {:error, "The board has no post #9."} = Swarms.read(api, nil, post: 9)
  end

  @tag spec: "ontic.swarms.wake_job"
  test "a wake counts as not read only the posts that did not come to its reader", %{
    pm: pm,
    log: log
  } do
    swarm!(pm)
    {:ok, _} = Swarms.post(pm, nil, "The table is there.", ["api"])
    wake!()
    idle!("bw-9k1")
    {:ok, _} = Swarms.post(pm, nil, "Add the index.", ["api"])
    wake!()
    assert eventually(fn -> List.last(read(log, "bw-9k1")) =~ "Add the index." end)
    refute List.last(read(log, "bw-9k1")) =~ "You have not read"
    idle!("bw-9k1")

    {:ok, _} = Swarms.post(pm, nil, "Read the table.", ["ui"])
    {:ok, _} = Swarms.post(pm, nil, "Now the query.", ["api"])
    wake!()
    assert eventually(fn -> List.last(read(log, "bw-9k1")) =~ "Now the query." end)

    assert List.last(read(log, "bw-9k1")) =~
             "You have not read 1 other post: swarm_read shows it."
  end

  @tag spec: "ontic.swarms.post"
  test "the same words after another post, or by the owner, are a new post", %{pm: pm} do
    id = swarm!(pm)
    api = caller("bw-9k1")
    assert {:ok, %{post: 1}} = Swarms.post(api, nil, "Done")
    assert {:ok, %{post: 1}} = Swarms.post(api, nil, "Done")
    assert {:ok, %{post: 2}} = Swarms.post(api, nil, "Done", ["ui"])
    assert {:ok, %{post: 3}} = Swarms.post(api, nil, "Done")
    assert {:ok, %{post: 4}} = Swarms.post(Workers.owner(), id, "Go on")
    assert {:ok, %{post: 5}} = Swarms.post(Workers.owner(), id, "Go on")
  end

  @tag spec: "ontic.swarms.shows"
  test "a post holds the author's own pictures and changed files, and no other", %{
    pm: pm,
    log: log
  } do
    id = swarm!(pm)
    api = caller("bw-9k1")
    png = <<137, "PNG\r\n", 26, 10, 13::32, "IHDR", 40::32, 30::32, 8, 6, 0, 0, 0>>
    scope = &Attachments.scope(Repo.get!(Session, &1.session_id))
    {:ok, %{id: mine}} = Attachments.put(scope.(api), png, "screen.png")
    {:ok, %{id: theirs}} = Attachments.put(scope.(pm), png, "screen.png")

    put_env(Diff,
      impl: Diff.Stub,
      answers: %{
        worker!("bw-9k1").worktree => %{
          branch: [%{path: "lib/a.ex", added: 5, deleted: 1}],
          patches: %{"lib/a.ex" => "@@ -1,1 +1,1 @@\n-old\n+new"}
        }
      }
    )

    for name <- [theirs, "lib/b.ex", "/etc/passwd", mine <> "x"] do
      assert {:error, why} = Swarms.post(api, nil, "Look", ["ui"], shows: ["lib/a.ex", name])
      assert why =~ "#{name} is no picture you have shown and no file your branch changed"
    end

    assert {:error, "A post holds at most 4" <> _} =
             Swarms.post(api, nil, "Look", [], shows: ~w(a b c d e))

    assert {:error, "Only a member" <> _} =
             Swarms.post(Workers.owner(), id, "Look", [], shows: [mine])

    assert Swarms.posts(id) == []

    assert {:ok, %{woke: ["ui"]}} =
             Swarms.post(api, nil, "Look", ["ui"], shows: [mine, "lib/a.ex"])

    assert [%{shows: [image, change]}] = Swarms.posts(id)

    assert %{kind: :image, id: ^mine, mime: "image/png", width: 40, height: 30} = image
    assert %{kind: :change, path: "lib/a.ex", status: :modified, added: 5, deleted: 1} = change

    assert {:ok, %{posts: [%{shows: [%{kind: :image}, %{kind: :change, name: "lib/a.ex"}]}]}} =
             Swarms.read(caller("bw-7q2"), nil)

    wake!()

    assert eventually(fn ->
             List.last(read(log, "bw-7q2")) =~ "With it: picture.png, lib/a.ex."
           end)

    assert {:ok, %{lines: lines}} = Swarms.change_lines(id, "api", "lib/a.ex")
    assert Enum.any?(lines, &match?(%{kind: :add, text: "new"}, &1))
    assert {:error, _sentence} = Swarms.change_lines(id, "api", "/etc/passwd")
    assert {:error, "The branch of @ui" <> _} = Swarms.change_lines(id, "ui", "lib/a.ex")
  end

  @tag spec: "ontic.swarms.post"
  test "the owner posts from the page, and an open page hears of it", %{pm: pm} do
    id = swarm!(pm)
    :ok = Swarms.subscribe(id)
    owner = Workers.owner()
    assert {:ok, %{woke: ["coordinator"]}} = Swarms.post(owner, id, "Keep the old format")
    assert_receive {:swarm_changed, ^id}
    assert [%{from: :owner, to: []}] = Swarms.posts(id)
    assert {:error, "The swarm has no @nobody" <> _} = Swarms.post(owner, id, "Hi", ["nobody"])
  end
end
