# Refuse to run beside live systems: no Ontic.Paths root under the real home
# and no configured URL on mcpd's port 7425 (Ontic.TestTripwire).
Ontic.TestTripwire.check!()

# The telemetry of a machine at work, for the tests of linked machines.
Ontic.FleetStub.keep_meters!()

# What killed runs left in the tmp directory.
Ontic.TestTmp.sweep()

# The folders of sessions go straight into this run's own.
File.mkdir_p!(Ontic.TestTmp.run_root())

# Process-scoped config overrides for async tests (Ontic.Env reads this table).
Ontic.TestEnv.init()

# A machine that runs its harnesses without profiles says so in a file under the real home, and
# would drop the made-up personal logins. A test about such a machine sets this itself.
System.put_env("AGENTIC_PROFILELESS", "0")

# Run from inside a session of a real Ontic, every program a test starts would carry that
# session's id, and the reaper would leave it alone as another session's.
System.delete_env("ONTIC_SESSION")

# Runtime sessions use the fixture even on hosts with mcpd installed.
Application.put_env(:ontic, Ontic.Mcpd.Policy,
  tools_path: Path.expand("fixtures/mcpd-policy/tools.json", __DIR__)
)

# The CI tier (mix precommit) runs the untagged tests. make gates-host runs
# :host and :concurrency, make e2e runs e2e: true, and make e2e-agy runs the
# Antigravity tests, tagged e2e: :agy.
#
# assert_receive waits up to 5 s by default, not ExUnit's 100 ms: a message
# that comes ends the wait at once, and under 4-way partitioned runs cold
# module loading or a stub's reply can take longer than 2 s to arrive.
ExUnit.start(exclude: [:host, :concurrency, :e2e], assert_receive_timeout: 5_000)

# Generated tests and doctests can share a line. Use the exact ExUnit test id.
if manifest = System.get_env("ONTIC_GATE_SINGLE") do
  System.delete_env("ONTIC_GATE_SINGLE")

  with {_files, ids} <- ExUnit.Filters.failure_info(manifest),
       [{mod, name}] when is_atom(mod) and is_atom(name) <- MapSet.to_list(ids) do
    ExUnit.configure(only_test_ids: ids, exclude: [])
  else
    _ -> Mix.raise("Cannot rerun the failed test. Expected exactly one test ID in #{manifest}.")
  end
end

# Commit the immutable baseline seeds and default owner once per test DB
# before any sandbox opens. Every async test that calls Ontology.Seeds.run!/0
# or AccountsFixtures.owner_fixture/0 then finds the rows already committed
# and does zero writes or unique-index locks on users_single_owner_index.
# A SQLite build copies them into each test's file instead.
if Application.fetch_env!(:ontic, :db) == :sqlite do
  Ontic.TestPool.template!(:empty, &Ontic.AccountsFixtures.seed_owner!/0)
  Ontic.TestPool.template!(:seeded, &Ontic.Ontology.Seeds.run!/0)
  Ontic.TestPool.seal!()
else
  Ecto.Adapters.SQL.Sandbox.mode(Ontic.Repo, :manual)

  Ecto.Adapters.SQL.Sandbox.unboxed_run(Ontic.Repo, fn ->
    # A hold takes the next number its transaction can see, so two tests at once take the same
    # one. A unique index makes the second wait until the first test ends. A deferred one looks
    # at the commit, which no test reaches. LockWait's databases keep the real index.
    for column <- ~w(n ref), index = "holds_#{column}_index" do
      %{rows: [[deferred?]]} =
        Ontic.Repo.query!("SELECT EXISTS (SELECT FROM pg_constraint WHERE conname = $1)", [index])

      unless deferred? do
        Ontic.Repo.query!("DROP INDEX #{index}")

        Ontic.Repo.query!(
          "ALTER TABLE holds ADD CONSTRAINT #{index} UNIQUE (#{column}) DEFERRABLE INITIALLY DEFERRED"
        )
      end
    end

    Ontic.Ontology.Seeds.run!()
    Ontic.AccountsFixtures.seed_owner!()

    # The note for what is remembered without a project. A test that inserts it holds its
    # place in the unique index until it ends, and every other test that needs it waits.
    # Some tests run `mix test` on this same database, so a second run commits nothing:
    # a test that counts all changes would see it.
    note = %{kind_key: "note", name: "Everywhere", domain: :work}

    unless Ontic.Repo.get_by(Ontic.Ontology.Node, Map.to_list(note)) do
      {:ok, _} =
        Ontic.Ledger.transact({:system, :seed}, "Seeded the shared note", fn _change ->
          {:ok, Ontic.Ontology.insert_node!(note)}
        end)
    end

    # The example suite, for the same reason: every page that starts an experiment reads it.
    {:ok, _} =
      :ontic |> Application.app_dir("priv/evals/example") |> Ontic.Evals.Experiments.suite()
  end)
end

test_root = Ontic.TestTmp.run_root()
ExUnit.after_suite(fn _ -> Ontic.TestTmp.remove(test_root) end)
