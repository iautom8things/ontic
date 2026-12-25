defmodule Ontic.Ledger.TransactTest do
  # Ontic.Ledger.transact/4 on probe tables put under the ledger, since facts, nodes and holds arrive
  # with B1.
  use Ontic.DataCase, async: true

  @moduletag :ledger

  import Ontic.Repo.Dialect, only: [current_change_id: 0, query_error: 0]

  alias Ontic.Ledger
  alias Ontic.Ledger.Change

  defmodule Fact do
    use Ontic, :schema

    use Ontic.Ledger.Schema,
      agent_writable: [:excerpt],
      system_only: [:status]

    schema "ledger_probe_facts" do
      field :project_id, Ecto.UUID
      field :status, :string
      field :excerpt, :string
    end
  end

  defmodule Node do
    use Ontic, :schema
    use Ontic.Ledger.Schema, agent_writable: [:name]

    schema "ledger_probe_nodes" do
      field :name, :string
    end
  end

  defmodule Candidate do
    use Ontic, :schema
    use Ontic.Ledger.Schema, agent_writable: [:value]

    schema "ledger_probe_candidates" do
      field :value, :string
    end
  end

  # Records each screen and whether a database transaction was open, and
  # finds the marker SCREEN-ME.
  defmodule FakeSecrets do
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(text, _opts) do
      send(self(), {:screened, Ontic.Repo.in_transaction?()})

      case :binary.matches(text, "SCREEN-ME") do
        [] ->
          :clean

        found ->
          {:found,
           for({start, length} <- found, do: %{kind: "fake", start: start, length: length})}
      end
    end
  end

  setup do
    for table <- ["ledger_probe_facts", "ledger_probe_nodes", "ledger_probe_candidates"] do
      probe_table!(table,
        project_id: :uuid,
        status: :text,
        excerpt: :text,
        name: :text,
        value: :text
      )
    end

    Ontic.TestEnv.put(Ontic.Secrets, impl: FakeSecrets)
    :ok
  end

  defp agent, do: {:agent, Ecto.UUID.generate(), Ecto.UUID.generate(), 3}

  defp setting do
    Repo.one(from o in fragment("(SELECT 1)"), select: type(current_change_id(), Ecto.UUID))
  end

  defp count(table), do: Repo.query!("SELECT count(*) FROM #{table}").rows

  defp insert(schema, attrs), do: Repo.insert(struct!(schema, attrs))

  defp ledgered!(fun) do
    {:ok, {_change, result}} = Ledger.transact({:system, :fixture}, "fixture", fn _ -> fun.() end)
    result
  end

  @tag spec: "ontic.ledger.one_change_per_write"
  test "an agent's call writes one change with its actor, session, turn and reason" do
    {:agent, agent_id, session_id, 3} = actor = agent()

    assert {:ok, {%Change{} = change, %Fact{} = fact}} =
             Ledger.transact(actor, "add Zuri as a triage stakeholder", fn _change ->
               insert(Fact, status: "current", excerpt: "Zuri joins triage")
             end)

    assert [row] = Repo.all(from c in Change, where: c.actor_kind == :agent)
    assert row.id == change.id
    assert row.actor_kind == :agent
    assert row.actor_id == agent_id
    assert row.session_id == session_id
    assert row.turn_seq == 3
    assert row.reason == "add Zuri as a triage stakeholder"
    assert Change.who(row) == "agent:#{agent_id}"
    assert Repo.get!(Fact, fact.id)
  end

  @tag spec: "ontic.ledger.one_change_per_write"
  test "an error from the function leaves no row and no change" do
    assert {:error, :conflict} =
             Ledger.transact({:system, :ops}, "add the poller", fn _change ->
               {:ok, _node} = insert(Node, name: "Salesforce poller")
               {:error, :conflict}
             end)

    assert count("ledger_probe_nodes") == [[0]]
    assert count("changes WHERE reason = 'add the poller'") == [[0]]
  end

  @tag spec: "ontic.ledger.screens_before_transaction"
  test "before: runs after the screen with no transaction open, and its error writes nothing" do
    before = fn answer ->
      fn ->
        assert_received {:screened, false}
        refute Repo.in_transaction?()
        answer
      end
    end

    agent = {:agent, Ecto.UUID.generate(), Ecto.UUID.generate(), 1}
    write = fn _ -> {:ok, Repo.insert!(%Fact{status: "current"})} end

    assert {:error, :enospc} =
             Ledger.transact(agent, "Wrote", write, before: before.({:error, :enospc}))

    assert Repo.all(Fact) == []
    refute Repo.exists?(from c in Change, where: c.reason == "Wrote")

    assert {:ok, {_change, %Fact{}}} =
             Ledger.transact(agent, "Wrote", write, before: before.(:ok))
  end

  @tag spec: "ontic.ledger.screens_before_transaction"
  test "an agent's text with a secret is stored redacted, screened before the transaction opens" do
    assert {:ok, {change, fact}} =
             Ledger.transact(
               agent(),
               "note from the standup",
               fn change -> insert(Fact, status: "current", excerpt: change.texts.excerpt) end,
               texts: %{excerpt: {Fact, :excerpt, "token SCREEN-ME from the standup notes"}}
             )

    assert_received {:screened, false}
    assert Repo.get!(Fact, fact.id).excerpt == "token [redacted] from the standup notes"
    stored = Repo.get!(Change, change.id)
    assert stored.redacted_fields == ["ledger_probe_facts.excerpt"]
    assert stored.unscreened_fields == []
    refute inspect(stored) =~ "SCREEN-ME"
  end

  @tag spec: "ontic.ledger.screens_before_transaction"
  test "archive text with a secret is refused naming the field, with no transaction" do
    changes = count("changes")

    assert {:error, {:archive_text_refused, ["ledger_probe_candidates.value"], :secret_found}} =
             Ledger.transact(
               {:backfill, "run-1"},
               "candidate from the archive",
               fn change -> insert(Candidate, value: change.texts.value) end,
               texts: %{value: {Candidate, :value, "Zuri set the key to SCREEN-ME"}},
               archive: true
             )

    assert_received {:screened, false}
    assert count("ledger_probe_candidates") == [[0]]
    assert count("changes") == changes
  end

  @tag spec: "ontic.ledger.change_id_scoped_to_call"
  test "the change id is scoped to the transaction and cleared on return or raise rollback" do
    assert setting() == nil

    {:ok, {change, inside}} =
      Ledger.transact({:system, :ops}, "a node", fn _change ->
        {:ok, _node} = insert(Node, name: "poller")
        {:ok, setting()}
      end)

    assert inside == change.id
    assert setting() == nil

    assert_raise RuntimeError, "boom", fn ->
      Ledger.transact({:system, :ops}, "rolled back", fn _change ->
        {:ok, _node} = insert(Node, name: "rollback-node")
        raise "boom"
      end)
    end

    assert count("ledger_probe_nodes WHERE name = 'rollback-node'") == [[0]]
    assert setting() == nil
  end

  @tag spec: "ontic.ledger.nesting_refused"
  test "nested transact without within: raises and rolls back; with within: shares the outer change" do
    changes = count("changes")

    assert_raise ArgumentError, ~r/inside another transact/, fn ->
      Ledger.transact({:system, :ops}, "outer", fn _c1 ->
        {:ok, _fact} = insert(Fact, status: "current")
        Ledger.transact({:system, :ops}, "inner", fn _ -> {:ok, :never} end)
      end)
    end

    assert count("ledger_probe_facts") == [[0]]
    assert count("changes") == changes

    project_id = Ecto.UUID.generate()
    fact = ledgered!(fn -> insert(Fact, project_id: project_id, status: "triage") end)

    assert {:ok, {c1, {:ok, {inner, node}}}} =
             Ledger.transact({:system, :ops}, "rename triage", fn c1 ->
               {:ok, _} = fact |> Ecto.Changeset.change(status: "Triage ops") |> Repo.update()

               {:ok,
                Ledger.transact(
                  {:system, :ops},
                  "pending item",
                  fn _ -> insert(Node, name: "review") end,
                  within: c1
                )}
             end)

    assert inner.id == c1.id

    rows =
      Repo.all(
        from r in "change_rows",
          where: r.change_id == type(^c1.id, Ecto.UUID),
          select: {r.table_name, r.row_id}
      )

    assert Enum.sort(rows) ==
             Enum.sort([{"ledger_probe_facts", fact.id}, {"ledger_probe_nodes", node.id}])
  end

  @tag spec: "ontic.ledger.database_refuses_unledgered_writes"
  test "unledgered inserts and append-only DELETEs are refused by the database" do
    {:ok, {_change, fact}} =
      Ledger.transact({:system, :ops}, "a fact", fn _ -> insert(Fact, status: "current") end)

    error = assert_raise query_error(), fn -> insert(Node, name: "poller") end

    assert Exception.message(error) =~
             "ontic: write to ledger_probe_nodes without a change record"

    error = assert_raise query_error(), fn -> ledgered!(fn -> Repo.delete(fact) end) end
    assert Exception.message(error) =~ "ledger_probe_facts is append-only"
    assert Repo.get(Fact, fact.id)
  end

  @tag skip: only(:sqlite)
  @tag spec: "ontic.platform.sqlite_locks"
  test "a transaction lock needs an open transaction, and takes nothing more" do
    for lock <- [
          fn -> Repo.advisory_lock!("a") end,
          fn -> Repo.advisory_shared_lock!("a") end,
          fn -> Repo.advisory_lock_int!(1) end
        ] do
      assert_raise RuntimeError, ~r/needs an open transaction/, lock
      assert {:ok, :ok} = Repo.transaction(lock)
    end
  end

  describe "a session lock" do
    # The Postgres sandbox has one connection, whose own locks never refuse it.
    @describetag skip: only(:sqlite)
    @describetag spec: "ontic.platform.sqlite_locks"

    @busy {:error, :publication_busy}

    # Holds the lock in another process until told to go.
    defp hold!(key, opts \\ []) do
      test = self()

      task =
        Task.async(fn ->
          Repo.with_session_lock(
            key,
            fn ->
              send(test, :held)
              receive(do: (:go -> :released))
            end,
            opts
          )
        end)

      assert_receive :held
      task
    end

    defp release!(task) do
      send(task.pid, :go)
      assert Task.await(task) == :released
    end

    test "keeps others out, and lets go after a return, a raise and a kill" do
      holder = hold!("a")
      assert Repo.with_session_lock("a", fn -> :in end) == @busy
      assert Repo.with_session_lock("a", fn -> :in end, shared: true) == @busy
      assert Repo.with_session_lock("b", fn -> :in end) == :in
      release!(holder)

      assert_raise RuntimeError, "no", fn -> Repo.with_session_lock("a", fn -> raise "no" end) end
      assert other(fn -> Repo.with_session_lock("a", fn -> :in end) end) == :in

      holder = hold!("a")
      Task.shutdown(holder, :brutal_kill)
      assert Repo.with_session_lock("a", fn -> :in end, wait: true) == :in
    end

    test "is shared only among shared holders, until the last one goes" do
      [one, two] = [hold!("a", shared: true), hold!("a", shared: true)]
      release!(one)
      assert Repo.with_session_lock("a", fn -> :in end) == @busy
      assert Repo.with_session_lock("a", fn -> :in end, shared: true) == :in
      assert Repo.with_session_lock("a", fn -> :in end) == @busy
      release!(two)
      assert Repo.with_session_lock("a", fn -> :in end) == :in
    end

    test "waits when asked" do
      for wait <- [true, :infinity] do
        holder = hold!("a")
        waiter = Task.async(fn -> Repo.with_session_lock("a", fn -> :in end, wait: wait) end)
        refute Task.yield(waiter, 100)
        release!(holder)
        assert Task.await(waiter) == :in
      end
    end

    test "is refused to a process that holds it, which keeps others out" do
      for outer <- [false, true], inner <- [false, true], wait <- [false, true] do
        assert Repo.with_session_lock(
                 "a",
                 fn ->
                   assert_raise RuntimeError, ~r/already held here/, fn ->
                     Repo.with_session_lock("a", fn -> :in end, shared: inner, wait: wait)
                   end

                   assert Repo.with_session_lock("b", fn -> :in end) == :in
                   other(fn -> Repo.with_session_lock("a", fn -> :in end) end)
                 end,
                 shared: outer
               ) == @busy

        assert Repo.with_session_lock("a", fn -> :in end) == :in
      end
    end

    test "is refused inside a transaction, and is each async test's own" do
      assert {:ok, _} =
               Repo.transaction(fn ->
                 assert_raise RuntimeError, ~r/"test:.*:a" inside a transaction/, fn ->
                   Repo.with_session_lock("a", fn -> :in end)
                 end
               end)
    end

    defp other(fun), do: fun |> Task.async() |> Task.await()
  end

  @tag spec: "ontic.visibility.agent_text_screened"
  test "the transact boundary screens an agent's declared text and never the owner's" do
    {:ok, {_, _}} =
      Ledger.transact(
        :owner,
        "Owner's note",
        fn change -> insert(Fact, excerpt: change.texts.excerpt) end,
        texts: %{excerpt: {Fact, :excerpt, "SCREEN-ME stays as Owner wrote it"}}
      )

    refute_received {:screened, _}

    assert_raise ArgumentError, ~r/not declared agent-writable/, fn ->
      Ledger.transact(agent(), "status", fn _ -> {:ok, nil} end,
        texts: %{status: {Fact, :status, "x"}}
      )
    end
  end
end
