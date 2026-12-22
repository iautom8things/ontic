defmodule Ontic.Ledger.SchemaTest do
  # What Postgres holds for the ledger, checked in the SQL sandbox: the
  # pg_trigger and field declaration checks, append-only history, the grants
  # the migration helper sets, change_rows and the commit notice.
  use Ontic.DataCase, async: true

  @moduletag :ledger

  alias Ontic.Ledger
  alias Ontic.Ledger.{Change, Listener}

  defmodule Probe do
    use Ontic, :schema
    use Ontic.Ledger.Schema, agent_writable: [:title], topics: ["notes"]

    schema "ledger_probe_notes" do
      field :title, :string
      field :notes, :string
      field :tags, {:array, :string}
      field :count, :integer
    end
  end

  defmodule Hold do
    use Ontic, :schema

    use Ontic.Ledger.Schema,
      agent_writable: [:payload],
      system_only: [:status],
      topics: [:project, "attention"]

    schema "ledger_probe_holds" do
      field :project_id, Ecto.UUID
      field :status, :string
      field :payload, :map
    end
  end

  defp probe_table!(table, columns, opts \\ []) do
    Repo.query!("CREATE TABLE #{table} (id uuid PRIMARY KEY, #{columns})")
    for {up, _down} <- Ontic.Ledger.Migration.audit_sql(table, opts), do: Repo.query!(up)
    :ok
  end

  defp change_row!(change_id) do
    Repo.one!(
      from r in "change_rows",
        where: r.change_id == type(^change_id, Ecto.UUID),
        select: %{
          op: r.op,
          table_name: r.table_name,
          row_id: r.row_id,
          old: r.old,
          project_id: type(r.project_id, Ecto.UUID)
        }
    )
  end

  # The payload the commit trigger sends through pg_notify.
  defp raw_notice(change_id) do
    %{rows: [[json]]} =
      Repo.query!("SELECT ontic_change_notice($1::uuid)", [Ecto.UUID.dump!(change_id)])

    Ledger.decode_notice(json)
  end

  defp ledgered!(fun) do
    {:ok, {change, result}} = Ledger.transact({:system, :fixture}, "fixture", fn _ -> fun.() end)
    {change, result}
  end

  @tag spec: "ontic.ledger.audited_tables_carry_triggers"
  @tag spec: "ontic.visibility.agent_text_fields_declared"
  test "audited tables carry both triggers, missing triggers are reported, and all text fields are declared" do
    assert "look_tokens" in Ledger.audited_tables()
    assert "look_versions" in Ledger.audited_tables()
    assert Ledger.check_triggers() == :ok

    Repo.query!("CREATE TABLE ledger_probe_half (id uuid PRIMARY KEY)")
    [require_change | _] = Ontic.Ledger.Migration.audit_sql("ledger_probe_half")
    Repo.query!(elem(require_change, 0))

    assert Ledger.check_triggers(["look_tokens", "ledger_probe_half"]) ==
             {:error, [{"ledger_probe_half", "ontic_change_rows"}]}

    assert Ontic.Ledger.Schema.check_fields([Probe]) ==
             {:error,
              [
                {"ledger_probe_notes", :notes, :undeclared},
                {"ledger_probe_notes", :tags, :undeclared}
              ]}

    assert Ontic.Ledger.Schema.check_fields() == :ok
  end

  @tag spec: "ontic.ledger.history_is_append_only"
  test "changes refuses UPDATE and DELETE" do
    {change, _} = ledgered!(fn -> {:ok, nil} end)

    for sql <- [
          "UPDATE changes SET reason = 'edited' WHERE id = $1",
          "DELETE FROM changes WHERE id = $1"
        ] do
      error =
        assert_raise Postgrex.Error, fn ->
          Ledger.transact({:system, :ops}, "edit history", fn _ ->
            {:ok, Repo.query!(sql, [Ecto.UUID.dump!(change.id)])}
          end)
        end

      assert error.postgres.message =~ "changes is append-only"
    end

    assert Repo.get!(Change, change.id).reason == "fixture"
  end

  @tag spec: "ontic.ledger.app_role_cannot_erase"
  test "under bin/ontic-db-setup's default grants, the ledger's revokes leave ontic_app no way to erase" do
    Repo.query!("""
    DO $$ BEGIN
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'ontic_app') THEN CREATE ROLE ontic_app; END IF;
    END $$
    """)

    # What bin/ontic-db-setup's default privileges give ontic_app on every
    # table the owner creates, then the helper a migration calls.
    Repo.query!(
      "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO ontic_app"
    )

    Repo.query!("CREATE TABLE ledger_probe_history (id uuid PRIMARY KEY)")

    for {up, _} <- Ontic.Ledger.Migration.append_only_sql("ledger_probe_history"),
        do: Repo.query!(up)

    probe_table!("ledger_probe_audited", "name text")

    may = fn table, privilege ->
      Repo.query!("SELECT has_table_privilege('ontic_app', $1, $2)", [table, privilege]).rows
    end

    for privilege <- ["UPDATE", "DELETE", "TRUNCATE"],
        do: assert(may.("ledger_probe_history", privilege) == [[false]])

    for privilege <- ["DELETE", "TRUNCATE"],
        do: assert(may.("ledger_probe_audited", privilege) == [[false]])

    assert may.("ledger_probe_audited", "INSERT") == [[true]]
    assert may.("ledger_probe_audited", "UPDATE") == [[true]]
  end

  @tag spec: "ontic.ledger.change_rows_keep_old_values"
  test "change_rows records null old on insert, old values on update, and omits excluded payload" do
    project_id = Ecto.UUID.generate()

    probe_table!("ledger_probe_holds", "project_id uuid, status text, payload jsonb",
      exclude: [:payload]
    )

    {c1, hold} =
      ledgered!(fn ->
        Repo.insert(%Hold{
          project_id: project_id,
          status: "waiting",
          payload: %{"text" => "Hi Zuri, the poller moved"}
        })
      end)

    assert %{op: "INSERT", table_name: "ledger_probe_holds", old: nil} = change_row!(c1.id)

    {c2, _} =
      ledgered!(fn -> hold |> Ecto.Changeset.change(status: "approved") |> Repo.update() end)

    row = change_row!(c2.id)
    assert row.op == "UPDATE"
    assert row.project_id == project_id
    assert row.old["status"] == "waiting"
    refute Map.has_key?(row.old, "payload")
  end

  @tag spec: "ontic.ledger.broadcast_only_after_commit"
  test "the commit notice names touched tables and projects, and Listener maps them to topics" do
    project_id = Ecto.UUID.generate()
    probe_table!("ledger_probe_holds", "project_id uuid, status text, payload jsonb")
    probe_table!("ledger_probe_notes", "title text, notes text, tags text[], count int")

    {change, _} =
      ledgered!(fn ->
        {:ok, _} = Repo.insert(%Hold{project_id: project_id, status: "waiting"})
        Repo.insert(%Probe{title: "poller"})
      end)

    notice = %{
      change_id: change.id,
      tables: ["ledger_probe_holds", "ledger_probe_notes"],
      project_ids: [project_id]
    }

    assert raw_notice(change.id) == Map.put(notice, :truncated, false)
    assert Ledger.notice(change.id) == notice

    assert Listener.topics(notice, [Hold, Probe]) == [
             "project:#{project_id}",
             "attention",
             "notes"
           ]
  end
end
