# One of the two linked installs the night checks click through. run.cjs starts both:
#
#   mix run --no-start test/browser/night/machine.exs DIR NAME PORT AGENT_PORT OTHER OTHER_AGENT_PORT
#
# Each keeps its database and folders in DIR/NAME. Past threads are Claude transcripts on
# disk, read by the real reader. Live threads run test/browser/night/agent. It prints READY,
# then takes one JSON command per line: {"hold": TITLE, "command": TEXT},
# {"ask": TITLE, "question": TEXT} (and "topic", "impact" and "options" when it has them),
# {"withdraw": TITLE, "hold": REF} or {"holds": true}, and answers each with a JSON line.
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

      {:error, why} ->
        {:error, :offline, inspect(why)}
    end
  end

  @impl true
  def close(_handle), do: :ok

  @impl true
  def req_options(handle, kind) do
    [
      base_url: "http://127.0.0.1:#{handle.port}",
      finch: if(kind == :rpc, do: Ontic.Fleet.Finch, else: Ontic.Fleet.StreamFinch),
      receive_timeout: if(kind == :rpc, do: 10_000, else: 45_000)
    ]
  end

  @impl true
  def handle_message(_message, _handle), do: :unknown
end

put = fn key, value -> Application.put_env(:ontic, key, value) end

merge = fn key, values ->
  put.(key, Keyword.merge(Application.get_env(:ontic, key, []), values))
end

agent = Path.join(__DIR__, "agent")
for harness <- ~w(claude codex agy grok), do: File.ln_s!(agent, Path.join(dirs.shims, harness))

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

merge.(Ontic.Runtime.Launch, shim_dir: dirs.shims, grok: Path.join(dirs.shims, "grok"))
merge.(Ontic.Runtime.Profiles, root: dirs.registry)

put.(Ontic.Harness,
  modules: %{
    claude: Ontic.Harness.Claude,
    codex: Ontic.FakeHarness,
    antigravity: Ontic.FakeHarness,
    grok: Ontic.FakeHarness
  }
)

put.(Ontic.FakeHarness, [])
merge.(Ontic.Paths, Keyword.new(Map.take(dirs, ~w(state config lib logs downloads vault)a)))
merge.(Ontic.Instances.Config, name: name)
merge.(Ontic.Fleet, transport: Ontic.Night.Link)
# One git repository says which of the two leads a project.
hub = Path.join(dir, "leads.git")
{_, 0} = System.cmd("git", ["init", "--quiet", "--bare", hub])
put.(:night_lead_records, hub)
put.(:req_options, [])
put.(:start_background, true)
put.(:home_answered_ms, 2_000)
put.(Ontic.CommandRoutines, [])
put.(Ontic.Bw, impl: Ontic.CompatibilityBwStub)
put.(:change_listener, Ontic.Ledger.Listener)
Application.delete_env(:ontic, Oban)

put.(Oban,
  engine: Oban.Engines.Lite,
  notifier: Oban.Notifiers.PG,
  peer: Oban.Peers.Global,
  prefix: false,
  repo: Ontic.Repo,
  plugins: [],
  queues: [default: 5, delivery: 8, orchestration: 2, fleet: 4, watches: 2]
)

merge.(OnticWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: port],
  server: true,
  url: [host: "localhost", port: port],
  check_origin: false
)

merge.(OnticWeb.AgentEndpoint, http: [ip: {127, 0, 0, 1}, port: agent_port], server: true)

File.mkdir_p!(Path.join(dirs.config, "peers"))
File.write!(Path.join([dirs.config, "peers", other <> ".key"]), "night-check-pair")

File.write!(
  Path.join(dirs.config, "peers.json"),
  Jason.encode!([
    %{
      name: other,
      ssh_target: "me@" <> other,
      remote_port: other_port,
      ssh_key_path: "/dev/null",
      allowed_domains: ["work", "personal"]
    }
  ])
)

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
Ontic.ToolsHelpers.seed!()
Ontic.AccountsFixtures.seed_owner!()

