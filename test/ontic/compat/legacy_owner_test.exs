Code.require_file("../../../priv/repo/migrations/20261221200000_rename_owner_tag.exs", __DIR__)
Code.require_file("../backfill/backfill_helper.exs", __DIR__)
Code.require_file("../evals/evals_helper.exs", __DIR__)

defmodule Ontic.Compat.LegacyOwnerTest do
  # Rows an older release wrote: they read as the owner's, filters find them,
  # the migration rewrites them once, and no write stores the old spelling.
  # async: false -- the migration takes table locks other tests write under
  use Ontic.DataCase, async: false

  @moduletag :ledger

  import Ontic.Compat.LegacyOwner, only: [by_owner?: 1, ended_by_owner?: 1]
  import Ontic.EvalsHelper, only: [run!: 3, answer!: 2]

  alias Ontic.Compat.LegacyOwner
  alias Ontic.Evals.{Answer, Run}
  alias Ontic.Ledger.Change
  alias Ontic.Look.Version
  alias Ontic.Repo.Migrations.RenameOwnerTag
  alias Ontic.Runtime.{Inbox, Records}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.{Evals, Ledger, Look, Repo, Watches}
  alias OnticWeb.ThreadLive.Thread

  @owner LegacyOwner.old("owner")
  @ended LegacyOwner.old("ended_by_owner")
  @tables ~w(changes turns session_inbox sessions watches eval_answers eval_runs look_versions look_preset_revisions)

  defp stored(table, column, id) do
    Repo.one!(
      from r in table,
        where: r.id == type(^id, Ecto.UUID),
        select: field(r, ^String.to_existing_atom(column))
    )
  end

  # Puts the old spelling where the previous release left it.
  defp age!(table, sets, id) do
    unguarded(table, fn ->
      Repo.update_all(from(r in table, where: r.id == type(^id, Ecto.UUID)), set: sets)
    end)
  end

  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    defp unguarded(_table, fun) do
      %{rows: rows} = Repo.query!("SELECT name FROM sqlite_master WHERE type = 'trigger'")
      for [name] <- rows, do: Repo.query!("DROP TRIGGER #{name}", [], write: true)
      fun.()
      Ontic.Ledger.Triggers.refresh!(Repo)
    end
  else
    # The sandbox never commits, so the ledger's deferred notices are sent first.
    defp unguarded(table, fun) do
      Repo.query!("SET CONSTRAINTS ALL IMMEDIATE")
      Repo.query!("ALTER TABLE #{table} DISABLE TRIGGER USER")
      fun.()
      Repo.query!("ALTER TABLE #{table} ENABLE TRIGGER USER")
    end
  end

  defp snapshot do
    Map.new(@tables, fn table ->
      %{rows: rows} = Repo.query!("SELECT to_jsonb(t) FROM #{table} t ORDER BY id")
      {table, rows}
    end)
  end

  # One of each owner row, as this release writes it: a session the owner
  # wrote in and ended, a Look version and preset revision, an eval answer
  # they marked and an eval run whose session they ended.
  defp owner_rows! do
    s = Ontic.ToolsHelpers.seed!()
    session = Ontic.ToolsHelpers.session!(s.pm, %{turn: 0})
    {:ok, {change, :ok}} = Ledger.transact(:owner, "Edit", fn _ -> {:ok, :ok} end)
    {:ok, {peer, :ok}} = Ledger.transact({:owner, "peer:test"}, "Edit", fn _ -> {:ok, :ok} end)

    # Another actor whose id happens to read like the old tag is not the owner.
    {:ok, {stranger, :ok}} = Ledger.transact({:system, @owner}, "Edit", fn _ -> {:ok, :ok} end)

    {:ok, row} = Inbox.put(session.id, %{message_id: "sent", by: :owner, text: "Hi"})
    :ok = Records.apply!(session, {:turn_started, %{by: :owner, seq: 1, started_at: now()}})
    Inbox.delivered!(row.id)
    {:ok, watch} = Watches.create(session, %{"label" => "Review", "delay_seconds" => 60})
    {:error, :not_live} = Ontic.Runtime.end_session(session.id)
    :ok = Records.end_row!(session, :ended_by_owner, now())

    {:ok, %{version: version}} =
      Look.set(
        :owner,
        [%{"token" => "kind-note", "light" => "oklch(0.56 0.09 348)"}],
        %{"what" => "warmer note", "via" => "look"},
        Look.version()
      )

    {:ok, {_change, revision}} =
      Ledger.transact(:owner, "A preset", fn change ->
        revision =
          %Version{n: version.n, revision: 1, change_id: change.id, who: "owner"}
          |> Map.merge(%{what: "preset", via: "preset", diff: []})
          |> Ecto.put_meta(source: "look_preset_revisions")
          |> Repo.insert!()

        {:ok, revision}
      end)

    Ontic.BackfillHelper.questions!(s.triage, 2)
    run = run!(s.triage, :claude, %{status: :running})
    answer = answer!(run, 1)
    {:ok, _} = Evals.mark(:owner, answer.id, :right)
    Evals.fail!(run, :ended_by_owner)

    %{
      session: session,
      change: change,
      peer: peer,
      stranger: stranger,
      row: row,
      turn: Records.last_turn(session.id),
      watch: watch,
      version: version,
      revision: revision,
      answer: answer,
      run: run
    }
  end

  defp now, do: DateTime.utc_now()

  defp age_all!(t) do
    age!("changes", [actor_kind: @owner, actor_id: @owner], t.change.id)
    age!("changes", [actor_kind: @owner], t.peer.id)
    age!("session_inbox", [by: @owner], t.row.id)
    age!("turns", [by: @owner, stop_reason: @ended], t.turn.id)
    age!("sessions", [end_reason: @ended], t.session.id)
    age!("watches", [end_reason: @ended], t.watch.id)
    age!("look_versions", [who: @owner], t.version.id)
    age!("look_preset_revisions", [who: @owner], t.revision.id)
    age!("eval_answers", [graded_by: @owner], t.answer.id)
    age!("eval_runs", [failure_reason: @ended], t.run.id)
    t
  end

  @tag spec: "ontic.access.req.owner_spellings"
  test "the owner's writes store owner and ended_by_owner" do
    t = owner_rows!()

    assert stored("changes", "actor_kind", t.change.id) == "owner"
    assert stored("changes", "actor_id", t.change.id) == "owner"
    assert stored("changes", "actor_id", t.peer.id) == "peer:test"
    assert stored("session_inbox", "by", t.row.id) == "owner"
    assert stored("turns", "by", t.turn.id) == "owner"
    assert stored("turns", "stop_reason", t.turn.id) == "ended_by_owner"
    assert stored("sessions", "end_reason", t.session.id) == "ended_by_owner"
    assert stored("watches", "end_reason", t.watch.id) == "ended_by_owner"
    assert stored("look_versions", "who", t.version.id) == "owner"
    assert stored("eval_answers", "graded_by", t.answer.id) == "owner"
    assert stored("eval_runs", "failure_reason", t.run.id) == "ended_by_owner"
    assert_raise ArgumentError, fn -> Change.new("Rae", "Edit") end
  end

  @tag spec: "ontic.access.req.owner_spellings"
  test "rows an older release wrote read as the owner's and match the owner's filters" do
    t = age_all!(owner_rows!())

    assert %{actor_kind: :owner} = change = Repo.reload!(t.change)
    assert Change.who(change) == "owner"
    assert %{by: :owner} = row = Repo.reload!(t.row)
    assert %{by: :owner, stop_reason: "ended_by_owner"} = Repo.reload!(t.turn)
    assert Repo.reload!(t.session).end_reason == :ended_by_owner
    assert Repo.reload!(t.watch).end_reason == :ended_by_owner
    assert %Answer{graded_by: :owner} = Repo.reload!(t.answer)
    assert %Run{failure_reason: "ended_by_owner"} = Repo.reload!(t.run)

    # History names the owner, so it draws as You and a preset can coalesce.
    assert %Version{who: "owner"} = Repo.get!(Version, t.version.id)

    assert %Version{who: "owner"} =
             Repo.one!(
               from v in {"look_preset_revisions", Version}, where: v.id == ^t.revision.id
             )

    assert OnticWeb.Live.Look.who(Repo.get!(Version, t.version.id).who) == "You"

    assert Repo.exists?(from r in Turn, where: r.id == ^t.turn.id and by_owner?(r.by))

    assert Repo.exists?(
             from s in Session, where: s.id == ^t.session.id and ended_by_owner?(s.end_reason)
           )

    # The previous release starts a turn for a message this one queued.
    assert %{turn: 1} = Thread.delivered_turn_ref(row)
    age!("session_inbox", [by: "owner"], t.row.id)
    assert %{turn: 1} = Thread.delivered_turn_ref(Repo.reload!(t.row))
    assert %{turn: 1} = Thread.turn_ref(t.session.id, nil, {:sent, "sent"})
    refute Thread.delivered_turn_ref(%{row | by: :peer})
  end

  # A Postgres migration.
  @tag skip: only(:postgres)
  @tag spec: "ontic.access.req.owner_spellings"
  test "the migration renames only the owner's words, keeps the rest of each row, and repeats safely" do
    t = owner_rows!()
    current = snapshot()
    age_all!(t)
    refute snapshot() == current

    history = Repo.aggregate("change_rows", :count)
    assert :ok = RenameOwnerTag.rename(Repo)
    assert snapshot() == current
    assert :ok = RenameOwnerTag.rename(Repo)
    assert snapshot() == current
    assert Repo.aggregate("change_rows", :count) == history

    # Another actor named like the old tag keeps its id.
    assert stored("changes", "actor_kind", t.stranger.id) == "system"
    assert stored("changes", "actor_id", t.stranger.id) == @owner

    # The ledger refuses updates again.
    assert_raise Postgrex.Error, ~r/append-only/, fn ->
      Repo.query!("UPDATE changes SET reason = 'x' WHERE id = $1", [Ecto.UUID.dump!(t.change.id)])
    end
  end

  @tag spec: "ontic.access.req.owner_spellings"
  test "the type casts only what a field holds and never writes the old spelling" do
    by = Turn.__schema__(:type, :by)
    end_reason = Session.__schema__(:type, :end_reason)
    stop = Turn.__schema__(:type, :stop_reason)
    owner = String.to_existing_atom(@owner)
    ended = String.to_existing_atom(@ended)

    assert {:ok, :owner} = Ecto.Type.cast(by, @owner)
    assert {:ok, :owner} = Ecto.Type.cast(by, owner)
    assert {:ok, :ended_by_owner} = Ecto.Type.cast(end_reason, ended)
    refute match?({:ok, _}, Ecto.Type.cast(by, ended))
    refute match?({:ok, _}, Ecto.Type.cast(by, :nobody))
    refute match?({:ok, _}, Ecto.Type.cast(end_reason, owner))
    assert {:ok, "ended_by_owner"} = Ecto.Type.cast(stop, @ended)
    assert {:ok, "end_turn"} = Ecto.Type.cast(stop, "end_turn")
    assert :error = Ecto.Type.cast(stop, ended)

    assert {:ok, "owner"} = Ecto.Type.dump(by, owner)
    assert {:ok, "ended_by_owner"} = Ecto.Type.dump(end_reason, ended)
    assert {:ok, "ended_by_owner"} = Ecto.Type.dump(stop, @ended)
    assert :error = Ecto.Type.dump(stop, ended)

    # A text field renames only its own word.
    assert {:ok, @ended} = Ecto.Type.cast(Version.__schema__(:type, :who), @ended)

    t = owner_rows!()

    t.turn
    |> Ecto.Changeset.change(by: owner, stop_reason: @ended)
    |> Repo.update!()

    assert stored("turns", "by", t.turn.id) == "owner"
    assert stored("turns", "stop_reason", t.turn.id) == "ended_by_owner"
  end

  @tag spec: "ontic.access.req.owner_spellings"
  test "text from a peer, a queued job or a quote reads as the current word" do
    assert LegacyOwner.current(@owner) == "owner"
    assert LegacyOwner.current(@ended) == "ended_by_owner"
    assert LegacyOwner.current("peer") == "peer"
    assert LegacyOwner.current(nil) == nil

    assert {:ok, %{meta: %{by: :owner}}} =
             Ontic.Composer.Chip.new("quote", %{"body" => "Hi", "by" => @owner})
  end
end
