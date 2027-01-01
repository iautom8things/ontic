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
    assert count("changes WHERE reason = 'candidate from the archive'") == [[0]]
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
    assert_raise ArgumentError, ~r/inside another transact/, fn ->
      Ledger.transact({:system, :ops}, "outer", fn _c1 ->
        {:ok, _fact} = insert(Fact, status: "current")
        Ledger.transact({:system, :ops}, "inner", fn _ -> {:ok, :never} end)
      end)
    end

    assert count("ledger_probe_facts") == [[0]]
    assert count("changes WHERE reason IN ('outer', 'inner')") == [[0]]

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

  describe "a VM lock" do
    @describetag spec: "ontic.platform.vm_locks"

    # Holds the lock in a process of its own until told to go.
    defp hold!(key) do
      test = self()

      holder =
        spawn(fn ->
          Process.put(:"$callers", [test])

          Repo.with_vm_lock(key, fn ->
            send(test, {:held, self()})
            receive(do: (:go -> send(test, :released)))
          end)
        end)

      assert_receive {:held, ^holder}
      holder
    end

    defp wait!(key) do
      test = self()
      waiter = Task.async(fn -> Repo.with_vm_lock(key, fn -> send(test, :in) end) end)

      assert Ontic.RuntimeCase.eventually(fn ->
               {:current_stacktrace, stack} = Process.info(waiter.pid, :current_stacktrace)
               Enum.any?(stack, &match?({:global, _, _, _}, &1))
             end)

      waiter
    end

    test "keeps other processes out until its holder is done, and only for its key" do
      holder = hold!("a")
      waiter = wait!("a")
      assert Repo.with_vm_lock("b", fn -> :in end) == :in
      refute_received :in
      send(holder, :go)
      assert_receive :released
      assert Task.await(waiter, 15_000) == :in
    end

    test "is free again once its holder dies or raises" do
      holder = hold!("a")
      waiter = wait!("a")
      Process.exit(holder, :kill)
      assert Task.await(waiter, 15_000) == :in

      assert_raise RuntimeError, "no", fn -> Repo.with_vm_lock("a", fn -> raise "no" end) end
      assert Task.await(Task.async(fn -> Repo.with_vm_lock("a", fn -> :in end) end)) == :in
    end

    test "is refused inside a transaction, and to a process that holds it" do
      assert Repo.with_vm_lock("a", fn ->
               assert_raise RuntimeError, ~r/already held here/, fn ->
                 Repo.with_vm_lock("a", fn -> :in end)
               end

               # Work under the lock may open its own transactions.
               Repo.transaction(fn ->
                 assert_raise RuntimeError, ~r/"test:.*:b" inside a transaction/, fn ->
                   Repo.with_vm_lock("b", fn -> :in end)
                 end
               end)
             end)
    end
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
