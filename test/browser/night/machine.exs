# One of the two linked installs the night checks click through. run.cjs starts both:
#
#   mix run --no-start test/browser/night/machine.exs DIR NAME PORT AGENT_PORT OTHER OTHER_AGENT_PORT
#
# Each keeps its database and folders in DIR/NAME. Past threads are Claude transcripts on
# disk, read by the real reader. Live threads run test/browser/night/agent. It prints READY,
# then takes one JSON command per line: {"hold": TITLE, "command": TEXT},
# {"ask": TITLE, "question": TEXT} (and "topic", "impact" and "options" when it has them),
# {"withdraw": TITLE, "hold": REF}, {"answer": REF}, {"told": REF}, {"holds": true}, {"lead": PROJECT_SLUG} (and "thread") or
# {"worker": TITLE, "ref": REF} (and "quota"),
# {"helper": TITLE}, a helper that this thread asked, answered with its `id`,
# {"say": TITLE, "text": TEXT}, {"hang_up": true} or {"stuck": TITLE}, a new thread whose session crashed, or
# {"long": TITLE}, a thread whose agent keeps its history and works on, or
# {"no_folder": TITLE}, whose folder is gone, answered with its `id`, or
# {"end": TITLE}, whose session ends, and answers each with a JSON line. {"link": DOMAINS} makes the link
# serve these alone, and with "host" this machine too. {"private": true} adds the personal projects
# Larkspur and Quillfeather, and {"share": true} opens the first one to the link.
# {"boards": [SLUG]} gives each of these projects a ticket board.
# {"backfill": SLUG} makes a project whose repo has past sessions of the agents, answered with its `folder`.
[dir, name, port, agent_port, other, other_port] = System.argv()
[port, agent_port, other_port] = Enum.map([port, agent_port, other_port], &String.to_integer/1)
root = Path.join(dir, name)

dirs =
  for d <- ~w(state config lib logs downloads vault registry shims)a,
      into: %{},
      do: {d, Path.join(root, to_string(d))}

for {_, path} <- dirs, do: File.mkdir_p!(path)
Ontic.TestEnv.init()
Logger.configure(level: :error)

defmodule Ontic.Night.Link do
  @moduledoc "Reaches the other install over loopback instead of SSH."
  @behaviour Ontic.Fleet.Transport

  @impl true
  def open(peer, gen) do
    case :gen_tcp.connect({127, 0, 0, 1}, peer.remote_port, [], 500) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        {:ok, %{gen: gen, port: peer.remote_port}}

      # As ssh says it of a machine that is off.
      {:error, _why} ->
        {:error, :offline, "ssh: connect to host #{peer.name} port 22: Operation timed out"}
    end
  end

  @impl true
  def close(_handle), do: :ok

  @impl true
  def req_options(handle, kind) do
    [
      base_url: "http://127.0.0.1:#{handle.port}",
      finch: [name: if(kind == :rpc, do: Ontic.Fleet.Finch, else: Ontic.Fleet.StreamFinch)],
      receive_timeout: if(kind == :rpc, do: 10_000, else: 45_000)
    ]
  end

  @impl true
  def handle_message(_message, _handle), do: :unknown
end

defmodule Ontic.Night.Bw do
  @moduledoc "The tickets of the boards that a check asks for with `boards`."
  @behaviour Ontic.Bw
  alias Ontic.CompatibilityBwStub

  @tickets [
    %{"id" => "plum-1", "title" => "Prune the plum trees", "status" => "open", "priority" => 1},
    %{"id" => "plum-2", "title" => "Repair the ladder", "status" => "in_progress"},
    %{
      "id" => "plum-3",
      "title" => "Pick the early plums",
      "status" => "open",
      "blocked_by" => ["plum-2"]
    }
  ]

  @impl true
  def run(["-C", board, what | args] = all) do
    mine = if Path.basename(board) in ~w(orchard garden), do: @tickets, else: []

    case what do
      "export" -> {:ok, Enum.map_join(mine, "\n", &Jason.encode!/1)}
      "show" -> {:ok, Jason.encode!(Enum.find(mine, %{}, &(&1["id"] == hd(args))))}
      _other -> CompatibilityBwStub.run(all)
    end
  end

  def run(args), do: CompatibilityBwStub.run(args)

  @impl true
  defdelegate url(board, id), to: CompatibilityBwStub
end

defmodule Ontic.Night.Extractor do
  @moduledoc "Reads a part of a backfill in about a second and keeps one note of it."
  @behaviour Ontic.Backfill.Extractor
  alias Ontic.Backfill.Candidates
  alias Ontic.ToolsHelpers

  @impl true
  def start(agent, chunk) do
    {:ok, ToolsHelpers.session!(agent, %{kind: :extractor, project_id: chunk.project_id}).id}
  end

  @impl true
  def run(session_id, _prompt, _opts) do
    Process.sleep(900)
    chunk = Candidates.chunk_for_session(session_id)
    project = Ontic.Projects.get(chunk.project_id, as: :owner)

    note = %{
      "subject" => project.name,
      "subject_kind" => "project",
      "predicate" => "note",
      "value" => "Row #{chunk.n + 1} was pruned",
      "from" => hd(chunk.items)["id"]
    }

    Ontic.Sessions.Session
    |> Ontic.Repo.get!(session_id)
    |> ToolsHelpers.ctx()
    |> Ontic.Tools.call("candidates.propose", note)

    :ok
  end

  @impl true
  def close(_session_id), do: :ok

  # This machine's logins always have room.
  def check(_harness, _profile), do: :ok
end

defmodule Ontic.Night.Previews do
  # A host whose previews run in name alone. This install itself stands in for the app.
  @behaviour Ontic.Previews

  def available?, do: true
  def list, do: Application.get_env(:ontic, __MODULE__, [])
  def run(_slot, _port, _path, _git), do: {:error, "This one starts none."}
  def stop(slot), do: put(Enum.reject(list(), &(&1.slot == slot)))
  def put(previews), do: Application.put_env(:ontic, __MODULE__, previews)
end

