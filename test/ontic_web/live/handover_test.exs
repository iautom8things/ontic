Code.require_file("../../ontic/backfill/backfill_helper.exs", __DIR__)

defmodule OnticWeb.HandoverTest do
  # The Handover tab's E2 rows (ontic.handover): Proposed sources, the start
  # rule, Backfill, Digest, the missed question and ?item=. async: false:
  # the tests share triage's Downloads and archive dirs, swap app env for the
  # fakes, run sessions on the fake harness, and the old-fleet test puts fake
  # ssh, rsync, relay and agents first on PATH. Oban runs in manual mode.
  # async: false -- mutates OS PATH and exercises global triage backfill/evals
  use OnticWeb.ConnCase, async: false

  @moduletag :web_threads
  use Oban.Testing, repo: Ontic.Repo

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [put_env: 2, seed!: 0]

  alias Ontic.{Backfill, FakeHarness, Handover, Ontology, Paths, Pending, Repo}
  alias Ontic.{Runtime, Sources}
  alias Ontic.Backfill.{Chunk, Digest, Run}
  alias Ontic.Evals.Question
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.Source
  alias Ontic.Runtime.Inbox
  alias OnticWeb.{HandoverComponents, ObjectComponents}
  alias OnticWeb.ProjectLive.Handover, as: HandoverTab

  setup :register_and_log_in_owner

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = seed!()

    for dir <- [Paths.downloads_dir(), Paths.archive_dir("triage")] do
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
    end

    on_exit(fn -> File.rm_rf(Paths.archive_dir("triage")) end)

    room!()
    put_env(Ontic.Backfill, extractor: Ontic.BackfillHelper.FakeExtractor)
    put_env(Ontic.BackfillHelper.FakeExtractor, test: self())

    %{triage: seeded.triage, pm: seeded.pm}
  end

  ## Helpers

  @three [
    %{
      "kind" => "slack",
      "name" => "#support-triage",
      "id" => "C07TRIAGE",
      "reason" => "named in 31 typed turns"
    },
    %{"kind" => "jira", "name" => "Support triage open", "reason" => "Every ask Zuri filed"},
    %{"kind" => "bw", "name" => "triage", "reason" => "The PM's tickets"}
  ]

  defp tab(conn, query \\ "") do
    {:ok, view, _html} = live(conn, "/projects/triage?tab=handover" <> query)
    render_async(view)
    view
  end

  @tag spec: ["ontic.platform.stalled_read_shown", "ontic.platform.reads_never_stall"]
  test "mount and refresh keep answering while Downloads waits", %{conn: conn} do
    parent = self()

    put_env(OnticWeb.ProjectLive,
      downloads_fn: fn ->
        send(parent, {:checking_downloads, self()})

        receive do
          {:finish_downloads, result} -> result
        end
      end
    )

    # Downloads answers only when told to, so a page that waited for it would never come.
    {:ok, view, _html} = live(conn, "/projects/triage?tab=handover")
    assert_receive {:checking_downloads, first}
    assert has_element?(view, "#downloads-pending")
    refute has_element?(view, "#downloads-empty")

    send(first, {:finish_downloads, {:error, "Could not read Downloads: no answer within 5 s."}})
    render_async(view)

    assert has_element?(
             view,
             "#downloads-error",
             "Could not read Downloads: no answer within 5 s."
           )

    refute has_element?(view, "#downloads-empty")

    view |> element("#downloads-refresh") |> render_click()
    assert_receive {:checking_downloads, second}
    assert has_element?(view, "#downloads-pending")

    send(second, {:finish_downloads, {:ok, []}})
    render_async(view)
    assert has_element?(view, "#downloads-empty")
    refute has_element?(view, "#downloads-error")
  end

  defp pm_actor(pm) do
    session = Ontic.ToolsHelpers.session!(pm)
    {:agent, pm.id, session.id, 1}
  end

  defp propose!(triage, pm, sources \\ nil) do
    {:ok, list} = Sources.propose_list(pm_actor(pm), triage, sources || three!())
    list
  end

  # The three with a real bw board in tmp as the bw source.
  defp three! do
    board = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("handover"), "triage"))
    List.update_at(@three, 2, &Map.put(&1, "name", board))
  end

  defp count(schema), do: Repo.aggregate(schema, :count)

  defp ids_in_order(html, prefix) do
    Regex.scan(~r/<li[^>]* id="(#{prefix}[a-z0-9-]+)"/, html)
    |> Enum.map(&List.last/1)
    |> Enum.uniq()
  end

  # The listener's broadcast after a commit, which the sandbox never sends it.
  defp deliver(project_id) do
    Ontic.Ledger.Listener.publish(%{
      change_id: Ecto.UUID.generate(),
      tables: ["backfill_chunks"],
      project_ids: [project_id]
    })
  end

  defp wait(fun, ms \\ 5_000), do: assert(Ontic.RuntimeCase.eventually(fun, ms))

  defp local(time) do
    zone = Ontic.Ops.LocalZone

    DateTime.utc_now()
    |> DateTime.shift_zone!(zone.name(), zone)
    |> DateTime.to_date()
    |> DateTime.new!(time, zone.name(), zone)
    |> DateTime.shift_zone!("Etc/UTC")
    |> Map.put(:microsecond, {0, 6})
  end

  defp stop_sessions do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor),
        do: DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
  end

  ## Rows

  describe "the seven rows" do
    @tag spec: ["ontic.handover.rows_in_order", "ontic.handover.scn.rows_render_in_order"]
    test "render in order with a lamp each; waiting steps are dashed and say what they wait for",
         %{conn: conn} do
      view = tab(conn)
      html = render(view)

      assert ids_in_order(html, "hs-") == HandoverTab.steps()
      assert hd(HandoverTab.steps()) == "hs-questions"
      assert List.last(HandoverTab.steps()) == "hs-missed"

      for step <- HandoverTab.steps(), do: assert(has_element?(view, "##{step}-lamp"))

      assert has_element?(view, "#hs-questions-lamp", "Your call")
      assert has_element?(view, "#hs-archive-lamp", "Your call")

      for step <- ~w(hs-sources hs-backfill hs-digest hs-acceptance) do
        assert has_element?(view, "##{step}[data-state=waiting]")
        assert has_element?(view, "##{step}-lamp", "Not yet")
      end

      assert has_element?(
               view,
               "#backfill-missing",
               "Best with your 10 questions saved. 0 of 10 are written."
             )

      assert has_element?(view, "#backfill-missing", "Best with an approved source list.")
      assert has_element?(view, "#start-backfill:not([disabled])", "Start backfill")
      assert has_element?(view, "#hs-digest", "The digest shows here when the backfill is done.")
      assert has_element?(view, "#hs-acceptance", "Save your questions first.")
    end
  end

  ## Proposed sources

  describe "Proposed sources" do
    @tag spec: [
           "ontic.handover.sources_approved_once",
           "ontic.handover.scn.approve_list",
           "ontic.handover.scn.sources_before_proposal"
         ]
    test "Approve list records one approval by the owner that settles the item; a second tab writes nothing",
         %{conn: conn, triage: triage, pm: pm} do
      three = three!()
      list = propose!(triage, pm, three)
      first = tab(conn)
      second = tab(conn)

      for {source, i} <- Enum.with_index(three) do
        assert has_element?(first, "#source-line-#{i}", source["name"])

        assert has_element?(
                 first,
                 "#source-line-#{i}",
                 HandoverComponents.kind_label(source["kind"])
               )

        assert has_element?(first, "#source-line-#{i}", source["reason"])
      end

      before = count(Change)
      first |> element("#approve-sources") |> render_click()
      render_async(first, 5_000)

      assert [change] = Repo.all(from c in Change, where: c.actor_kind == :owner)
      assert change.reason =~ "Approved the source list"
      assert count(Change) == before + 1

      item = Pending.get(list.item_id)
      assert item.status == :settled
      assert item.settled_change_id == change.id
      assert Sources.approved_list(triage).id == list.id
      assert has_element?(first, "#toast-info", "Approved 3 sources.")
      refute has_element?(first, "#hs-toast-undo")
      refute has_element?(first, "#fact-toast-undo")

      second |> element("#approve-sources") |> render_click()
      assert count(Change) == before + 1
      assert has_element?(second, "#toast-info", "Already approved. Nothing changed.")
      refute has_element?(second, "#hs-toast-undo")
    end
  end

  ## The start rule

  describe "the start rule" do
    @tag spec: [
           "ontic.handover.second_step_starts_run",
           "ontic.handover.scn.approval_second_starts_run",
           "ontic.handover.scn.waiting_names_missing",
           "ontic.handover.scn.save_second_starts_run"
         ]
    test "with the questions saved, approving starts the one run, which reads, then runs",
         %{conn: conn, triage: triage, pm: pm} do
      archive!(triage, for(n <- 1..4, do: record(n, "turn #{n} about the poller")))
      questions!(triage)
      propose!(triage, pm)
      view = tab(conn)

      assert has_element?(
               view,
               "#sources-next",
               "Approving starts the backfill."
             )

      refute Repo.exists?(Run)
      view |> element("#approve-sources") |> render_click()

      assert count(Run) == 1
      assert [_start] = all_enqueued(worker: Ontic.Jobs.Backfill.Start)
      assert has_element?(view, "#hs-backfill-lamp", ~r/Reading\s+00:\d\d/)
      assert has_element?(view, "#hs-sources-lamp", "Done")

      Oban.drain_queue(queue: :default)
      deliver(triage.id)
      # The clock runs on while a busy machine works, so any second counts.
      wait(fn -> has_element?(view, "#hs-backfill-lamp", ~r/Running\s+00:\d\d/) end)
    end
  end

  ## Backfill

  describe "the Backfill row" do
    @tag spec: [
           "ontic.handover.backfill_row_states",
           "ontic.handover.scn.running_counts",
           "ontic.handover.scn.run_done"
         ]
    test "Running reads the elapsed time from the passed-in now, and a landed job moves its count",
         %{conn: conn, triage: triage} do
      now = ~U[2026-12-05 09:30:00Z]

      lamp =
        render_component(&HandoverComponents.running_lamp/1,
          started_at: DateTime.add(now, -(12 * 60 + 4)),
          now: now
        )

      assert lamp =~ ~r/Running\s*<span[^>]*>12:04<\/span>/

      run = run!(triage)

      chunks =
        for n <- 0..59,
            do: chunk!(run, :archive, n, [], %{status: if(n < 14, do: :done, else: :running)})

      chunk!(run, :slack, 0, [], %{target: "#support-triage", record_count: 220})

      view = tab(conn)
      assert has_element?(view, "#hs-backfill-lamp", "Running")
      assert has_element?(view, "#backfill-count-archive", "14 of 60 parts read")

      status!(Enum.at(chunks, 14), :done)
      deliver(triage.id)

      wait(fn -> has_element?(view, "#backfill-count-archive", "15 of 60 parts read") end)
    end

    @tag spec: [
           "ontic.handover.unlisted_board_add_and_retry",
           "ontic.handover.scn.add_board_and_retry",
           "ontic.handover.scn.no_board_failed",
           "ontic.handover.scn.failed_job_retry"
         ]
    test "a bw job that failed on a board off the list offers Add board and retry, which adds it and runs the job again",
         %{conn: conn, triage: triage, pm: pm} do
      dir = Ontic.TestTmp.dir!("handover-boards")
      board = Ontic.TestTmp.board!(Path.join(dir, "support_desk"))
      put_env(Ontic.Bw, boards: [Path.join(dir, "triage-board")])

      slack = hd(@three)
      bw = %{"kind" => "bw", "name" => board, "reason" => "The PM's tickets"}
      {:ok, _list} = Sources.approve_list(:owner, propose!(triage, pm, [slack, bw]).id)

      run = run!(triage)

      failed =
        chunk!(run, :bw, 0, [], %{
          target: board,
          status: :failed,
          reason: "#{board} is not on the board list.",
          updated_at: local(~T[09:44:00])
        })

      other =
        chunk!(run, :slack, 0, [], %{
          target: "#support-triage",
          status: :failed,
          reason: "mcpd did not answer"
        })

      view = tab(conn)

      assert has_element?(
               view,
               "#failed-#{failed.id}",
               "Failed at 9:44\u00A0AM: this board is not on the board list."
             )

      assert has_element?(
               view,
               "#add-board-#{failed.id}[aria-label='Add board and retry']",
               "Add board"
             )

      refute has_element?(view, "#retry-#{failed.id}")
      assert has_element?(view, "#retry-#{other.id}")
      refute has_element?(view, "#add-board-#{other.id}")
      assert has_element?(view, "#hs-sources-lamp", "Your call")
      assert has_element?(view, "#source-unlisted-1 #source-add-board-1")
      refute has_element?(view, "#source-unlisted-0")

      view |> element("#source-add-board-1") |> render_click()

      assert board in Ontic.Bw.boards()
      assert_enqueued(worker: Ontic.Jobs.Backfill.BwBoard, args: %{"chunk_id" => failed.id})
      assert [_one] = all_enqueued(queue: :backfill)
      refute has_element?(view, "#failed-#{failed.id}")
      refute has_element?(view, "#source-unlisted-1")
      assert has_element?(view, "#hs-sources-lamp", "Done")
      assert has_element?(view, "#retry-#{other.id}")
      assert has_element?(view, "#hs-backfill-lamp", "Running")
    end

    @tag spec: [
           "ontic.handover.backfill_row_states",
           "ontic.handover.scn.start_reads_then_retry",
           "ontic.backfill.start_runs_as_job"
         ]
    test "the row reads the archive's size while the start job reads, across a reload, and Retry starts a failed start again",
         %{conn: conn, triage: triage} do
      archive = archive!(triage, for(n <- 1..4, do: record(n, "turn #{n} about the poller")))
      size = OnticWeb.ProjectComponents.size(Enum.sum_by(archive.files, & &1.size))
      questions!(triage)
      approved_sources!(triage)
      {:ok, run} = Backfill.start(triage)

      for view <- [tab(conn), tab(conn)] do
        assert has_element?(view, "#hs-backfill-lamp", "Reading")
        assert has_element?(view, "#backfill-reading", "Reading the archive (#{size})")
        assert :sys.get_state(view.pid).socket.assigns.hs_tick
      end

      view = tab(conn)
      [file] = archive.files
      File.rm!(file.path)
      assert %{cancelled: 1} = Oban.drain_queue(queue: :default)
      deliver(triage.id)

      wait(fn -> has_element?(view, "#backfill-error", "The backfill did not start.") end)
      assert has_element?(view, "#backfill-error", Path.basename(file.path))
      assert has_element?(view, "#hs-backfill-lamp", "Your call")

      view |> element("#start-backfill", "Retry") |> render_click()

      assert %Run{status: :starting} = Repo.reload!(run)
      assert [_new] = all_enqueued(worker: Ontic.Jobs.Backfill.Start)
      assert has_element?(view, "#hs-backfill-lamp", "Reading")
      refute has_element?(view, "#backfill-error")
    end
  end

  ## Digest

  describe "the Digest row" do
    setup %{triage: triage} do
      Ontology.Seeds.run!()

      {:ok, _} =
        Ontology.propose_link_kind(:owner, %{
          key: "poll_interval",
          label: "poll interval",
          from_kinds: ["decision", "project"],
          object: :value,
          cardinality: :one
        })

      {:ok, poller} =
        Ontology.create_node(:owner, %{
          kind: :decision,
          name: "Salesforce poller",
          project_id: triage.id
        })

      slack = %{
        kind: :slack_message,
        locator: %{channel: "C07TRIAGE", ts: "1.1"},
        title: "#support-triage"
      }

      note = fn text, sources ->
        {:ok, %{fact: f}} =
          Ontology.assert({:system, :backfill}, %{
            subject_id: poller.id,
            predicate: "note",
            value: text,
            project_id: triage.id,
            sources: sources
          })

        f
      end

      facts = [
        note.("One", [slack]),
        note.("Two", [slack]),
        note.("Three", []),
        note.("Four", [])
      ]

      {:ok, release} =
        Ontology.create_node(:owner, %{kind: :decision, name: "Release", project_id: triage.id})

      for value <- ["Dec 12", "Dec 19"] do
        {:ok, _} =
          Ontology.assert({:system, :backfill}, %{
            subject_id: release.id,
            predicate: "poll_interval",
            value: value,
            project_id: triage.id,
            valid_from: ~U[2026-11-01 09:00:00.000000Z]
          })
      end

      run = run!(triage)
      {:ok, item} = Digest.consolidate(run)
      source = Repo.one!(from s in Source, where: s.title == "#support-triage")

      %{facts: facts, item: item, source: source, poller: poller, release: release}
    end

    @tag spec: "ontic.handover.digest_merges"
    test "Merge folds a proposed pair with Undo, and Keep separate keeps a pair apart for good",
         ctx do
      [a, b | _] = ctx.facts

      {:ok, pollers} =
        Ontology.create_node(:owner, %{
          kind: :decision,
          name: "Salesforce pollers",
          project_id: ctx.triage.id
        })

      Ontic.Ledger.transact(:owner, "Give the digest proposed pairs", fn _change ->
        refs =
          Map.merge(ctx.item.refs, %{
            "node_merges" => [
              [ctx.poller.id, pollers.id, 0.93],
              [ctx.poller.id, ctx.release.id, 0.41]
            ],
            "near_duplicates" => [[a.id, b.id, 0.92]]
          })

        {:ok, Repo.update!(Ecto.Changeset.change(ctx.item, refs: refs))}
      end)

      view = tab(ctx.conn)
      merge = "#digest-merge-node-#{ctx.poller.id}-#{pollers.id}"
      assert has_element?(view, merge, "Merge")

      view |> element(merge) |> render_click()

      assert has_element?(
               view,
               "#hs-toast-text",
               "Merged Salesforce pollers into Salesforce poller."
             )

      refute has_element?(view, merge)
      assert %{retired_at: %DateTime{}} = Repo.reload!(pollers)

      view |> element("#hs-toast-undo") |> render_click()
      assert %{retired_at: nil, merged_into_id: nil} = Repo.reload!(pollers)
      assert has_element?(view, merge)

      not_same = "#digest-not-same-#{ctx.poller.id}-#{ctx.release.id}"
      assert has_element?(view, not_same, "Keep separate")
      view |> element(not_same) |> render_click()
      refute has_element?(view, not_same)
      refute has_element?(view, "#hs-toast-undo")
      assert count(Ontic.Ontology.MergeRejection) == 1

      view |> element("#digest-merge-fact-#{a.id}-#{b.id}") |> render_click()
      assert %{status: :replaced, end_reason: :merged} = Repo.reload!(b)
      assert has_element?(view, "#hs-toast-undo")
    end

    @tag spec: "ontic.handover.digest_merges"
    test "a project's own thing stays, though the other one is older", ctx do
      own = ctx.triage.node_id

      # An id from before the project.
      loose = %Ontology.Node{
        id: "018f0000-0000-7000-8000-000000000001",
        kind_key: "project",
        name: "triage-app",
        name_key: "triage-app",
        domain: ctx.triage.domain,
        home_instance_id: Ontic.Instances.local!().id
      }

      Ontic.Ledger.transact(:owner, "Give the digest a proposed pair", fn _change ->
        Repo.insert!(loose)
        refs = Map.put(ctx.item.refs, "node_merges", [[loose.id, own, 0.8]])
        {:ok, Repo.update!(Ecto.Changeset.change(ctx.item, refs: refs))}
      end)

      view = tab(ctx.conn)
      view |> element("#digest-merge-node-#{own}-#{loose.id}") |> render_click()
      assert %{merged_into_id: ^own} = Repo.get!(Ontology.Node, loose.id)
      assert %{retired_at: nil} = Repo.get!(Ontology.Node, own)
    end

    @tag spec: [
           "ontic.handover.digest_links_and_settles",
           "ontic.handover.scn.digest_filter_links",
           "ontic.web.shell.req.lamps"
         ]
    test "each count links to its filter, which lists exactly what it counts", ctx do
      view = tab(ctx.conn)
      assert has_element?(view, "#hs-digest-lamp", "Your call")

      stats = OnticWeb.ProjectLive.Facts.stats(ctx.triage)
      assert stats["unreviewed"] == 4
      assert stats["conflict"] == 2

      links = [
        {"#digest-review-unreviewed", "/projects/triage?review=unreviewed", 4},
        {"#digest-review-conflict", "/projects/triage?review=conflict", 2},
        {"#digest-source-#{ctx.source.id}", "/projects/triage?source=#{ctx.source.id}", 2}
      ]

      for {selector, href, n} <- links do
        # The count sits in its own quiet badge, apart from its label.
        assert has_element?(
                 view,
                 "#{selector}[href='#{href}'] [data-tone=quiet]",
                 Integer.to_string(n)
               )

        view |> element(selector) |> render_click()
        assert_patch(view, href)
        render_async(view)

        assert view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("#review-rows [id^=fact-row-]")
               |> Enum.count() == n

        render_patch(view, "/projects/triage?tab=handover")
        render_async(view)
      end
    end

    @tag spec: [
           "ontic.handover.digest_links_and_settles",
           "ontic.handover.scn.digest_thumbs_up_confirms_nothing",
           "ontic.handover.scn.undo_after_retry"
         ]
    test "Thumbs up settles the digest alone, says so, confirms no fact, and Undo opens it again",
         ctx do
      view = tab(ctx.conn)

      assert has_element?(
               view,
               "#hs-digest",
               "A thumbs up clears this digest but confirms none of its facts."
             )

      assert has_element?(view, "#digest-thumbs-up[data-kind=turn]")

      view |> element("#digest-thumbs-up") |> render_click()

      item = Pending.get(ctx.item.id)
      assert item.status == :settled
      for fact <- ctx.facts, do: assert(Repo.reload!(fact).review == :unreviewed)
      assert has_element?(view, "#hs-toast-text", "Thumbs up on the digest.")
      assert has_element?(view, "#hs-digest-lamp", "Done")
      assert has_element?(view, "#digest-settled", "You gave it a thumbs up.")

      view |> element("#hs-toast-undo") |> render_click()
      assert Pending.get(ctx.item.id).status == :open
      assert has_element?(view, "#hs-digest-lamp", "Your call")
    end
  end

  ## The missed question

  describe "Questions Ontic missed" do
    setup do
      fake = FakeHarness.setup()
      on_exit(&stop_sessions/0)
      %{log: fake.log}
    end

    defp start_pm!(pm) do
      {:ok, id} = Runtime.start_session(pm, kind: :chat)
      Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
      id
    end

    defp prompts_with(log, text),
      do: Enum.filter(FakeHarness.prompts(log), &(inspect(&1) =~ text))

    @tag spec: [
           "ontic.handover.missed_question",
           "ontic.handover.scn.missed_question_queues_turn",
           "ontic.handover.scn.missed_question_survives_restart",
           "ontic.handover.scn.blank_missed_question"
         ]
    test "adds one missed eval question and the PM takes the task as one turn's prompt", %{
      conn: conn,
      triage: triage,
      pm: pm,
      log: log
    } do
      questions!(triage)
      id = start_pm!(pm)
      text = "Who signed off the poller interval change in October?"
      view = tab(conn)

      view |> form("#missed-form", missed: %{text: text}) |> render_submit()

      assert [%Question{missed: true, n: nil, text: ^text}] =
               Repo.all(from q in Question, where: q.project_id == ^triage.id and q.missed)

      assert map_size(Handover.questions(triage)) == 10
      assert [_one] = Inbox.message_ids(id)
      wait(fn -> length(prompts_with(log, text)) == 1 end)

      [prompt] = prompts_with(log, text)
      assert prompt["text"] =~ "[Ontic: handover]"
      assert inspect(prompt) =~ "search the sources" or inspect(prompt) =~ "Search the sources"
      assert inspect(prompt) =~ "ontology_report"
      refute inspect(prompt) =~ "Question 1 about the poller"

      assert has_element?(view, "#toast-info", "Added. Triage PM is looking for the answer.")
      refute has_element?(view, "#hs-toast-undo")
      assert has_element?(view, "#hs-missed-lamp", "1 added")
    end
  end

  ## Items

  describe "?item=" do
    @tag spec: [
           "ontic.handover.item_opens_row",
           "ontic.handover.scn.item_lands_on_row",
           "ontic.handover.scn.unknown_item_marks_nothing"
         ]
    test "each handover item's link, from home or anywhere, selects the tab and marks its row alone",
         %{conn: conn, triage: triage, pm: pm} do
      [questions] = Handover.items(triage, :questions)
      [archive] = Handover.items(triage, :archive)
      sources = Pending.get(propose!(triage, pm).item_id)
      {:ok, digest} = Digest.consolidate(run!(triage))

      {:ok, {_change, grade}} =
        Ontic.Ledger.transact({:system, :test}, "A run waits for grades", fn _ ->
          {:ok,
           Pending.open!({:system, :test}, %{
             kind: :grade_run,
             summary: "Grade the Claude acceptance run.",
             project_id: triage.id
           })}
        end)

      {:ok, home, _html} = live(conn, "/")
      render_async(home)

      # The digest and the proposed sources are decided here, so each opens in its row.
      for item <- [digest, sources],
          do: home |> element("#waiting-row-item-#{item.id}-open") |> render_click()

      for {item, row} <- [
            {questions, "#hs-questions"},
            {archive, "#hs-archive"},
            {sources, "#hs-sources"},
            {digest, "#hs-digest"},
            {grade, "#hs-acceptance"}
          ] do
        href = ObjectComponents.handover_href(item, triage.slug)
        assert href == "/projects/triage?tab=handover&item=#{item.id}"

        opener =
          if item.id in [digest.id, sources.id],
            do: "#object-item-#{item.id}-open",
            else: "#waiting-row-item-#{item.id}-open"

        assert has_element?(home, "#{opener}[href='#{href}']")

        {:ok, view, _html} = live(conn, href)
        render_async(view)
        assert has_element?(view, "#tab-handover[aria-selected=true]")
        assert has_element?(view, row <> "[data-target]")

        assert view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("[data-target]")
               |> Enum.count() == 1
      end

      row = "#waiting-row-item-#{digest.id}"
      card = "#object-item-#{digest.id}"
      link = "#{card}-open[href='#{ObjectComponents.handover_href(digest, triage.slug)}']"
      assert has_element?(home, "#{row}[data-open=true] #{card}")
      assert has_element?(home, link)

      home |> element("#{card}-toggle") |> render_click()
      assert has_element?(home, "#{row}[data-open=false]")
      refute has_element?(home, card)

      home |> element("#{row}-open") |> render_click()
      assert has_element?(home, link)
    end
  end

  describe "Skip on Home" do
    @describetag spec: "ontic.handover.step_skip"

    defp home(conn) do
      {:ok, view, _html} = live(conn, "/")
      render_async(view)
      view
    end

    defp open_steps(project), do: for(i <- Handover.items(project), do: i.refs["step"])

    test "puts each step away for good, and Undo brings it back", ctx do
      %{conn: conn, triage: triage, pm: pm} = ctx
      sources = Pending.get(propose!(triage, pm).item_id)
      [questions] = Handover.items(triage, :questions)
      [archive] = Handover.items(triage, :archive)

      for item <- [questions, archive, sources] do
        view = home(conn)
        row = "#waiting-row-item-#{item.id}"
        view |> element(row <> "-skip", "Skip") |> render_click()
        refute has_element?(view, row)
        assert has_element?(view, "#att-toast-text", "Skipped.")

        view |> element("#att-toast-undo") |> render_click()
        assert has_element?(view, row)
        assert Pending.get(item.id).status == :open

        view |> element(row <> "-skip") |> render_click()
        assert Pending.get(item.id).status == :settled
      end

      # The seeds run at every start, the project page as its tab opens.
      Ontology.Seeds.run!()
      assert {:ok, []} = Handover.open_items(:owner, triage)
      tab(conn)
      assert open_steps(triage) == []
    end

    test "leaves the steps to be done on the Handover tab", ctx do
      %{conn: conn, triage: triage, pm: pm} = ctx
      list = propose!(triage, pm)
      for item <- Handover.items(triage), do: {:ok, _} = Ontic.Attention.skip(item.id)
      assert open_steps(triage) == []

      view = tab(conn)
      assert has_element?(view, "#approve-sources")

      ten = Map.new(1..10, &{"#{&1}", "Question #{&1} about the poller?"})
      view |> form("#questions-form", questions: ten) |> render_submit()
      render_async(view, 5_000)
      assert map_size(Handover.questions(triage)) == 10

      File.write!(
        Path.join(Paths.downloads_dir(), "triage-chief-a.jsonl"),
        Jason.encode!(record(1, "turn 1 about the poller")) <> "\n"
      )

      view |> element("#downloads-refresh") |> render_click()
      render_async(view)

      view
      |> form("#import-form", import: %{files: ["triage-chief-a.jsonl"]})
      |> render_change()

      view |> form("#import-form") |> render_submit()
      render_async(view, 5_000)
      assert Ontic.Archive.for_project(triage)

      view |> element("#approve-sources") |> render_click()
      render_async(view, 5_000)
      assert Sources.approved_list(triage).id == list.id
      assert Pending.get(list.item_id).receipt == Handover.skipped()
      assert open_steps(triage) == []
    end

    @tag spec: "ontic.handover.sources_on_home"
    test "stands beside Approve, which shows the sources and approves them", ctx do
      %{conn: conn, triage: triage, pm: pm} = ctx
      questions!(triage)
      list = propose!(triage, pm)
      view = home(conn)
      row = "#waiting-row-item-#{list.item_id}"
      card = "#object-item-#{list.item_id}"

      view |> element(row <> "-open") |> render_click()
      assert has_element?(view, card, "#support-triage")
      assert has_element?(view, card, "Every ask Zuri filed")
      assert has_element?(view, card <> "-settle", "Skip")

      view |> element(card <> "-approve", "Approve") |> render_click()
      refute has_element?(view, row)
      assert Sources.approved_list(triage).id == list.id
      assert count(Run) == 1
    end

    test "on the sources step neither approves nor denies the list", ctx do
      %{triage: triage, pm: pm} = ctx
      list = propose!(triage, pm)
      assert {:ok, _} = Ontic.Attention.skip(list.item_id)
      assert Repo.reload!(list).status == :proposed

      newer = propose!(triage, pm)
      assert Pending.get(newer.item_id).status == :open
    end
  end

  ## The old fleet

  describe "the whole flow" do
    setup do
      fake = FakeHarness.setup()
      on_exit(&stop_sessions/0)

      bin = Ontic.TestTmp.dir!("old-fleet")
      log = Path.join(bin, "calls.log")

      for name <- ~w(ssh rsync relay agents) do
        path = Path.join(bin, name)
        File.write!(path, "#!/bin/sh\necho \"#{name} $*\" >> #{log}\n")
        File.chmod!(path, 0o755)
      end

      path = System.get_env("PATH")
      System.put_env("PATH", bin <> ":" <> path)
      on_exit(fn -> System.put_env("PATH", path) end)

      %{calls: log, harness_log: fake.log}
    end

    @tag spec: [
           "ontic.handover.old_fleet_untouched",
           "ontic.handover.scn.flow_never_reaches_old_fleet"
         ]
    test "never runs ssh, rsync, relay or agents, and reads the archive only from Downloads and its dir",
         ctx do
      %{conn: conn, triage: triage, pm: pm} = ctx
      view = tab(conn)

      ten = Map.new(1..10, &{"#{&1}", "Question #{&1} about the poller?"})
      view |> form("#questions-form", questions: ten) |> render_submit()
      render_async(view, 5_000)

      downloads = Paths.downloads_dir()

      for {name, range} <- [{"triage-chief-a.jsonl", 1..3}, {"triage-chief-b.jsonl", 4..5}] do
        File.write!(
          Path.join(downloads, name),
          Enum.map_join(
            range,
            "",
            &(Jason.encode!(record(&1, "turn #{&1} about the poller")) <> "\n")
          )
        )
      end

      view |> element("#downloads-refresh") |> render_click()
      render_async(view)

      view
      |> form("#import-form", import: %{files: ["triage-chief-a.jsonl", "triage-chief-b.jsonl"]})
      |> render_change()

      view |> form("#import-form") |> render_submit()
      render_async(view, 5_000)
      archive = Ontic.Archive.for_project(triage)
      assert length(archive.files) == 2

      propose!(triage, pm, [
        %{"kind" => "artifacts", "name" => notes!(), "reason" => "The field notes"}
      ])

      deliver(triage.id)
      wait(fn -> has_element?(view, "#approve-sources") end)
      view |> element("#approve-sources") |> render_click()
      render_async(view, 5_000)
      assert count(Run) == 1

      drain!()
      deliver(triage.id)
      wait(fn -> has_element?(view, "#hs-backfill-lamp", "Done") end)
      assert has_element?(view, "#backfill-done")

      view |> element("#digest-thumbs-up") |> render_click()
      assert has_element?(view, "#hs-digest-lamp", "Done")

      view
      |> form("#missed-form", missed: %{text: "Who owns the breaker now?"})
      |> render_submit()

      wait(fn ->
        FakeHarness.prompts(ctx.harness_log) |> inspect() =~ "Who owns the breaker now?"
      end)

      assert File.read(ctx.calls) == {:error, :enoent}

      archive_dir = Paths.archive_dir("triage")
      for file <- archive.files, do: assert(Path.dirname(file.path) == archive_dir)

      # The reader opens only the archive's own files.
      read = Ontic.Backfill.Reader.paths(archive)
      assert read != []
      for path <- read, do: assert(String.starts_with?(path, archive_dir <> "/"))
      assert Repo.aggregate(Chunk, :count) > 0
    end
  end
end
