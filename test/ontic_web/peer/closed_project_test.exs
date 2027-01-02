defmodule OnticWeb.Peer.ClosedProjectTest do
  # What a machine with a link for work learns of a personal project that nobody shared with it:
  # nothing. Beside it stand a work project and a personal one with the switch on. The routes
  # come from the router, so one that somebody adds later is asked here too.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  # They ask some thousand questions. Each part asks some of them, so none keeps its rows from
  # the other tests for long.
  @parts 1..6
  # A part takes up to 40 s alone on a busy machine, and ran past the usual 60 s on a CI runner.
  @moduletag timeout: 180_000
  @moduletag spec: "ontic.access.req.one_domain_link"

  import Ontic.ToolsHelpers, only: [put_env: 2, session!: 2]

  alias Ontic.{Agents, ClaudeTranscript, FleetStub, Ledger, Projects, Repo, Threads}
  alias Ontic.Flows.Run
  alias Ontic.Holds.Hold
  alias Ontic.PrWatcher.Watch
  alias Ontic.Schedules.Schedule
  alias Ontic.Swarms.{Member, Swarm}
  alias Ontic.Workers.Worker
  alias OnticWeb.AgentRouter

  # They keep the connection open. What they send first is what the pages below answer.
  @streams ["/peer/v1/events", "/peer/v1/operator/threads/:slug/stream"]

  # It tells a machine that names a project that the name is taken here, in words that say no
  # more. One slug stands for one project, so a set-up cannot take it.
  @confirm ["/peer/v1/operator/projects"]

  # The state of the machine itself, which moves by the second.
  @moving ~w(at host_load capacity updates checked_at)

  defmodule Boards do
    # Each board holds one ticket, and what goes wrong names the board.
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(["-C", path, command, id | _]) when command in ["show", "history"] do
      board = Path.basename(path)

      if id == board <> "-7",
        do: {:ok, Jason.encode!(ticket(board))},
        else: {:error, "fatal: no #{id} on #{path}"}
    end

    def run(["-C", path | _]), do: {:error, "fatal: #{path} is locked"}
    def run(_args), do: {:ok, "[]"}

    @impl Ontic.Bw
    def url(_path, _id), do: :bare

    def ticket(board) do
      %{
        "id" => board <> "-7",
        "title" => board <> " work",
        "status" => "open",
        "priority" => 2,
        "type" => "bug",
        "created" => "2026-12-01",
        "updated_at" => "2026-12-07T10:00:00Z"
      }
    end
  end

  setup do
    FleetStub.use_stub!()
    put_env(Ontic.Bw, impl: Boards, boards: [])
    # No test scans the disk for repos, so nothing would come of the wait for a first scan.
    put_env(Ontic.Backfill.SessionDiscovery, catalog_wait_ms: 0)
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", key(scope), scope)
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    allow!(["work"])

    # No other test file has these names. On Postgres one that did would wait for this one to end.
    shared = world!("Fernleigh", :personal)
    {:ok, _} = Projects.update_autonomy(:owner, shared.project, %{"linked_messages" => true})
    {:ok, work: world!("Ashgrove", :work), shared: shared}
  end

  defp key(scope), do: "made-up-#{scope}"

  defp allow!(domains) do
    path = Ontic.Instances.peers_path()

    File.write!(
      path,
      Jason.encode!([%{name: "annex", ssh_target: "me@annex", allowed_domains: domains}])
    )

    File.chmod!(path, 0o600)
  end

  # A project with one of everything, on the work login.
  defp world!(name, domain) do
    slug = String.downcase(name)
    now = DateTime.utc_now()

    {:ok, project} =
      Projects.create(:owner, %{name: name, slug: slug, domain: domain, repo_key: "owner/#{slug}"})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name <> " PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: agent.id})
    board = Path.join(Ontic.TestTmp.dir!("boards"), slug)
    Ontic.TestTmp.board!(board)
    held = Ontic.Env.fetch!(Ontic.Bw)
    put_env(Ontic.Bw, Keyword.update!(held, :boards, &(&1 ++ [{board, domain}])))
    row = %{path: board, slug: slug, name: slug, domain: domain}
    Ontic.Bw.Store.put_for_test(row, [Boards.ticket(slug)])
    thread = thread!(project, name <> " plan")
    settled = project |> thread!(name <> " past") |> put!(settled_at: now)
    said = ClaudeTranscript.said("m-1", "The wombat in #{name}.", DateTime.to_iso8601(now))
    {id, pointer} = ClaudeTranscript.write!([said])

    session =
      session!(agent, %{
        domain: :work,
        harness_session_id: id,
        pointer: pointer,
        thread_id: thread.id
      })

    helper =
      session!(agent, %{
        domain: :work,
        kind: :helper,
        parent_session_id: session.id,
        project_id: nil
      })

    worker =
      insert!(%Worker{
        ticket_ref: slug <> "-7",
        ticket_id: slug <> "-7",
        title: name <> " work",
        project_id: project.id,
        domain: :work,
        board: board,
        repo: board,
        queued_at: now,
        status: :started
      })

    n = System.unique_integer([:positive]) + 900_000

    hold =
      insert!(%Hold{
        n: n,
        ref: Hold.ref(n),
        kind: :tool,
        tool: "Bash",
        target: "rm -rf #{slug}",
        payload: %{"command" => "rm -rf #{slug}"},
        status: :pending,
        agent_id: agent.id,
        session_id: session.id
      })

    # Its repository is one of work, so the row alone says work.
    watch =
      insert!(%Watch{
        repo_slug: "owner/#{slug}",
        pr_number: 7,
        domain: :work,
        target_kind: :thread,
        target_ref: thread.id,
        expires_at: DateTime.add(now, 7, :day)
      })

    flow =
      insert!(%Run{
        project_id: project.id,
        parent_thread_id: thread.id,
        domain: :work,
        title: name <> " flow",
        mode: :parallel,
        status: :running,
        started_at: now
      })

    routine =
      insert!(%Schedule{
        name: name <> " routine",
        prompt: "Look at #{name}.",
        agent_id: agent.id,
        project_id: project.id,
        domain: domain,
        cron: "0 9 * * *"
      })

    swarm =
      insert!(%Swarm{goal: "Ship #{name}", domain: domain, project_id: project.id})

    member =
      insert!(%Member{
        swarm_id: swarm.id,
        handle: slug <> "-api",
        role: :author,
        target_type: :worker,
        target_id: worker.ticket_ref,
        peer: "annex"
      })

    %{
      name: name,
      project: project,
      agent: agent,
      thread: thread,
      settled: settled,
      session: session,
      helper: helper,
      worker: worker,
      hold: hold,
      watch: watch,
      flow: flow,
      routine: routine,
      swarm: swarm,
      member: member
    }
  end

  defp thread!(project, title) do
    login = %{harness: :claude, profile: "work"}
    {:ok, thread} = Threads.create(project, Map.put(login, :title, title), by: :owner)
    put!(thread, login)
  end

  defp insert!(row), do: write!(fn -> Repo.insert!(row) end)
  defp put!(row, fields), do: write!(fn -> Repo.update!(Ecto.Changeset.change(row, fields)) end)

  defp write!(run) do
    {:ok, {_change, row}} =
      Ledger.transact({:system, :test}, "A fixture", fn _change -> {:ok, run.()} end)

    row
  end

  # Every route a linked machine can ask, from the router itself.
  defp routes do
    for %{verb: verb, path: "/peer/v1" <> _ = path} <- Phoenix.Router.routes(AgentRouter),
        path not in @streams,
        do: {verb, path}
  end

  # What names each thing of a world, by the kind of thing.
  defp names(w) do
    %{
      project: w.project.slug,
      repo: w.project.repo_key,
      name: w.name,
      agent: w.agent.slug,
      thread: w.thread.id,
      session: w.session.id,
      helper: w.helper.id,
      worker: w.worker.ticket_ref,
      hold: "hold-" <> w.hold.ref,
      watch: w.watch.id,
      flow: w.flow.id,
      routine: w.routine.id,
      swarm: w.swarm.id,
      member: w.member.id,
      file: "work-#{w.thread.id}-one.png"
    }
  end

  # The same kinds of names, of things that are nowhere.
  defp nowhere do
    id = &Ecto.UUID.generate/0
    # A new one each time, since some routes make what they are asked for.
    slug = "marmalade#{System.unique_integer([:positive])}"

    %{
      project: slug,
      repo: "owner/" <> slug,
      name: String.capitalize(slug),
      agent: slug <> "-pm",
      thread: id.(),
      session: id.(),
      helper: id.(),
      worker: slug <> "-7",
      hold: "hold-h-899999",
      watch: id.(),
      flow: id.(),
      routine: id.(),
      swarm: id.(),
      member: id.(),
      file: "work-#{id.()}-one.png"
    }
  end

  # Each way to ask a route for the things that `n` names: any of them in the path, and all of
  # them in the parameters, under the domain of the link and under the other one.
  defp asks(path, n) do
    parts = Regex.scan(~r/:(\w+)/, path, capture: :all_but_first) |> List.flatten()
    ids = Map.values(Map.drop(n, [:name, :repo]))

    paths =
      if parts == [] do
        [path]
      else
        for id <- ids do
          Regex.replace(~r/:(\w+)/, path, fn
            _all, "act" -> "pin"
            _all, "kind" -> "tool_hold"
            _all, "key" -> "n-1"
            _all, "sha" -> "0"
            _all, _part -> id
          end)
        end
      end

    # A route that names a thing in its path asks the same of every one.
    kinds = if parts == [], do: 4, else: 1

    for path <- paths,
        domain <- ["work", "personal"],
        params <- n |> params(domain) |> Enum.take(kinds),
        do: {path, params}
  end

  defp params(n, domain) do
    all = %{
      "domain" => domain,
      "domains" => domain,
      "slug" => n.project,
      "project" => n.project,
      "repo" => n.repo,
      "repo_key" => n.repo,
      "name" => n.name,
      "agent" => n.agent,
      "ticket_ref" => n.worker,
      "ref" => n.worker,
      "session_id" => n.session,
      "watch_id" => n.watch,
      "flow_id" => n.flow,
      "member" => n.member,
      "to" => n.thread,
      "target_kind" => "thread",
      "target_ref" => n.thread,
      "number" => 7,
      "text" => "Hello",
      "via" => "messages.send",
      "message_id" => "msg-1",
      "sha256" => String.duplicate("a", 64),
      "kind" => "tool_hold",
      "sender_session_id" => "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11",
      "sender_name" => "Bridge PM",
      "question" => "What is decided?",
      "decision" => "deny",
      "wake_on" => ["merged"],
      "take" => true,
      "title" => "A title",
      "brief" => "A brief",
      "step" => "confirm",
      "shared" => "1"
    }

    # A search, a recipient by another name, and a brief in place of a ticket.
    [
      all,
      Map.merge(all, %{
        "to" => n.worker,
        "q" => n.name,
        "target_kind" => "worker",
        "target_ref" => n.worker
      }),
      Map.merge(all, %{"to" => n.agent, "q" => n.thread, "repo" => nil}),
      all |> Map.delete("ticket_ref") |> Map.put("prompt", "Fix it")
    ]
  end

  defp ask(verb, path, params) do
    scope = if String.starts_with?(path, "/peer/v1/agent/"), do: :agent_work, else: :operator

    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("x-ontic-agent", "bridge-pm")
    |> put_req_header("x-ontic-session", "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11")
    |> put_req_header("authorization", "Bearer " <> key(scope))
    |> dispatch(OnticWeb.AgentEndpoint, verb, path, params)
    |> then(&{&1.status, &1.resp_body})
  rescue
    # The endpoint answers 400.
    Phoenix.ActionClauseError -> {400, ""}
  end

  # An answer without what moves by itself, and with `n`'s names as the asker typed them.
  defp still({status, body}, n \\ %{}) do
    body =
      case Jason.decode(body) do
        {:ok, json} ->
          json |> still_json() |> inspect(limit: :infinity, printable_limit: :infinity)

        _text ->
          body
      end

    {status,
     n
     |> Enum.sort_by(fn {_kind, name} -> -String.length(name) end)
     |> Enum.reduce(body, fn {kind, name}, body -> String.replace(body, name, "<#{kind}>") end)}
  end

  defp still_json(%{} = map),
    do: map |> Map.drop(@moving) |> Map.new(fn {key, value} -> {key, still_json(value)} end)

  defp still_json(list) when is_list(list), do: Enum.map(list, &still_json/1)
  defp still_json(value), do: value

  defp says?(body, world) do
    body = String.downcase(body)
    ids = world |> names() |> Map.values() |> Enum.map(&String.downcase/1)
    Enum.filter([String.downcase(world.name) | ids], &String.contains?(body, &1))
  end

  for part <- @parts do
    test "a list reads the same with a closed project here and without it, #{part}", c do
      same_lists!(c, unquote(part))
    end

    test "to name a closed thing reads as to name nothing, and changes nothing, #{part}" do
      same_as_nothing!(unquote(part))
    end
  end

  # The routes of one of the parts.
  defp of_part(routes, part) do
    routes |> Enum.sort() |> Enum.drop(part - 1) |> Enum.take_every(Enum.count(@parts))
  end

  defp same_lists!(c, part) do
    reads = for {:get, path} <- routes(), do: path
    assert length(reads) > 30
    reads = of_part(reads, part)

    read = fn ->
      for path <- reads,
          world <- [c.work, c.shared],
          {asked, params} <- asks(path, names(world)),
          into: %{},
          do: {{asked, params}, still(ask(:get, asked, params))}
    end

    # The first reading fills what this machine keeps for the next one.
    read.()
    before = read.()
    closed = world!("Quillfeather#{System.unique_integer([:positive])}", :personal)
    since = read.()

    differ =
      for {{path, params} = asked, {_status, body} = answer} <- since,
          said = says?(body, closed),
          said != [] or answer != before[asked],
          do:
            {path, params["domain"], said,
             String.myers_difference(elem(before[asked], 1), body) |> Keyword.delete(:eq)}

    assert differ == [], inspect(differ, limit: :infinity, printable_limit: 500, pretty: true)
  end

  defp same_as_nothing!(part) do
    closed = world!("Quillfeather#{System.unique_integer([:positive])}", :personal)
    n = names(closed)
    kept = fn -> for {_kind, %_{} = row} <- closed, do: Repo.reload!(row) end
    before = kept.()

    differ =
      for {verb, path} <- of_part(routes(), part),
          {{asked, params}, i} <- path |> asks(n) |> Enum.with_index(),
          none = nowhere(),
          {other, others} = path |> asks(none) |> Enum.at(i),
          answer = still(ask(verb, asked, params), n),
          expected = still(ask(verb, other, others), none),
          answer != expected or says?(elem(answer, 1), closed) != [],
          path not in @confirm,
          uniq: true,
          do: {verb, path, answer, expected}

    assert differ == [], inspect(differ, limit: :infinity, printable_limit: 700, pretty: true)
    assert kept.() == before
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "a thread's activity names only helpers of the link's domain", %{
    work: work,
    shared: shared
  } do
    # A helper owes its answer while its watcher runs, and only such a one is named.
    owes = fn helper ->
      key = Ontic.Helpers.Watcher.key(helper.id)
      {:ok, _} = Registry.register(Ontic.Runtime.Registry, key, nil)
      helper
    end

    owes.(work.helper)

    crossed =
      owes.(
        session!(work.agent, %{
          kind: :helper,
          parent_session_id: work.session.id,
          project_id: shared.project.id
        })
      )

    asked = fn thread ->
      {200, body} = ask(:get, "/peer/v1/operator/threads/#{thread.id}/activity", %{})
      for row <- Jason.decode!(body)["helpers"], do: row["id"]
    end

    assert asked.(work.thread) == [work.helper.id]
    # The project they opened shows its threads. What was done there stays here.
    assert {403, _} = ask(:get, "/peer/v1/operator/threads/#{shared.thread.id}/activity", %{})
    # The page reads this again while a turn runs, so more helpers cost no more queries.
    few = queries(fn -> asked.(work.thread) end)

    for _ <- 1..200,
        do:
          owes.(
            session!(work.agent, %{
              kind: :helper,
              parent_session_id: work.session.id,
              project_id: shared.project.id,
              turn: 0
            })
          )

    assert queries(fn -> asked.(work.thread) end) == few
    assert asked.(work.thread) == [work.helper.id]

    allow!(["work", "personal"])
    rows = asked.(work.thread)
    assert length(rows) == 202
    assert crossed.id in rows
  end

  # The queries this process runs in `run`.
  defp queries(run) do
    id = make_ref()
    test = self()
    count = :counters.new(1, [])

    :ok =
      :telemetry.attach(
        id,
        [:ontic, :repo, :query],
        fn _event, _took, _meta, _config -> if self() == test, do: :counters.add(count, 1, 1) end,
        nil
      )

    run.()
    :telemetry.detach(id)
    :counters.get(count, 1)
  end
end