defmodule Ontic.Night.Stored do
  @moduledoc "The fake harness with a store: what the agent wrote is there after a restart."
  @behaviour Ontic.Harness
  alias Ontic.FakeHarness

  @impl true
  defdelegate argv(launch), to: FakeHarness
  @impl true
  defdelegate handshake(launch), to: FakeHarness
  @impl true
  defdelegate handle_line(line, state), to: FakeHarness

  @impl true
  defdelegate classify_exit(status, stderr, state), to: FakeHarness

  # NIGHT_SILENT: how many ms the session answers nobody once it runs. It takes its first
  # prompt while it starts, so the pause waits in its mailbox and comes before anything else.
  @impl true
  def command(command, state) do
    session = self()

    if match?({:prompt, _}, command) and ms("SILENT") > 0 do
      spawn(fn ->
        :sys.suspend(session, :infinity)
        Process.sleep(ms("SILENT"))
        :sys.resume(session)
      end)
    end

    FakeHarness.command(command, state)
  end

  # NIGHT_LATE: how many ms Recovery takes to come to this session, on a loaded machine.
  @impl true
  def resumable?(pointer) do
    if self() == :persistent_term.get({Ontic.Runtime.Recovery, :at_work}, nil),
      do: Process.sleep(ms("LATE"))

    FakeHarness.resumable?(pointer)
  end

  defp ms(which), do: String.to_integer(System.get_env("NIGHT_" <> which) || "0")

  @impl true
  def history(%{"id" => id, "home" => home}) when is_binary(id) do
    path = Path.join([home, "projects", "night", id <> ".jsonl"])

    Ontic.Harness.Claude.history(%{
      "harness" => "claude",
      "home" => home,
      "id" => id,
      "store" => path
    })
  end

  def history(_pointer), do: {:error, :gone}
end

put = fn key, value -> Application.put_env(:ontic, key, value) end

merge = fn key, values ->
  put.(key, Keyword.merge(Application.get_env(:ontic, key, []), values))
end

agent = Path.join(__DIR__, "agent")
# On a restart all this is there already, and Ontic goes on with it.
again? = File.exists?(Path.join(root, "ontic.db"))

for harness <- ~w(claude codex agy grok),
    not again?,
    do: File.ln_s!(agent, Path.join(dirs.shims, harness))

for harness <- ~w(claude codex grok) do
  path = Path.join([dirs.registry, "#{harness}-profiles", "config.json"])
  File.mkdir_p!(Path.dirname(path))

  profiles =
    for profile <- ~w(work personal), into: %{} do
      {profile,
       %{"config_dir" => Path.join([root, "homes", "#{harness}-#{profile}"]), "env" => %{}}}
    end

  File.write!(path, Jason.encode!(%{"profiles" => profiles}))
end

# The shared skills this machine offers its agents.
File.mkdir_p!(Path.join([dirs.registry, "skills", "tides"]))

File.write!(
  Path.join([dirs.registry, "skills", "tides", "SKILL.md"]),
  "---\nname: tides\ndescription: Read the tide table.\n---\n"
)

merge.(Ontic.Runtime.Launch, shim_dir: dirs.shims, grok: Path.join(dirs.shims, "grok"))
merge.(Ontic.Runtime.Profiles, root: dirs.registry)

put.(Ontic.Harness,
  modules: %{
    claude: Ontic.Harness.Claude,
    codex: Ontic.FakeHarness,
    antigravity: Ontic.FakeHarness,
    grok: Ontic.Night.Stored
  }
)

put.(Ontic.FakeHarness, [])
merge.(Ontic.Paths, Keyword.new(Map.take(dirs, ~w(state config lib logs downloads vault)a)))
merge.(Ontic.Instances.Config, name: name)
merge.(Ontic.Fleet, transport: Ontic.Night.Link)
put.(:req_options, [])
put.(:start_background, true)
put.(:home_answered_ms, 2_000)
put.(Ontic.CommandRoutines, [])
put.(Ontic.Worktrees.Diff, [])

put.(Ontic.Backfill,
  extractor: Ontic.Night.Extractor,
  headroom: Ontic.Night.Extractor,
  limits: %{chunk_tokens: 400}
)

put.(Ontic.Bw, impl: Ontic.Night.Bw)
put.(:change_listener, Ontic.Ledger.Listener)
Application.delete_env(:ontic, Oban)

put.(Oban,
  engine: Oban.Engines.Lite,
  notifier: Oban.Notifiers.PG,
  peer: Oban.Peers.Global,
  prefix: false,
  repo: Ontic.Repo,
  plugins: [],
  queues: [default: 5, delivery: 8, orchestration: 2, fleet: 4, watches: 2, backfill: 1]
)

merge.(OnticWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: port],
  server: true,
  url: [host: "localhost", port: port],
  check_origin: false
)

merge.(OnticWeb.AgentEndpoint, http: [ip: {127, 0, 0, 1}, port: agent_port], server: true)

File.mkdir_p!(Path.join(dirs.config, "peers"))

# Both installs hold the same keys: one for the owner's pages and one for agents in each domain.
for scope <- ["", ".agent_work", ".agent_personal"] do
  path = Path.join([dirs.config, "peers", other <> scope <> ".key"])
  File.write!(path, "night-check-pair" <> scope)
end

db =
  Ontic.Repo.config()
  |> Keyword.merge(database: Path.join(root, "ontic.db"), pool: Ontic.Repo.Pool, pool_size: 5)
  |> Keyword.delete(:template)

put.(Ontic.Repo, db)
{:ok, _} = Application.ensure_all_started(:ecto_sqlite3)

fn ->
  {:ok, repo} =
    db
    |> Keyword.merge(
      name: nil,
      pool: DBConnection.ConnectionPool,
      pool_size: 1,
      foreign_keys: :off,
      log: false
    )
    |> Ontic.Repo.start_link()

  Ontic.Repo.put_dynamic_repo(repo)
  Ontic.Release.upgrade_sqlite(Ontic.Repo, log: false)
  Supervisor.stop(repo)
end
|> Task.async()
|> Task.await(:infinity)

{:ok, _} = Application.ensure_all_started(:ontic)

unless again? do
  Ontic.ToolsHelpers.seed!()
  Ontic.AccountsFixtures.seed_owner!()
end

