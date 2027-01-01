Code.require_file("attention_helper.exs", __DIR__)

defmodule Ontic.AttentionTest do
  # Ontic.Attention's sources, acks, refresh and actions, and status.waiting's
  # tripwires, on the fakes in attention_helper.exs. async: false: the bw
  # implementation, mcpd's poller and home's store are global.
  # async: false -- drives the global Mcpd.Poller, Attention.Store, and Presence singletons
  use Ontic.DataCase, async: false

  @moduletag :attention

  import Ontic.AttentionFakes
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, ctx: 1, use_secrets: 1]

  alias Ontic.{Attention, Ledger, Ontology, Pending, Repo, Tools}
  alias Ontic.Attention.{Ack, Bw, Row, Store}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.{Fact, FactSource, Node, Source}
  alias Ontic.Pending.Item
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Tools.Status

  @nine ~U[2026-12-08 09:00:00.000000Z]

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    fresh_store!()
    seeded = seed!()

    # The seeds open the triage handover's steps; these tests start from an
    # empty queue.
    for item <- Pending.list_open(DateTime.utc_now()),
        do: {:ok, _} = Pending.settle(:owner, item.id)

    {:ok, seeded: seeded}
  end

  defp connect_viewer! do
    :ok =
      Ontic.Presence.handle_event(
        [],
        %{},
        %{
          socket: %Phoenix.LiveView.Socket{
            transport_pid: self(),
            assigns: %{current_scope: %{user: %{}}}
          }
        },
        nil
      )
  end

  defp boards(names) do
    root = Ontic.TestTmp.dir!("boards")
    Map.new(names, &{&1, Path.join(root, &1)})
  end

  defp item!(kind, summary, refs \\ %{}, opts \\ []) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "Raised #{kind}", fn _change ->
        item =
          Repo.insert!(%Item{
            kind: kind,
            summary: summary,
            refs: refs,
            offers: Keyword.get(opts, :offers, []),
            project_id: Keyword.get(opts, :project_id),
            inserted_at: Keyword.get(opts, :at, DateTime.utc_now())
          })

        {:ok, item}
      end)

    item
  end

  defp fact!(seeded, value, review) do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Zuri #{value}",
        project_id: seeded.triage.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: value,
        project_id: seeded.triage.id
      })

    {:ok, {_, fact}} =
      Ledger.transact(:owner, "Set the review for the test", fn _ ->
        {:ok, fact |> Ecto.Changeset.change(review: review) |> Repo.update!()}
      end)

    fact
  end

  defp review(fact), do: Repo.get!(Fact, fact.id).review

  defp kinds(state), do: Enum.map(state.rows, & &1.kind)

  describe "the sources" do
    @tag spec: "ontic.attention.six_sources"
    @tag spec: "ontic.attention.scn.all_sources_render"
    test "one row per waiting thing, a draft's hold, item and card once, and none for unread Slack",
         %{
           seeded: s
         } do
      %{"triage" => triage, "ontic" => ontic} = paths = boards(["triage", "ontic"])

      fake_bw!(%{
        triage => [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])],
        ontic => [ticket("bw-4c1", "check the release", ["human"])]
      })

      session = session!(s.pm, %{turn: 2})

      {:ok, %{hold: ref}} =
        Tools.call(ctx(session), "outbox.draft", %{
          "kind" => "slack_reply",
          "to" => "C0CASETRIAGE",
          "thread_ts" => "1764838800.000100",
          "to_label" => "Zuri Yale",
          "body" => "The poller fix ships Thursday."
        })

      db_card = %{
        "id" => "ap_dbmcp",
        "client" => "claude",
        "hold" => nil,
        "risk" => "normal",
        "title" => "Write to the annex db",
        "mount" => "sql-mcp",
        "tool" => "query",
        "digest" => "sha256:dd44",
        "submitted_at" => "2026-12-04T09:00:00.000000Z"
      }

      draft_card = %{
        "id" => "ap_draft",
        "client" => "ontic",
        "hold" => ref,
        "risk" => "normal",
        "digest" => "sha256:aa"
      }

      mcpd!(
        fn ->
          [
            conversation("C0CASE", "channel", "1765184400.000200"),
            conversation("D0ZURI", "im", "1765184500.000100")
          ]
        end,
        %{cards: fn -> %{"cards" => [db_card, draft_card], "draining" => false} end}
      )

      item!(:report, "Triage PM: filed bw-5t1 for 429 retries")
      session!(s.pm, %{status: :ended, end_reason: :quota, ended_at: DateTime.utc_now()})

      state = Attention.refresh()

      compact = Attention.state(now: state.at, agents: false)
      assert compact == %{state | agents: []}
      assert %DateTime{} = checked_at = state.sources.mcpd.checked_at
      assert Attention.check_times(DateTime.add(state.at, 30)).mcpd == checked_at
      # A note and a labeled ticket ask nothing they can answer in place, so they count nowhere.
      assert state.count == 3
      assert Enum.sort(kinds(state)) == Enum.sort([:card, :draft, :quota])
      assert [%Row{kind: :note}] = state.notes

      assert Enum.sort(for r <- state.flagged, do: r.data.ticket.id) == ["bw-2x8", "bw-4c1"]

      assert [%Row{data: %{card: %{"id" => "ap_draft"}}}] =
               Enum.filter(state.rows, &(&1.kind == :draft))

      refute Enum.any?(state.rows, &match?(%Row{data: %{item: %Item{kind: :hold}}}, &1))
      assert Enum.map(state.agents, & &1.slug) |> Enum.take(2) == ["chief-of-staff", "triage-pm"]
      assert paths |> Map.values() |> Enum.sort() == Enum.sort(list_reads())

      refute_received {:mcpd, :tools_call, %{name: "slack_unreads"}}
    end

    @tag spec: "ontic.attention.six_sources"
    @tag spec: "ontic.attention.scn.unlisted_board_and_label_ignored"
    @tag spec: "ontic.attention.refresh_cadence"
    @tag spec: "ontic.attention.scn.missing_board_skipped"
    test "unlisted boards, unlabeled tickets, and missing board paths are skipped without lighting a lamp" do
      %{"triage" => triage, "ontic" => ontic, "eval-fixture" => scratch} =
        boards(["triage", "ontic", "eval-fixture"])

      gone = Path.join(Ontic.TestTmp.dir!("gone"), "no-such-board")

      fake_bw!(
        %{
          triage => [ticket("bw-7aa", "flaky test", ["bug"])],
          ontic => [ticket("bw-4c1", "check the release", ["human"])],
          scratch => [ticket("ev-1", "fixture", ["needs-owner"])]
        },
        listed: [triage, ontic, gone]
      )

      state = Attention.refresh()

      assert state.sources.bw.status == :ok
      assert Enum.sort(list_reads()) == Enum.sort([triage, ontic])
      refute gone in list_reads()
      refute Keyword.has_key?(Attention.failing(state), :bw)

      assert Enum.map(state.flagged, & &1.data.ticket.id) == ["bw-4c1"]

      assert {:ok, [%{id: "bw-4c1"}]} = Bw.read()
    end
  end

  describe "a ticket for later" do
    @tag spec: "ontic.attention.flagged_list"
    @tag spec: "ontic.attention.scn.flagged_for_later"
    test "a deferred or blocked ticket leaves the list until its day or its blocker comes" do
      %{"triage" => triage} = boards(["triage"])
      mcpd!(fn -> [] end)
      flagged = &Map.merge(ticket(&1, &1, ["needs-owner"]), &2)
      question = %{"comments" => [%{"text" => "Decision request: Keep both?"}]}
      on = &%{"status" => "deferred", "defer_until" => &1}

      tickets = [
        flagged.("bw-now", %{}),
        flagged.("bw-later", Map.merge(on.("2999-01-15"), question)),
        flagged.("bw-came", on.("2026-01-15")),
        flagged.("bw-no-day", %{"status" => "deferred"}),
        flagged.("bw-blocked", %{"blocked_by" => ["bw-first"]}),
        flagged.("bw-asks", Map.put(question, "blocked_by", ["bw-first"]))
      ]

      first = ticket("bw-first", "comes first", [])
      fake_bw!(%{triage => [first | tickets]})
      shown = fn -> Enum.sort(for r <- Attention.refresh().flagged, do: r.data.ticket.id) end

      assert shown.() == ["bw-asks", "bw-came", "bw-no-day", "bw-now"]
      # The tickets page and the source keep them all.
      assert {:ok, all} = Bw.read()
      assert length(all) == 6

      put_tickets(triage, [%{first | "status" => "closed"} | tickets])
      assert "bw-blocked" in shown.()
      refute "bw-later" in shown.()
    end

    @tag spec: "ontic.attention.refresh_cadence"
    test "a new day reads the boards once, also with no page open" do
      %{"triage" => triage} = boards(["triage"])
      mcpd!(fn -> [] end)
      fake_bw!(%{triage => [ticket("bw-1", "count the stock", ["needs-owner"])]})
      Attention.refresh(now: @nine)
      refute Ontic.Presence.connected?()

      assert :ok = Attention.refresh_stale(DateTime.add(@nine, 120))
      assert list_reads() == [triage]

      put_tickets(triage, [ticket("bw-1", "count the stock", [])])
      tomorrow = DateTime.add(@nine, 1, :day)
      assert :ok = Attention.refresh_stale(tomorrow)
      assert list_reads() == [triage, triage]
      assert Attention.state().flagged == []
      assert :ok = Attention.refresh_stale(DateTime.add(tomorrow, 120))
      assert list_reads() == [triage, triage]
    end
  end

  describe "refresh" do
    @tag spec: "ontic.attention.refresh_cadence"
    @tag spec: "ontic.attention.scn.cron_and_mount"
    @tag spec: "ontic.attention.scn.viewer_gates_reads"
    test "prod cron runs every 5 minutes, reads once a day without a viewer, and refreshes only stale sources with one" do
      home = Ontic.TestTmp.dir!("cron-home")
      config = Path.join(home, ".config/ontic")
      File.mkdir_p!(config)
      File.write!(Path.join(config, "secret_key_base"), String.duplicate("k", 64))
      File.write!(Path.join(config, "ontic_app.password"), "app-password-for-tests")
      Ontic.InstanceFixture.write!(home)

      prod = Ontic.InstanceFixture.runtime(home)
      {Oban.Plugins.Cron, cron} = List.keyfind(prod[:ontic][Oban][:plugins], Oban.Plugins.Cron, 0)
      assert {"*/5 * * * *", Ontic.Jobs.AttentionRefresh} in cron[:crontab]

      %{"triage" => triage} = boards(["triage"])
      entry = ticket("bw-2x8", "breaker thresholds", ["needs-owner"])
      fake_bw!(%{triage => [entry]})
      mcpd!(fn -> [] end)
      :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Attention.topic())

      refute Ontic.Presence.connected?()
      # The first check after a start reads, so a linked machine has the tickets.
      for n <- 12..1//-1, do: assert(:ok = Attention.refresh_stale(DateTime.add(@nine, -300 * n)))
      assert_receive {:attention, :changed}
      assert list_reads() == [triage]
      assert Store.get(:bw).checked_at == DateTime.add(@nine, -3600)

      connect_viewer!()

      assert :ok = Attention.refresh_stale(@nine)
      assert Store.get(:bw).checked_at == @nine

      assert :ok = Attention.refresh_stale(DateTime.add(@nine, 60))
      assert list_reads() == [triage]

      # A reread dates the successful check without reloading open pages.
      assert :ok = Attention.refresh_stale(DateTime.add(@nine, 61))
      assert list_reads() == [triage]
      assert Store.get(:bw).checked_at == DateTime.add(@nine, 61)
      refute_received {:attention, :changed}

      put_tickets(triage, [%{entry | "labels" => []}])
      assert :ok = Attention.refresh_stale(DateTime.add(@nine, 122))
      assert list_reads() == [triage, triage]
      assert_receive {:attention, :changed}
      assert :ok = perform_refresh()
      assert DateTime.after?(Store.get(:bw).checked_at, DateTime.add(@nine, 122))
    end

    @tag spec: "ontic.attention.refresh_writes_no_facts"
    @tag spec: "ontic.attention.scn.refresh_reads_people"
    @tag spec: "ontic.attention.scn.failing_refresh_writes_nothing"
    test "a refresh, good or failing, writes no row and starts no session" do
      %{"triage" => triage} = boards(["triage"])
      fake_bw!(%{triage => [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])]})

      mcpd!(fn -> [] end)

      tables = [Fact, FactSource, Node, Source, Change, Session, Ack]
      before = Map.new(tables, &{&1, Repo.aggregate(&1, :count)})

      good = Attention.refresh()
      assert good.sources.bw.status == :ok

      raise_on!(triage)
      failing = Attention.refresh()
      assert {:failing, _} = failing.sources.bw.status

      assert Map.new(tables, &{&1, Repo.aggregate(&1, :count)}) == before
      assert DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor) == []
    end
  end

  describe "a failing source" do
    setup do
      %{"triage" => triage} = boards(["triage"])
      fake_bw!(%{triage => [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])]})

      card = %{
        "id" => "ap_dbmcp",
        "client" => "claude",
        "risk" => "normal",
        "title" => "Write to the annex db",
        "digest" => "sha256:dd44"
      }

      mcpd!(
        fn -> [] end,
        %{cards: fn -> %{"cards" => [card], "draining" => false} end}
      )

      {:ok, triage: triage}
    end

    @tag spec: "ontic.attention.failing_source_lamp"
    @tag spec: "ontic.attention.scn.bw_fails"
    @tag spec: "ontic.attention.scn.lamp_clears"
    test "names itself, disables only its own rows, and clears on the next good check", %{
      triage: triage
    } do
      Attention.refresh(now: @nine)
      raise_on!(triage)
      state = Attention.refresh(now: DateTime.add(@nine, 5, :minute))

      assert [{:bw, _message}] = Attention.failing(state)
      by_kind = Map.new(state.rows ++ state.flagged, &{&1.kind, &1})
      assert Attention.down?(state, by_kind.bw)
      refute Attention.down?(state, by_kind.card)

      Agent.update(Ontic.AttentionFakes.Bw, &Map.put(&1, :raise, []))
      state = Attention.refresh(now: DateTime.add(@nine, 10, :minute))
      assert Attention.failing(state) == []
    end

    @tag spec: "ontic.attention.no_agent"
    test "a failed read of Ontic's own records is a failing source" do
      state = %Attention{sources: %{records: %{status: {:failing, "no such table"}}}}
      assert Attention.failing(state) == [records: "no such table"]
    end

    @tag spec: "ontic.attention.checked_age"
    @tag spec: "ontic.attention.scn.four_minutes"
    @tag spec: "ontic.attention.scn.failing_source_ages"
    @tag spec: "ontic.attention.scn.age_at_minute_boundary"
    test "rows read the minutes since their source's last good check, growing while it fails", %{
      triage: triage
    } do
      Attention.refresh(now: @nine)
      raise_on!(triage)
      Attention.refresh(now: DateTime.add(@nine, 5, :minute))
      Attention.refresh(now: DateTime.add(@nine, 10, :minute))

      assert Store.get(:bw).checked_at == @nine

      assert Attention.checked_ago(@nine, DateTime.add(@nine, -1)) == "checked just now"
      assert Attention.checked_ago(@nine, DateTime.add(@nine, 59)) == "checked just now"
      assert Attention.checked_ago(@nine, DateTime.add(@nine, 60)) == "checked 1 min ago"

      assert Attention.checked_ago(@nine, DateTime.add(@nine, 270, :second)) ==
               "checked 4 min ago"

      assert Attention.checked_ago(Store.get(:bw).checked_at, DateTime.add(@nine, 12, :minute)) ==
               "checked 12 min ago"
    end
  end

  describe "acks" do
    @tag spec: "ontic.attention.acks_through_ledger"
    @tag spec: "ontic.attention.ack_until_newer_marker"
    @tag spec: "ontic.attention.scn.same_marker_stays_settled"
    test "a settled ticket writes one ledger ack as the owner and stays out" do
      %{"triage" => triage} = boards(["triage"])
      fake_bw!(%{triage => [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])]})
      history!(triage, "bw-2x8", "label bw-2x8 +needs-owner", "2026-12-04 08:00")

      assert [%Row{kind: :bw} = row] = Attention.refresh().flagged
      assert {:ok, %Ack{} = ack} = Attention.ack(row)
      assert {ack.kind, ack.key, ack.marker} == {:bw, triage <> "#bw-2x8", row.data.ticket.marker}

      change =
        Repo.one(
          from c in Change,
            join: r in "change_rows",
            on: r.change_id == c.id,
            where: r.table_name == "attention_acks",
            select: c
        )

      assert change.actor_kind == :owner
      refute Enum.any?(Map.values(Map.from_struct(ack)), &(is_binary(&1) and &1 =~ "breaker"))

      assert Attention.refresh().flagged == []
      assert Attention.refresh().flagged == []
    end

    @tag spec: "ontic.attention.ack_until_newer_marker"
    @tag spec: "ontic.attention.scn.bw_comment_then_relabel"
    test "a comment keeps a settled ticket settled; losing and regaining the label brings it back" do
      %{"triage" => triage} = boards(["triage"])
      fake_bw!(%{triage => [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])]})
      history!(triage, "bw-2x8", "label bw-2x8 +needs-owner", "2026-12-04 08:00")
      history!(triage, "bw-2x80", "label bw-2x80 +needs-owner", "2026-12-04 08:30")

      [row] = Attention.refresh().flagged
      {:ok, ack} = Attention.ack(row)
      assert ack.key == Bw.key(triage, "bw-2x8")

      history!(triage, "bw-2x8", "comment bw-2x8 \"thresholds look right\"", "2026-12-04 09:00")
      assert Attention.refresh().flagged == []

      put_tickets(triage, [ticket("bw-2x8", "breaker thresholds", [])])
      history!(triage, "bw-2x8", "label bw-2x8 -needs-owner", "2026-12-04 09:10")
      put_tickets(triage, [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])])
      history!(triage, "bw-2x8", "label bw-2x8 +needs-owner", "2026-12-04 09:20")

      assert [%Row{kind: :bw}] = Attention.refresh().flagged
    end
  end

  describe "thumbs up" do
    @tag spec: "ontic.attention.thumbs_up_scope"
    @tag spec: "ontic.attention.scn.report_confirms"
    @tag spec: "ontic.attention.scn.digest_settles_only"
    @tag spec: "ontic.attention.undo_rule"
    @tag spec: "ontic.attention.scn.thumbs_up_undo"
    test "a report confirms its facts, a digest settles only, and Undo restores only newly confirmed facts",
         %{seeded: s} do
      [a, b, c] = for v <- ~w(alpha beta gamma), do: fact!(s, v, :unreviewed)
      already = fact!(s, "already", :confirmed)
      report = item!(:report, "Triage PM: facts", %{"fact_ids" => [a.id, b.id, already.id]})
      digest = item!(:digest, "Backfill of 412 facts", %{"fact_ids" => [c.id]})

      assert {:ok, %{confirmed: 2, change_id: report_change}} = Attention.thumbs_up(report.id)
      assert {review(a), review(b), review(already)} == {:confirmed, :confirmed, :confirmed}
      assert Pending.get(report.id).status == :settled

      assert :ok = Attention.undo(report_change)
      assert Pending.get(report.id).status == :open
      assert {review(a), review(b), review(already)} == {:unreviewed, :unreviewed, :confirmed}

      assert {:ok, %{confirmed: 0, change_id: digest_change}} = Attention.thumbs_up(digest.id)
      assert review(c) == :unreviewed
      assert Pending.get(digest.id).status == :settled
      assert :ok = Attention.undo(digest_change)
      assert Pending.get(digest.id).status == :open
    end
  end

  describe "status.waiting" do
    @tag spec: "ontic.tools.waiting_counts_own_items"
    @tag spec: "ontic.tools.scn.only_own_items_counted"
    test "counts pending items and holds only, a hold and its own item once", %{seeded: s} do
      session = session!(s.pm, %{turn: 2})
      for n <- 1..4, do: item!(:report, "report #{n}", %{}, project_id: s.triage.id)

      for body <- ["one", "two"] do
        {:ok, _} =
          Tools.call(ctx(session), "outbox.draft", %{
            "kind" => "slack_message",
            "to" => "C0CASE",
            "body" => body
          })
      end

      assert {:ok, %{waiting: 6, by_kind: %{"report" => 4, "hold" => 2}}} =
               Tools.call(ctx(session), "status.waiting", %{})
    end

    @tag spec: "ontic.tools.waiting_counts_own_items"
    @tag spec: "ontic.tools.scn.backlog_at_twenty"
    @tag spec: "ontic.tools.scn.backlog_over_twenty"
    @tag spec: "ontic.attention.backlog_tripwire"
    test "20 items older than 3 days is no backlog; 21 sets the backlog flag with breakdown by kind" do
      old = DateTime.add(@nine, -4, :day)

      for {kind, n} <- [report: 12, conflict: 6, proposal: 2],
          _ <- 1..n,
          do: item!(kind, "#{kind} item", %{}, at: old)

      for _ <- 1..5, do: item!(:report, "young", %{}, at: DateTime.add(@nine, -1, :day))

      at_twenty = Status.waiting(Status.owner(@nine))
      assert {at_twenty.older_than_3_days, at_twenty.backlog} == {20, false}

      item!(:proposal, "proposal item", %{}, at: old)
      waiting = Status.waiting(Status.owner(@nine))
      assert waiting.older_than_3_days == 21
      assert waiting.old_by_kind == %{"report" => 12, "conflict" => 6, "proposal" => 3}
      assert waiting.backlog
    end

    @tag spec: "ontic.tools.waiting_names_uncited_harnesses"
    @tag spec: "ontic.tools.scn.codex_named_uncited"
    test "names each harness with uncited turns and no other", %{seeded: s} do
      codex = session!(s.pm, %{harness: :codex, profile: "work", turn: 0})
      claude = session!(s.pm, %{turn: 0})

      for seq <- 1..2,
          do:
            Repo.insert!(%Turn{
              session_id: codex.id,
              seq: seq,
              by: :owner,
              started_at: @nine,
              uncited: true
            })

      for seq <- 1..5,
          do:
            Repo.insert!(%Turn{
              session_id: claude.id,
              seq: seq,
              by: :owner,
              started_at: @nine,
              cited_refs: ["f-aaaaaaa"]
            })

      assert Status.waiting(Status.owner(DateTime.utc_now())).uncited == %{"codex" => 2}
    end

    @tag spec: "ontic.tools.status_deterministic"
    @tag spec: "ontic.tools.scn.status_calls_repeat"
    test "two calls with one now answer the same and write nothing" do
      for _ <- 1..5, do: item!(:report, "report", %{}, at: DateTime.add(@nine, -1, :day))
      changes = Repo.aggregate(Change, :count)

      assert Status.waiting(Status.owner(@nine)) == Status.waiting(Status.owner(@nine))
      assert Repo.aggregate(Change, :count) == changes
    end
  end

  defp perform_refresh, do: Ontic.Jobs.AttentionRefresh.perform(%Oban.Job{args: %{}})
end
