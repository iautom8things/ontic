# A throwaway Ontic that test/ontic/runtime/restart_test.exs kills and starts again:
#
#   mix run --no-start test/restart/machine.exs DIR work|again
#
# Its database and folders stay in DIR, so the second start finds what the first one left.
# "work" puts five agents in the middle of a turn, prints WORKING, and with a line "mark" on
# stdin marks their login Work and prints MARKED. "again" boots as after an update and prints
# "STATUS {...}" once every agent goes on or stopped. "work" uses nothing newer than what it
# tests, so it also runs from the checkout of an older build.
#
# The stages "orders" and "collect" are in orders.exs beside this file, "swarm" and
# "swarm_again" in swarm.exs, "events" and "events_again" in events.exs.
import Ecto.Query

Code.require_file("orders.exs", __DIR__)
Code.require_file("swarm.exs", __DIR__)
Code.require_file("events.exs", __DIR__)

[dir, stage] = System.argv()

stages =
  Enum.find([Ontic.RestartOrders, Ontic.RestartSwarm, Ontic.RestartEvents], & &1.stage?(stage))

login = {:claude, "personal"}

dirs =
  for d <- ~w(state config lib logs downloads vault registry shims)a,
      into: %{},
      do: {d, Path.join(dir, to_string(d))}

for {_, path} <- dirs, do: File.mkdir_p!(path)
Ontic.TestEnv.init()
Logger.configure(level: :error)

put = fn key, value -> Application.put_env(:ontic, key, value) end

merge = fn key, values ->
  put.(key, Keyword.merge(Application.get_env(:ontic, key, []), values))
end

fake = Path.expand("test/support/fake_harness/fake_harness")

for harness <- ~w(claude codex agy grok) do
  link = Path.join(dirs.shims, harness)
  File.rm(link)
  File.ln_s!(fake, link)
end

for harness <- ~w(claude codex grok) do
  path = Path.join([dirs.registry, "#{harness}-profiles", "config.json"])
  File.mkdir_p!(Path.dirname(path))

  profiles =
    for name <- ~w(work personal), into: %{} do
      {name, %{"config_dir" => Path.join([dir, "homes", "#{harness}-#{name}"]), "env" => %{}}}
    end

  File.write!(path, Jason.encode!(%{"profiles" => profiles}))
end

merge.(Ontic.Runtime.Launch, shim_dir: dirs.shims, grok: Path.join(dirs.shims, "grok"))
merge.(Ontic.Runtime.Profiles, root: dirs.registry)

put.(Ontic.Harness,
  modules: Map.new(~w(claude codex antigravity grok)a, &{&1, Ontic.FakeHarness})
)

put.(Ontic.FakeHarness, resumable: System.get_env("RESTART_RESUMABLE") != "false")
merge.(Ontic.Paths, Keyword.new(Map.take(dirs, ~w(state config lib logs downloads vault)a)))
put.(:start_background, true)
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
  queues: if(stages, do: stages.queues(), else: [default: 5])
)

if stages, do: stages.config(dir)

# Port 0: the system gives each a free one as it opens it.
for endpoint <- [OnticWeb.Endpoint, OnticWeb.AgentEndpoint],
    do: merge.(endpoint, http: [ip: {127, 0, 0, 1}, port: 0], server: true)

db =
  Ontic.Repo.config()
  |> Keyword.merge(database: Path.join(dir, "ontic.db"), pool: Ontic.Repo.Pool, pool_size: 5)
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
  if stages, do: stages.pass_time(stage)
  Supervisor.stop(repo)
end
|> Task.async()
|> Task.await(:infinity)

{:ok, _} = Application.ensure_all_started(:ontic)

alias Ontic.{Domains, Projects, Repo, Runtime, Threads}
alias Ontic.Sessions.{Session, Turn}

until = fn until, fun, n ->
  cond do
    result = fun.() -> result
    n == 0 -> raise "waited too long"
    true -> Process.sleep(100) && until.(until, fun, n - 1)
  end
end

if stages, do: stages.run(stage, dir)

if stage == "work" do
  Ontic.ToolsHelpers.seed!()
  {harness, profile} = login
  {:ok, _} = Domains.set_profile_domain(:owner, login, :personal)
  {:ok, project} = Projects.create(:owner, %{name: "Garden", slug: "garden", domain: :personal})
  {:ok, _} = Projects.Lead.ensure(:owner, project)
  project = Projects.get_by_slug("garden", as: :owner)

  for n <- 1..5 do
    {:ok, thread} =
      Threads.create(project, %{title: "Bed #{n}", harness: harness, profile: profile})

    {:ok, id} = Runtime.start_session(thread.agent_id, thread_id: thread.id)
    :ok = Runtime.send_message(id, Ecto.UUID.generate(), "Dig bed #{n}.\n!tool Bash dig\n!hang")
  end

  until.(
    until,
    fn ->
      Repo.aggregate(from(t in Turn, where: is_nil(t.ended_at)), :count) == 5 and
        Repo.aggregate(from(s in Session, where: not is_nil(s.harness_session_id)), :count) == 5
    end,
    300
  )

  IO.puts("WORKING")

  if IO.gets("") == "mark\n" do
    {:ok, _} = Domains.set_profile_domain(:owner, login, :work)
    IO.puts("MARKED")
  end

  Process.sleep(:infinity)
else
  report = Ontic.Runtime.Recovery.Report
  until.(until, fn -> Runtime.Recovery.ready?() end, 300)

  status =
    until.(
      until,
      fn ->
        status = report.status()
        if status.waiting == 0, do: status
      end,
      300
    )

  rows = Repo.all(from s in Session, where: not is_nil(s.thread_id), order_by: s.inserted_at)

  sessions =
    for row <- rows,
        do: %{id: row.id, thread: row.thread_id, status: row.status, end_reason: row.end_reason}

  IO.puts("STATUS " <> Jason.encode!(Map.put(status, :sessions, sessions)))
  System.halt(0)
end