defmodule Ontic.Night.Seed do
  @moduledoc "Threads with content, and what an agent asks during a check."
  import Ecto.Query
  import Ontic.ClaudeTranscript, only: [prompt: 2, result: 3, said: 3, thinks_and_calls: 6]
  alias Ontic.{Agents, Holds, Projects, Repo, Runtime, Threads}
  alias Ontic.Context.Checkpoint
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Swarms.{Member, Swarm}
  alias Ontic.Workers.Worker

  def project!(name, slug) do
    {:ok, project} =
      Projects.create(:owner, %{name: name, slug: slug, domain: :work, repo_key: "acme/" <> slug})

    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    Projects.get_by_slug(slug, as: :owner)
  end

  # A project as one is that was set up by hand: a folder and no repo_key. On buildbox its
  # lead agent is the plain chat agent, and the owner leads it from the thread "Garden lead".
  def garden!(machine, root) do
    folder = Path.join(root, "garden")
    File.mkdir_p!(folder)
    {_, 0} = System.cmd("git", ["init", "-q", folder])
    origin = "https://github.com/acme/garden"
    {_, 0} = System.cmd("git", ["-C", folder, "remote", "add", "origin", origin])

    {:ok, project} =
      Projects.create(:owner, %{name: "Garden", slug: "garden", domain: :work, workdir: folder})

    if machine == "laptop",
      do: {:ok, _} = Projects.Lead.ensure(:owner, project),
      else: {:ok, _} = Projects.update(:owner, project, %{lead_agent_id: Agents.get("plain").id})

    Projects.get_by_slug("garden", as: :owner)
  end

  # Where Claude compacted the context, with the summary it wrote.
  defp compacted(summary, at) do
    stamp = DateTime.to_iso8601(at)

    [
      %{
        "type" => "system",
        "subtype" => "compact_boundary",
        "uuid" => Ecto.UUID.generate(),
        "timestamp" => stamp,
        "compactMetadata" => %{"trigger" => "auto", "preTokens" => 182_400}
      },
      %{
        "type" => "user",
        "uuid" => Ecto.UUID.generate(),
        "isCompactSummary" => true,
        "timestamp" => stamp,
        "message" => %{"content" => summary}
      }
    ]
  end

  # A thread whose session ended: `turns` as {question, answer}, begun `days` ago and `:step`
  # minutes apart, one unless given. Several answers stand with a call before each. With
  # `:into` it is one more session of that thread.
  def past!(project, title, days, turns, root, opts \\ []) do
    {:ok, thread} =
      cond do
        opts[:into] ->
          {:ok, opts[:into]}

        project ->
          Threads.create(
            project,
            %{title: title, harness: "claude"},
            Keyword.drop(opts, [:calls, :step, :compacted])
          )

        true ->
          Threads.create_standalone(%{title: title})
      end

    id = Ecto.UUID.generate()
    started = DateTime.add(DateTime.utc_now(), -days, :day)
    at = &DateTime.add(started, &1 * (opts[:step] || 1), :minute)

    records =
      for {{question, answer}, n} <- Enum.with_index(turns, 1) do
        stamp = DateTime.to_iso8601(at.(n))
        calls = if n == length(turns), do: opts[:calls] || [], else: []
        ran = for {name, input, output} <- calls, do: ran(name, input, output, stamp)

        between =
          &if(&1 > 1,
            do: ran("Read", %{"file_path" => "/srv/notes/#{&1}.md"}, "ok", stamp),
            else: []
          )

        said =
          for {text, k} <- answer |> List.wrap() |> Enum.with_index(1),
              do: [between.(k), said("m#{n}-#{k}-#{id}", text, stamp)]

        [prompt(question, stamp), ran, said]
      end

    records = [
      records
      | if(opts[:compacted], do: compacted(opts[:compacted], at.(length(turns))), else: [])
    ]

    home = Path.join([root, "homes", "claude-#{thread.profile}"])
    path = Path.join([home, "projects", "night", id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, records |> List.flatten() |> Enum.map_join(&(Jason.encode!(&1) <> "\n")))

    session =
      Ontic.ToolsHelpers.session!(Agents.get(thread.agent_id), %{
        thread_id: thread.id,
        project_id: thread.project_id,
        harness: :claude,
        profile: thread.profile,
        model: thread.model,
        domain: Ontic.Domains.domain_of({:claude, thread.profile}),
        turn: 0,
        status: :ended,
        end_reason: :idle,
        harness_session_id: id,
        pointer: %{"harness" => "claude", "home" => home, "id" => id, "store" => path},
        started_at: started,
        ended_at: at.(length(turns) + 1)
      })

    for n <- 1..length(turns)//1 do
      Repo.insert!(%Turn{
        session_id: session.id,
        seq: n,
        by: :owner,
        project_id: thread.project_id,
        started_at: at.(n),
        ended_at: at.(n)
      })
    end

    thread
  end

  # A worker that ended `days` ago.
  def old_worker!(title, ref, days, attrs \\ %{}) do
    at = DateTime.add(DateTime.utc_now(), -days, :day)

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Add a worker for the night checks", fn _change ->
        {:ok,
         Repo.insert!(
           struct!(
             %Worker{
               ticket_ref: ref,
               title: title,
               board: "payments",
               repo: "acme/payments-api",
               status: :started,
               stage: :merged,
               started_at: at,
               merged_at: at
             },
             attrs
           )
         )}
      end)
  end

  # A thread that a fresh session went on with: a helper answered it, it started two workers
  # that failed, and it began a swarm.
  def lines!(project, title, root) do
    thread = past!(project, title, 1, [{"Compare the price lists.", "Two lists differ."}], root)
    [before] = Repo.all(from s in Session, where: s.thread_id == ^thread.id)
    stats = %{"facts" => 3, "watches" => 1}
    {:ok, _} = Checkpoint.record(%{session_id: before.id, carried_stats: stats}, trigger: :rotate)

    spent =
      Ontic.ToolsHelpers.session!(Agents.get("worker"), %{
        kind: :worker,
        ticket_ref: "lists-2",
        project_id: project.id,
        status: :ended,
        end_reason: :quota
      })

    own = %{project_id: project.id, domain: :work, stage: nil, merged_at: nil}
    failed = %{ticket_id: "lists-1", status: :failed, error: "The folder is gone."}
    old_worker!("Read the paper lists", "lists-1", 0, Map.merge(own, failed))
    ended = %{ticket_id: "lists-2", session_id: spent.id}
    old_worker!("Count the paper lists", "lists-2", 0, Map.merge(own, ended))
    swarm = Repo.insert!(%Swarm{goal: "one price list for all shops", domain: :work})

    lead = %{handle: "lead", role: :coordinator, target_type: :thread, target_id: thread.id}
    Repo.insert!(struct!(Member, Map.put(lead, :swarm_id, swarm.id)))
    merged = %{project_id: project.id, domain: :work}

    [rates, shops] =
      for {handle, title} <- [{"rates", "Put the rates in one table"}, {"shops", "Ask the shops"}] do
        old_worker!(title, "lists-" <> handle, 0, merged)

        Repo.insert!(%Member{
          swarm_id: swarm.id,
          handle: handle,
          role: :author,
          target_type: :worker,
          target_id: "lists-" <> handle
        })
      end

    table =
      "```diff\n--- a/prices.csv\n+++ b/prices.csv\n@@ -1,2 +1,2 @@\n shop,price\n-Harbor,4.10\n+Harbor,4.20\n```"

    for {{by, text}, n} <-
          Enum.with_index(
            [
              {rates, "The table is ready. Two shops still send **paper**."},
              {shops, "I called both. They send a file from Monday on."},
              {:owner, "Good. Keep the old prices until then."},
              {rates, "One price was wrong:\n\n" <> table}
            ],
            1
          ) do
      by = if by == :owner, do: %{by: :owner}, else: %{by: :member, member_id: by.id}

      Repo.insert!(
        struct!(Ontic.Swarms.Post, Map.merge(by, %{swarm_id: swarm.id, n: n, text: text}))
      )
    end

    helper = before.id

    answer =
      "[Ontic: Claude Opus, session #{helper}, sent this with helpers.answer. Not from Owner.]\n\n" <>
        "Claude Opus answered:\n\nThe lists hold.\n\nIts thread: http://buildbox/sessions/#{helper}"

    calls = [
      {"mcp__ontic__workers_start", %{}, ~s({"ticket_ref":"lists-1"})},
      {"mcp__ontic__workers_start", %{}, ~s({"ticket_ref":"lists-2"})},
      {"mcp__ontic__swarm_start", %{}, Jason.encode!(%{swarm: swarm.id, members: []})}
    ]

    talk = [
      {"Ask for a second look.", "I asked a helper."},
      {answer, "Now I share the work out."}
    ]

    summary = "They compare **three price lists**. The one for the garden store is still open."
    past!(project, title, 0, talk, root, into: thread, calls: calls, compacted: summary)

    Repo.update_all(
      from(s in Session, where: s.thread_id == ^thread.id and s.id != ^before.id),
      set: [handoff_from_id: before.id]
    )
  end

  # A thread that watches a pull request with a failed check.
  def pull_request!(project, title, root) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()
    calls = [{"mcp__ontic__pr_watch", %{}, Jason.encode!(%{watch: %{id: id}})}]
    talk = [{"Tell me when the checks are through.", "I watch the pull request."}]
    thread = past!(project, title, 0, talk, root, calls: calls)

    Repo.insert!(%PrWatch{
      id: id,
      repo_slug: "acme/payments-api",
      pr_number: 41,
      domain: :work,
      target_kind: :thread,
      target_ref: thread.id,
      checks_state: :failure,
      details: %{"required_failed" => 1, "required_passed" => 4, "checks_total" => 5},
      last_checked_at: now,
      last_succeeded_at: now,
      next_check_at: DateTime.add(now, 1, :day),
      expires_at: DateTime.add(now, 7, :day)
    })
  end

  # A thread whose turn wrote one fact and cited another, with what the program had in its brief.
  def rests_on!(project, title, root) do
    cited = fact!(project, "Closing time", "18:00 on weekdays")
    wrote = fact!(project, "Closing time in summer", "20:00 from June to August")
    known = fact!(project, "Lunch break", "12:30 to 13:00")
    output = Jason.encode!(%{fact: %{ref: wrote.ref, value: "20:00"}})

    calls = [
      {"mcp__ontic__ontology_assert", %{"subject_name" => "Closing time in summer"}, output}
    ]

    said = "The shop closes as in [[#{cited.ref}]]. I wrote down the summer hours."
    thread = past!(project, title, 0, [{"When does the shop close?", said}], root, calls: calls)

    session = Repo.get_by!(Session, thread_id: thread.id)
    pins = for fact <- [cited, known], do: Ontic.Context.TruthSet.pin(fact, "decision")
    Ontic.Turns.Evidence.record(session.id, 1, :brief, pins)
    turn = from t in Turn, where: t.session_id == ^session.id and t.seq == 1
    Repo.update_all(turn, set: [cited_refs: [cited.ref]])
  end

  # A thread that started a worker, which hit a limit and wants to remove a folder.
  def worker_asks!(project, title, ref, root) do
    thread = past!(project, title, 0, [{"Buy the paint.", "A worker does it."}], root)
    parent = Repo.get_by!(Session, thread_id: thread.id)
    worker = Agents.get("worker")

    session =
      Ontic.ToolsHelpers.session!(worker, %{
        kind: :worker,
        ticket_ref: ref,
        project_id: project.id,
        status: :waiting
      })

    old_worker!("Order the paint", ref, 0, %{
      project_id: project.id,
      domain: :work,
      stage: :working,
      merged_at: nil,
      session_id: session.id,
      started_by_agent_id: thread.agent_id,
      started_by_session_id: parent.id
    })

    limit = %{"setting" => "helper_cap", "label" => "helpers"}
    limit = Map.merge(limit, %{"running" => 1, "needed" => 40, "limit" => 1})
    {:ok, _} = Holds.open_limit(session, "helpers.council", limit, "limit-" <> ref)

    asker = %{agent_id: worker.id, session_id: session.id, project_id: project.id}
    call = %Runtime.Gate.Call{tool: "Bash", command: "rm -rf /srv/paint", cwd: "/srv/payments"}
    {:ok, _} = Holds.open_tool(asker, call, :remote_delete, Ecto.UUID.generate())
  end

  # A thread that asked a council of three: two answered and one crashed.
  def council!(project, title, root, opts \\ []) do
    id = Ecto.UUID.generate()
    topic = "which pump to buy"
    output = Jason.encode!(%{council_id: id, topic: topic})
    asked = {"mcp__ontic__helpers_council", %{"topic" => topic}, output}
    turns = [{"Which pump do we buy?", "I asked three of them."}]
    opts = Keyword.update(opts, :calls, [asked], &(&1 ++ [asked]))
    thread = past!(project, title, 0, turns, root, opts)
    parent = Repo.get_by!(Session, thread_id: thread.id)
    home = parent.pointer["home"]
    now = DateTime.utc_now()

    for {{role, said}, n} <-
          Enum.with_index(
            [
              {"Price", "Buy the **small** one. It costs half."},
              {"Upkeep", "Buy the **large** one. It runs ten years."},
              {"Noise", nil}
            ],
            1
          ) do
      own = Ecto.UUID.generate()
      path = Path.join([home, "projects", "night", own <> ".jsonl"])
      stamp = DateTime.to_iso8601(now)
      lines = List.flatten([prompt("Which pump?", stamp), said("m-#{own}", said || "", stamp)])
      File.write!(path, Enum.map_join(lines, &(Jason.encode!(&1) <> "\n")))

      Ontic.ToolsHelpers.session!(Agents.get(parent.agent_id), %{
        kind: :helper,
        parent_session_id: parent.id,
        project_id: parent.project_id,
        domain: parent.domain,
        harness: :claude,
        profile: parent.profile,
        model: parent.model,
        status: :ended,
        end_reason: if(said, do: :finished, else: :crashed),
        council_id: id,
        council_topic: topic,
        council_role: role,
        council_position: n,
        council_outcome: if(said, do: :answered, else: :ended),
        harness_session_id: own,
        pointer: %{"harness" => "claude", "home" => home, "id" => own, "store" => path},
        started_at: now,
        ended_at: now
      })
    end

    thread
  end

  # A decision of the project that says `value`.
  def fact!(project, name, value) do
    {:ok, node} =
      Ontic.Ontology.create_node(:owner, %{kind: :decision, name: name, project_id: project.id})

    {:ok, %{fact: fact}} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "status",
        value: value,
        project_id: project.id,
        valid_from: DateTime.utc_now()
      })

    fact
  end

  defp ran(name, input, output, stamp) do
    id = "toolu_" <> Ecto.UUID.generate()
    [thinks_and_calls("c-" <> id, "", id, name, input, stamp), result(id, output, stamp)]
  end

  def live!(project, title, text, opts \\ []) do
    {:ok, thread} = Threads.create(project, %{title: title, harness: "codex"}, opts)
    {:ok, id} = Runtime.start_session(Agents.get(thread.agent_id), thread_id: thread.id)
    Process.sleep(700)
    Runtime.send_message(id, Ecto.UUID.generate(), text)
    Process.sleep(1500)
    thread
  end

  # Runs an agent on the fake harness that can answer another agent.
  def answers!(slug) do
    agent = Agents.get(slug)
    attrs = %{harness: :codex, model: Ontic.Harness.Models.default_model(:codex)}
    {:ok, _} = Agents.update(:owner, agent, attrs, agent.version)
  end

  def crash!(thread) do
    ended = [status: :ended, end_reason: :crashed, ended_at: DateTime.utc_now()]
    Repo.update_all(from(s in Session, where: s.thread_id == ^thread.id), set: ended)
  end

  def run(%{"hold" => title, "command" => command}) do
    call = %Runtime.Gate.Call{tool: "Bash", command: command, cwd: "/srv/payments"}
    {:ok, hold} = Holds.open_tool(asker(title), call, :remote_delete, Ecto.UUID.generate())
    %{hold: hold.ref}
  end

  def run(%{"ask" => title, "question" => question} = ask) do
    options = ask["options"] || [%{"label" => "One day"}, %{"label" => "Three days"}]

    {:ok, hold} =
      Holds.open_decision_ask(asker(title), %{
        topic: ask["topic"] || question,
        question: question,
        impact: ask["impact"],
        options: options
      })

    %{hold: hold.ref}
  end

  def run(%{"withdraw" => title, "hold" => ref}) do
    session = Repo.get!(Session, asker(title).session_id)
    context = Ontic.Tools.Context.for_session(session)
    {:ok, answer} = Ontic.Tools.call(context, "decisions.withdraw", %{"hold" => ref})
    answer
  end

  def run(%{"helper" => title}) do
    from = asker(title)

    helper =
      Ontic.ToolsHelpers.session!(Agents.get("worker"), %{
        kind: :helper,
        title: "Weigh the lists",
        parent_session_id: from.session_id,
        project_id: from.project_id,
        domain: :work,
        profile: "work",
        status: :ended,
        ended_at: DateTime.utc_now()
      })

    %{id: helper.id}
  end

  # A worker with a watched pull request, or with "quota" one that used up its login.
  def run(%{"worker" => title, "ref" => ref} = asked) do
    project = Projects.get_by_slug("payments-api", as: :owner)
    now = DateTime.utc_now()
    ended = %{status: :ended, end_reason: :quota, ended_at: now}

    login = %{
      kind: :worker,
      ticket_ref: ref,
      project_id: project.id,
      profile: "work",
      domain: :work
    }

    session =
      Ontic.ToolsHelpers.session!(
        Agents.get("worker"),
        Map.merge(login, if(asked["quota"], do: ended, else: %{status: :idle}))
      )

    # The one whose Diff opens has a real worktree, with a file that git does not know yet.
    tree =
      if asked["quota"] do
        folder = Path.join([Path.dirname(Ontic.Repo.config()[:database]), "trees", ref])
        File.mkdir_p!(folder)
        {_, 0} = System.cmd("git", ["init", "-q", folder])
        sam = ~w(-c user.name=Sam -c user.email=sam@example.com commit -q --allow-empty -m Start)
        {_, 0} = System.cmd("git", ["-C", folder | sam])
        File.write!(Path.join(folder, "mast.txt"), "Two coats of white.\n")
        folder
      end

    old_worker!(title, ref, 0, %{
      project_id: project.id,
      domain: :work,
      stage: :pr_open,
      merged_at: nil,
      pr_number: 41,
      session_id: session.id,
      session_ids: [session.id],
      worktree: tree || "/srv/trees/" <> ref,
      setup_log: "the lock file is older than the package list"
    })

    Repo.insert!(%PrWatch{
      repo_slug: "acme/payments-api",
      pr_number: 41,
      domain: :work,
      target_kind: :worker,
      target_ref: ref,
      checks_state: :failure,
      last_checked_at: now,
      next_check_at: DateTime.add(now, 1, :day),
      expires_at: DateTime.add(now, 7, :day)
    })

    Ontic.Attention.broadcast()
    %{}
  end

  # Nothing waits for the owner in this thread any more, whatever the checks before left.
  def run(%{"quiet" => title}) do
    id = asker(title).session_id

    for hold <-
          Repo.all(from h in Holds.Hold, where: h.status == :pending and h.session_id == ^id) do
      if hold.kind == :decision do
        context = Ontic.Tools.Context.for_session(Repo.get!(Session, id))
        {:ok, _} = Ontic.Tools.call(context, "decisions.withdraw", %{"hold" => hold.ref})
      else
        {:ok, _} = Holds.deny(:owner, hold)
      end
    end

    %{}
  end

  def run(%{"stuck" => title}) do
    project = Projects.get_by_slug("payments-api", as: :owner)
    root = Path.dirname(Ontic.Repo.config()[:database])

    if !Repo.get_by(Threads.Thread, title: title),
      do: crash!(past!(project, title, 0, [{"Start.", "Started."}], root))

    # The linked machine hears of it too.
    Ontic.Attention.broadcast()
    %{}
  end

  def run(%{"end" => title}) do
    :ok = Runtime.end_session(asker(title).session_id)
    %{}
  end

  # A thread whose folder is gone, so no session of it starts.
  def run(%{"no_folder" => title}) do
    {:ok, thread} = Threads.create_standalone(%{title: title, profile: "work"}, by: :owner)
    Repo.update!(Ecto.Changeset.change(thread, folder: "/srv/trees/none"))
    %{id: thread.id}
  end

  # One more thread of the project, at once, with its agent there.
  def run(%{"start" => title}) do
    project = Projects.get_by_slug("payments-api", as: :owner)
    {:ok, thread} = Threads.create(project, %{title: title, harness: "codex"}, by: :owner)
    {:ok, _} = Runtime.start_session(Agents.get(thread.agent_id), thread_id: thread.id)
    %{}
  end

  # Ends the stream of each linked thread that is open here, as a short break of the link does.
  def run(%{"hang_up" => true}) do
    ended =
      for pid <- Process.list(),
          {:dictionary, words} <- [Process.info(pid, :dictionary)],
          match?({Phoenix.LiveView, _, _}, words[:"$process_label"]),
          %{socket: %{assigns: %{remote: %{ref: ref}}}} when ref != nil <- [:sys.get_state(pid)],
          do: send(pid, {:remote_thread, ref, {:closed, :ended}})

    %{ended: length(ended)}
  end

  def run(%{"holds" => true}),
    do: %{holds: Map.new(Repo.all(from h in Holds.Hold, select: {h.ref, h.status}))}

  # What the owner answered, and as the agent reads it, how many files on this disk go with it.
  def run(%{"answer" => ref}) do
    answer = Holds.get(ref).answer || %{}
    read = Holds.Words.for_agent(answer["note"]) || ""
    paths = Regex.scan(~r/, at `([^`]+)`/, read, capture: :all_but_first)
    Map.put(answer, "files", Enum.count(paths, fn [path] -> File.regular?(path) end))
  end

  # How often the owner's answer to a decision was taken, sent, and came to its agent.
  def run(%{"told" => ref}) do
    count = fn reason ->
      Repo.aggregate(
        from(c in Ontic.Ledger.Change, where: like(c.reason, ^(reason <> "%"))),
        :count
      )
    end

    hold = Holds.get(ref)
    id = "decision-answer:" <> hold.id
    jobs = Repo.all(from j in Oban.Job, where: j.worker == "Ontic.Holds.Notify")

    %{
      answered: count.("Answered #{ref}"),
      sent: count.("Decided #{ref}:"),
      heard: Enum.count(jobs, &(&1.args["message_id"] == id and &1.state == "completed")),
      choice: get_in(hold.payload, ["decision", "choice"])
    }
  end

  # Where a message to the lead of a project goes, as another machine names it. A
  # thread it names leads the project from then on.
  def run(%{"lead" => slug} = ask) do
    if title = ask["thread"],
      do: :ok = Projects.Lead.lead_with(Repo.get_by!(Threads.Thread, title: title))

    %{target: {kind, id}} = Projects.Lead.chat(Projects.get_by_slug(slug, as: :owner))
    %{kind: kind, to: id}
  end

  # A thread whose agent keeps its history, with some turns done and one that goes on. With
  # `as` that model answered them, and none goes on.
  def run(%{"long" => title} = ask) do
    as = if ask["as"], do: " Answer as #{ask["as"]}", else: ""

    {:ok, thread} =
      Threads.create(Projects.get_by_slug("payments-api", as: :owner), %{
        title: title,
        harness: "grok"
      })

    {:ok, id} = Runtime.start_session(Agents.get(thread.agent_id), thread_id: thread.id)
    Process.sleep(700)

    for n <- 1..12 do
      :ok =
        Runtime.send_message(id, Ecto.UUID.generate(), "Question #{n} about the load test?#{as}")

      Process.sleep(1000)
    end

    if as == "",
      do:
        :ok =
          Runtime.send_message(id, Ecto.UUID.generate(), "Run the load test until I say stop.")

    %{thread: thread.id}
  end

  def run(%{"say" => title, "text" => text}) do
    :ok = Runtime.send_message(asker(title).session_id, Ecto.UUID.generate(), text)
    %{}
  end

  def run(%{"link" => domains} = link) do
    path = Ontic.Instances.peers_path()

    peers =
      for peer <- Jason.decode!(File.read!(path)),
          do:
            Map.merge(peer, %{
              "allowed_domains" => domains,
              "shared_projects" => link["shares"] || "messages"
            })

    File.write!(path, Jason.encode!(peers))

    if link["host"] do
      config = Application.get_env(:ontic, Ontic.Instances.Config)
      host = [domains: Enum.map(domains, &String.to_existing_atom/1)]
      Application.put_env(:ontic, Ontic.Instances.Config, Keyword.merge(config, host))
    end

    Ontic.Fleet.Manager.check_now()
    %{}
  end

  # A ticket board in the folder of each project, which is made when it is not there, and one more
  # board that no project has.
  def run(%{"boards" => slugs}) do
    root = Path.dirname(Ontic.Repo.config()[:database])

    for slug <- slugs ++ ["shed"] do
      folder = Path.join(root, slug)
      unless Ontic.Bw.board?(folder), do: Ontic.TestTmp.board!(folder)

      if slug != "shed" and Projects.get_by_slug(slug, as: :owner) == nil do
        name = String.capitalize(slug)
        project = %{name: name, slug: slug, domain: :work, workdir: folder}
        {:ok, project} = Projects.create(:owner, project)
        {:ok, _pm} = Projects.Lead.ensure(:owner, project)
      end

      {:ok, _board} = Ontic.Bw.add_board_path(:owner, folder, :work)
    end

    %{}
  end

  # Two sessions of the last week in the folder of the project.
  def run(%{"backfill" => slug}) do
    root = Path.dirname(Ontic.Repo.config()[:database])
    folder = Path.join(root, slug)
    key = "acme/" <> slug

    if Projects.get_by_slug(slug, as: :owner) == nil do
      File.mkdir_p!(folder)
      File.write!(Path.join(folder, "notes.md"), "The rows run from north to south.\n")
      {_, 0} = System.cmd("git", ["init", "-q", folder])
      project!(String.capitalize(slug), slug)

      home = Path.join([root, "homes", "claude-work", "projects"])
      dir = Path.join(home, Ontic.Harness.History.Claude.project_dir(folder))
      File.mkdir_p!(dir)

      for days <- [2, 4] do
        id = Ecto.UUID.generate()

        at =
          &(DateTime.utc_now()
            |> DateTime.add(&1 - days * 1440, :minute)
            |> DateTime.to_iso8601())

        records =
          for n <- 1..6 do
            asks =
              "Which row is next after row #{n}? " <> String.duplicate("The rows are long. ", 20)

            [
              prompt(asks, at.(2 * n)),
              said("m#{n}-#{id}", "Row #{n + 1} is next.", at.(2 * n + 1))
            ]
          end

        lines =
          for record <- List.flatten(records),
              do: [Jason.encode!(Map.put(record, "cwd", folder)), "\n"]

        path = Path.join(dir, id <> ".jsonl")
        File.write!(path, lines)
        File.touch!(path, System.os_time(:second) - days * 86_400)
      end
    end

    :ok =
      Ontic.Repos.Catalog.put_for_test(%{
        repo_key: key,
        remote_owner: "acme",
        basename: slug,
        display_name: slug,
        path: folder,
        alternate_paths: [],
        domain: :work,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    %{folder: folder}
  end

  def run(%{"private" => true}) do
    [lead, _closed] =
      for name <- ["Larkspur", "Quillfeather"] do
        {:ok, project} = Projects.create(:owner, %{name: name, domain: :personal})
        {:ok, _pm} = Projects.Lead.ensure(:owner, project)
        project = Projects.get(project.id, as: :owner)
        lead = live!(project, name <> " lead", "Plan the beds for spring.", by: :owner)
        live!(project, name <> " order", "List the seeds to order.", by: :owner)
        :ok = Projects.Lead.lead_with(Repo.reload!(lead))
        lead
      end

    %{lead: lead.id}
  end

  # A thread of the shared project with a council, and a folder where its turn wrote a file.
  def run(%{"rooms" => title}) do
    root = Path.dirname(Ontic.Repo.config()[:database])
    beds = Path.join(root, "beds")
    File.mkdir_p!(beds)
    {_, 0} = System.cmd("git", ["init", "-q", beds])
    sam = ~w(-c user.name=Sam -c user.email=sam@example.com commit -q --allow-empty -m Start)
    {_, 0} = System.cmd("git", ["-C", beds | sam])
    plan = Path.join(beds, "plan.md")
    File.write!(plan, "Roses by the wall.\n")
    project = Projects.get_by_slug("larkspur", as: :owner)
    {:ok, project} = Projects.update(:owner, project, %{workdir: beds})
    wrote = [{"Write", %{"file_path" => plan, "content" => File.read!(plan)}, "File written."}]
    bind = %{worktree: beds, worktree_state: :ready, worktree_branch: "fix/beds"}
    %{thread: council!(project, title, root, bind: bind, calls: wrote).id}
  end

  # A page and a picture of a thread, and a page that the closed project made too.
  def run(%{"made" => thread}) do
    root = Path.dirname(Repo.config()[:database])
    page = Path.join(root, "beds.html")
    picture = Path.join(root, "beds.png")
    File.write!(page, "<h1>Beds for spring</h1><p>Roses by the wall, herbs at the door.</p>")
    File.cp!(Application.app_dir(:ontic, "priv/static/images/icon-192.png"), picture)
    newest = &(from(s in Session, where: s.thread_id == ^&1, limit: 1) |> Repo.one!())
    closed = newest.(Repo.get_by!(Threads.Thread, title: "Quillfeather lead").id)
    session = newest.(thread)

    for {name, type, path, sessions} <- [
          {"Beds for spring", "html", page, [session]},
          {"Plan of the beds", "image", picture, [session]},
          {"Quillfeather beds", "html", page, [session, closed]}
        ] do
      at = DateTime.to_iso8601(DateTime.utc_now())
      props = %{"provider" => "file", "content_type" => type, "path" => path}
      # A page in a temporary folder counts as a draft unless somebody linked it.
      props = Map.merge(props, %{"last_published_at" => at, "linked" => true})
      props = Map.put(props, "session_id", session.id)
      attrs = %{kind: "artifact", name: name, props: props, domain: :personal}
      {:ok, node} = Ontic.Ontology.create_node({:system, :night}, attrs)
      for session <- sessions, do: Ontic.Artifacts.Membership.record(node, session, 1)
    end

    %{}
  end

  def run(%{"share" => on?}) do
    project = Projects.get_by_slug("larkspur", as: :owner)
    {:ok, _} = Projects.update_autonomy(:owner, project, %{"linked_messages" => on?})
    %{}
  end

  # Whether the last turn ended after the owner last saw the thread.
  def run(%{"unread" => title}) do
    id = asker(title).session_id
    ended = Repo.one(from t in Turn, where: t.session_id == ^id, select: max(t.ended_at))
    seen = Repo.get!(Session, id).last_visit_at
    %{unread: ended != nil and (seen == nil or DateTime.before?(seen, ended))}
  end

  def run(%{"sessions" => true}), do: %{sessions: Repo.aggregate(Session, :count)}

  defp asker(title) do
    thread = Repo.get_by!(Threads.Thread, title: title)

    newest =
      from s in Session,
        where: s.thread_id == ^thread.id,
        order_by: [desc: s.started_at],
        limit: 1

    %{
      agent_id: thread.agent_id,
      session_id: Repo.one!(newest).id,
      project_id: thread.project_id,
      turn: 1
    }
  end
end

alias Ontic.Night.Seed

talk = fn count ->
  for n <- 1..count,
      do:
        {"Check batch #{n}.",
         "Batch #{n} is done. " <> String.duplicate("Every row matches the bank file. ", 6)}
end

# Answers so long that the page a thread opens with holds one of their prompts, or none.
wordy =
  for n <- 1..7,
      do:
        {"Question #{n} about the books?",
         for(k <- 1..70, do: "Page #{k} of book #{n} is right.")}

serve = fn ->
  Ontic.Fleet.Manager.check_now()
  IO.puts("READY")

  for line <- IO.stream(:stdio, :line),
      do:
        line
        |> Jason.decode!()
        |> Seed.run()
        |> Jason.encode!()
        |> then(&IO.puts("ANSWER " <> &1))

  System.halt(0)
end

if again?, do: serve.()

payments = Seed.project!("Payments API", "payments-api")
garden = Seed.garden!(name, root)

# Three conversations with a store each, and a session between that stored nothing. Each machine
# has one, so the other one reads it over the link.
move =
  for n <- 1..58,
      do:
        {"Question #{n} about the move?", for(k <- 1..3, do: "Box #{k} of room #{n} is packed.")}

{ground, upper} = Enum.split(move, 30)
{upper, attic} = Enum.split(upper, 25)
old = if name == "laptop", do: "Move the old archive", else: "Move the old library"
{:ok, moved} = Ontic.Threads.create(payments, %{title: old, harness: "codex"}, [])

for {days, turns} <- [{8, ground}, {7, []}, {6, upper}, {4, attic}],
    do: Seed.past!(payments, old, days, turns, root, into: moved)

# Long enough that Show earlier stays through a few presses.
lamps = if name == "laptop", do: "Count the lamps here", else: "Count the lamps there"
Seed.past!(payments, lamps, 9, ground ++ upper ++ attic, root)

# Long enough for a row of quick swipes that goes on while its older messages load.
diary = if name == "laptop", do: "Read the yard diary", else: "Read the pier diary"

days =
  for n <- 1..60,
      do:
        {"What came in on day #{n}?",
         for(
           k <- 1..4,
           do: String.duplicate("Crate #{k} of day #{n} is counted and stands in its row. ", 20)
         )}

Seed.past!(payments, diary, 9, days, root)

if name == "laptop" do
  key =
    {"What makes the key stable?",
     "Build it from the invoice id and the billing period, never from the attempt number."}

  invoices =
    Seed.past!(
      payments,
      "Fix duplicate invoice emails",
      9,
      List.insert_at(talk.(40), 9, key),
      root
    )

  {:ok, _} = Ontic.Threads.pin(invoices)
  Seed.past!(payments, "Refund report off by one cent", 1, talk.(3), root)
  Seed.past!(payments, "Read the old books", 3, wordy, root)

  for n <- 1..22, do: Seed.past!(nil, "Question #{n}", 1, talk.(2), root)

  tree = Path.join(root, "tree")
  File.mkdir_p!(tree)
  {_, 0} = System.cmd("git", ["init", "-q", tree])
  bind = %{worktree: tree, worktree_state: :ready, worktree_branch: "fix/cents"}
  Seed.past!(payments, "Store money as cents", 0, talk.(2), root, bind: bind)

  # Words that hold, begin with or look like the ones search must tell apart.
  for title <- ["Card reader installed", "Stale prices on the sale page"],
      do: Seed.past!(payments, title, 1, talk.(2), root)

  for n <- 1..10, do: Seed.old_worker!("Back up shelf #{n}", "shelf-#{n}", 20)
  Seed.old_worker!("Backstops of the harbour wall", "wall-1", 20)
  Seed.fact!(payments, "Night import", "nothing is paid twice")

  retry = {"What catches a lost payment?", "A backstop runs at ten and sends it again."}

  Seed.past!(payments, "Retry of the evening import", 0, [retry], root,
    calls: [
      {"Bash", %{"command" => "crontab -l", "description" => "List the timers"}, "0 22 * * *"}
    ]
  )

  Seed.live!(payments, "Checkout on narrow screens", "The pay button falls off the screen.")
  load = Seed.live!(payments, "Load test for the sale", "Run the load test until I say stop.")
  # One it opened itself, so its row is a tree.
  from = Ontic.Threads.Starter.agent("Payments PM", "thread:" <> load.id)

  # A stuck one with work below it, whose row holds the count beside its two buttons.
  sync = Seed.past!(payments, "Nightly price sync", 0, [{"Sync the prices.", "Started."}], root)
  from_sync = Ontic.Threads.Starter.agent("Payments PM", "thread:" <> sync.id)
  Seed.live!(payments, "Fetch the rates", "Fetch until I say stop.", by: :owner, bind: from_sync)
  Seed.crash!(sync)

  Seed.live!(payments, "Queue length under load", "Watch the queue until I say stop.",
    by: :owner,
    bind: from
  )

  {:ok, _} = Ontic.Runtime.start_session(Ontic.Agents.get(garden.lead_agent_id), kind: :chat)
else
  for slug <- ["payments-api-pm", "triage-pm", "chief-of-staff"], do: Seed.answers!(slug)
  Seed.live!(garden, "Garden lead", "Plan the beds for spring.")

  fact = Seed.fact!(payments, "Import plan", "daily before the bank opens")

  cites = {"When does the import run?", "The import follows [[#{fact.ref}]] on this machine."}
  Seed.past!(payments, "Payments lead", 1, talk.(4) ++ [cites], root)
  Seed.lines!(payments, "Compare the price lists", root)
  Seed.pull_request!(payments, "Open the new till", root)

  Seed.past!(payments, "Disk space of the copies", 1, talk.(2), root,
    calls: [
      {"Bash", %{"command" => "df -h /copies", "description" => "Check free space"},
       "/dev/sdb1  2.0T  1.7T  300G  85% /copies"},
      {"Read", %{"file_path" => "/srv/payments/copies.toml"}, "1→keep_days = 90"}
    ]
  )

  # Said long before its end, so finding it from the other machine reads back to it.
  keep =
    {"How long do we keep the backups?",
     "Keep the nightly copies for ninety days, then only the monthly one."}

  long =
    for n <- 1..16 do
      parts =
        for k <- 1..14,
            do:
              String.duplicate(
                "Part #{k} of answer #{n} compares the rows with the bank file, line by line. ",
                30
              )

      {"Question #{n} about the bank move?", parts}
    end

  Seed.past!(payments, "Move to the new bank", 5, long, root, step: 420)
  # One thread for each check that opens it, since the page keeps what a visit read.
  for title <- ["Read the bank's books", "Read the depot's books", "Read the shelf lists"],
      do: Seed.past!(payments, title, 3, wordy, root)

  # Three sessions with a store each. The middle one ended before it stored a turn.
  stock =
    for n <- 1..7,
        do:
          {"Question #{n} about the stock?",
           for(k <- 1..5, do: "Shelf #{k} of row #{n} is right.")}

  {before, later} = Enum.split(stock, 4)

  for title <- ["Count the winter stock", "Count the summer stock", "Count the spring stock"] do
    counts = Seed.past!(payments, title, 5, before, root)
    Seed.past!(payments, title, 4, [], root, into: counts)
    Seed.past!(payments, title, 3, later, root, into: counts)
  end

  # So long that one click on a mark does not read back to its first turns.
  logs =
    for n <- 1..12,
        do:
          {"Question #{n} about the logs?", for(k <- 1..70, do: "Log #{k} of day #{n} is right.")}

  Seed.past!(payments, "Read the harbour logs", 3, logs, root)
  Seed.past!(payments, "Backup policy", 6, List.insert_at(talk.(60), 4, keep), root)
  # The same traps on the other side of the link.
  # Its folder has two files that are not committed, one of them from its last turn, for the
  # diff seen from the other machine.
  # It is a worktree beside its repository, and the preview of its branch runs.
  pump = Path.join(root, "pump")
  main = Path.join(root, "pump-main")
  File.mkdir_p!(main)
  {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", main])
  sam = ~w(-c user.name=Sam -c user.email=sam@example.com commit -q --allow-empty -m Start)
  {_, 0} = System.cmd("git", ["-C", main | sam])
  {_, 0} = System.cmd("git", ["-C", main | ~w(worktree add -q -b fix/pump) ++ [pump]])
  File.write!(Path.join(main, ".git/info/exclude"), "bin/\n")
  File.mkdir_p!(Path.join(pump, "bin"))
  File.write!(Path.join(pump, "bin/preview"), "#!/bin/sh\n")
  File.chmod!(Path.join(pump, "bin/preview"), 0o755)
  put.(Ontic.Previews, host: Ontic.Night.Previews)
  Ontic.Night.Previews.put([%{slot: port - Ontic.Previews.port(0), path: pump, state: :ready}])
  valve = Path.join(pump, "valve.md")
  File.write!(valve, "Open it by hand once a month.\n")
  File.write!(Path.join(pump, "tide.md"), "High water is at noon.\n")
  wrote = [{"Write", %{"file_path" => valve, "content" => File.read!(valve)}, "File written."}]
  bind = %{worktree: pump, worktree_state: :ready, worktree_branch: "fix/pump"}
  Seed.past!(payments, "Pump installed", 1, talk.(2), root, bind: bind, calls: wrote)
  Seed.old_worker!("Back door of the depot", "depot-1", 20)

  Seed.live!(payments, "Restore test of the backup", "Restore the backup and compare the rows.")
  Seed.rests_on!(payments, "Opening hours of the shop", root)
  Seed.council!(payments, "A pump for the depot", root)
  Seed.worker_asks!(payments, "Paint for the desk", "paint-1", root)
  Seed.worker_asks!(payments, "Paint for the phone", "paint-2", root)
  Seed.live!(payments, "Tide table for May", "Compare the tables. Think until I say stop.")
end

# Linked only now: a machine makes no PM for a project once it knows the other one's, and here
# each has its own.
# The one that NIGHT_LINE names cannot connect to the other, and reads it over the connection
# that the other one opens.
way =
  if System.get_env("NIGHT_LINE") == name,
    do: %{enabled: false, they_connect: true},
    else: %{ssh_target: "me@" <> other, remote_port: other_port, ssh_key_path: "/dev/null"}

File.write!(
  Path.join(dirs.config, "peers.json"),
  Jason.encode!([Map.merge(way, %{name: other, allowed_domains: ["work", "personal"]})])
)

serve.()