defmodule Ontic.Night.Seed do
  @moduledoc "Threads with content, and what an agent asks during a check."
  import Ecto.Query
  import Ontic.ClaudeTranscript, only: [prompt: 2, result: 3, said: 3, thinks_and_calls: 6]
  alias Ontic.{Agents, Holds, Projects, Repo, Runtime, Threads}
  alias Ontic.Sessions.{Session, Turn}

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

  # What Ontic queued for this machine's leads, and how many sessions there are.
  def run_leads do
    told =
      for row <- Repo.all(from r in Runtime.Inbox.Row, order_by: r.inserted_at),
          row.via == "lead.move",
          session = Repo.get!(Session, row.session_id),
          do: %{thread: session.thread_id, id: row.message_id}

    %{told: told, sessions: Repo.aggregate(Session, :count)}
  end

  # A thread whose session ended: `turns` as {question, answer}, begun `days` ago.
  def past!(project, title, days, turns, root, opts \\ []) do
    {:ok, thread} =
      if project,
        do:
          Threads.create(
            project,
            %{title: title, harness: "claude"},
            Keyword.delete(opts, :calls)
          ),
        else: Threads.create_standalone(%{title: title})

    id = Ecto.UUID.generate()
    started = DateTime.add(DateTime.utc_now(), -days, :day)
    at = &DateTime.add(started, &1, :minute)

    records =
      for {{question, answer}, n} <- Enum.with_index(turns, 1) do
        stamp = DateTime.to_iso8601(at.(n))
        calls = if n == length(turns), do: opts[:calls] || [], else: []
        ran = for {name, input, output} <- calls, do: ran(name, input, output, stamp)
        [prompt(question, stamp), ran, said("m#{n}-#{id}", answer, stamp)]
      end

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
        domain: Ontic.Domains.domain_of({:claude, thread.profile}),
        turn: 0,
        status: :ended,
        end_reason: :idle,
        harness_session_id: id,
        pointer: %{"harness" => "claude", "home" => home, "id" => id, "store" => path},
        started_at: started,
        ended_at: at.(length(turns) + 1)
      })

    for n <- 1..length(turns) do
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
  def old_worker!(title, ref, days) do
    at = DateTime.add(DateTime.utc_now(), -days, :day)

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Add a worker for the night checks", fn _change ->
        {:ok,
         Repo.insert!(%Ontic.Workers.Worker{
           ticket_ref: ref,
           title: title,
           board: "payments",
           repo: "acme/payments-api",
           status: :started,
           stage: :merged,
           started_at: at,
           merged_at: at
         })}
      end)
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

  def live!(project, title, text) do
    {:ok, thread} = Threads.create(project, %{title: title, harness: "codex"})
    {:ok, id} = Runtime.start_session(Agents.get(thread.agent_id), thread_id: thread.id)
    Process.sleep(700)
    Runtime.send_message(id, Ecto.UUID.generate(), text)
    Process.sleep(1500)
    thread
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

  def run(%{"holds" => true}),
    do: %{holds: Map.new(Repo.all(from h in Holds.Hold, select: {h.ref, h.status}))}

  def run(%{"leads" => true}), do: run_leads()

  # The project's lead chats here, and this machine takes the lead or reads who has it.
  def run(%{"lead" => slug, "take" => take}) do
    project = Projects.get_by_slug(slug, as: :owner)
    {:ok, _id} = Runtime.start_session(Agents.get(project.lead_agent_id), [])

    if take,
      do: :ok = Projects.LeadRecord.move(project, nil, nil),
      else: :ok = Projects.LeadRecord.refresh()

    %{ok: true}
  end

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

payments = Seed.project!("Payments API", "payments-api")
garden = Seed.garden!(name, root)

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
  Seed.past!(payments, "Retry of the evening import", 0, [retry], root)

  Seed.live!(payments, "Checkout on narrow screens", "The pay button falls off the screen.")
  Seed.live!(payments, "Load test for the sale", "Run the load test until I say stop.")
  {:ok, _} = Ontic.Runtime.start_session(Ontic.Agents.get(garden.lead_agent_id), kind: :chat)
else
  Seed.live!(garden, "Garden lead", "Plan the beds for spring.")

  fact = Seed.fact!(payments, "Import plan", "daily before the bank opens")

  cites = {"When does the import run?", "The import follows [[#{fact.ref}]] on this machine."}
  Seed.past!(payments, "Payments lead", 1, talk.(4) ++ [cites], root)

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

  Seed.past!(payments, "Backup policy", 6, List.insert_at(talk.(60), 4, keep), root)
  # The same traps on the other side of the link.
  Seed.past!(payments, "Pump installed", 1, talk.(2), root)
  Seed.old_worker!("Back door of the depot", "depot-1", 20)

  Seed.live!(payments, "Restore test of the backup", "Restore the backup and compare the rows.")
end

IO.puts("READY")

for line <- IO.stream(:stdio, :line),
    do:
      line |> Jason.decode!() |> Seed.run() |> Jason.encode!() |> then(&IO.puts("ANSWER " <> &1))

System.halt(0)
