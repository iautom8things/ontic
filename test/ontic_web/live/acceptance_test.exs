Code.require_file("../../ontic/backfill/backfill_helper.exs", __DIR__)
Code.require_file("../../ontic/evals/evals_helper.exs", __DIR__)
Code.require_file("../../ontic/attention/attention_helper.exs", __DIR__)

defmodule OnticWeb.AcceptanceTest do
  # The Acceptance row on the Handover tab (ontic.evals.acceptance_rows,
  # ontic.evals.answers_inline), its Run and Retry on the fake harness, the
  # grade_run item from home, and the chief's re-run offer. async: true:
  # sessions run on the fake harness and the tests swap app env. Oban runs in
  # manual mode, so a started run stays at its first question.
  # async: false -- drives global Mcpd.Poller and shared triage eval_runs
  use OnticWeb.ConnCase, async: false

  @moduletag :web_threads
  use Oban.Testing, repo: Ontic.Repo

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Ontic.EvalsHelper
  import Ontic.AttentionFakes, only: [fresh_store!: 0, mcpd!: 1]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, clean_secrets: 1, put_env: 2]

  alias Ontic.{Evals, FakeHarness, Pending, Repo}
  alias Ontic.Evals.{Answer, Run}
  alias Ontic.Ontology.Ref
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.ObjectComponents

  setup :register_and_log_in_owner
  setup :clean_secrets

  setup do
    owner = self()
    s = seed!()
    fake = FakeHarness.setup()

    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    {:ok, s: s, triage: s.triage, log: fake.log}
  end

  defp tab(conn, query \\ "") do
    {:ok, view, _html} = live(conn, "/projects/triage?tab=handover" <> query)
    render_async(view)
    view
  end

  # The listener's broadcast after a commit, which the sandbox never sends it.
  defp deliver(project_id) do
    Ontic.Ledger.Listener.publish(%{
      change_id: Ecto.UUID.generate(),
      tables: ["eval_runs"],
      project_ids: [project_id]
    })
  end

  defp ready!(triage) do
    Ontic.BackfillHelper.questions!(triage, 10)
    reviewed!(triage)
  end

  defp eval_session!(s, harness, attrs \\ %{}) do
    session!(
      s.pm,
      Map.merge(%{kind: :eval, harness: harness, pointer: %{"id" => "fh-eval"}}, attrs)
    )
  end

  defp message(role, text),
    do: %{message_id: Ecto.UUID.generate(), role: role, text: text, tools: [], at: nil}

  describe "before the review" do
    @tag skip: awaits(:search)
    @tag spec: [
           "ontic.handover.acceptance_waits",
           "ontic.handover.scn.acceptance_before_questions",
           "ontic.handover.scn.acceptance_after_review"
         ]
    test "the row waits for the questions, then the backfill and the digest, then offers Run", %{
      conn: conn,
      triage: t
    } do
      Ontic.BackfillHelper.questions!(t, 6)
      view = tab(conn)
      assert has_element?(view, "#acceptance-waits", "Save your questions first.")
      refute has_element?(view, "#run-claude")

      Ontic.BackfillHelper.questions!(t, 10)
      run = Ontic.BackfillHelper.run!(t)
      view = tab(conn)

      assert has_element?(
               view,
               "#acceptance-waits",
               "Runs once the backfill finishes and you review its digest."
             )

      refute has_element?(view, "#run-claude")

      {:ok, _item} = Ontic.Backfill.Digest.consolidate(run)
      view = tab(conn)

      assert has_element?(
               view,
               "#acceptance-waits",
               "Runs once the backfill finishes and you review its digest."
             )

      view |> element("#digest-thumbs-up") |> render_click()

      for h <- ~w(claude codex antigravity grok),
          do: assert(has_element?(view, "#acceptance #run-#{h}"))

      assert has_element?(view, "#run-claude-start:not([disabled])", "Run on Claude")
      assert has_element?(view, "#run-codex-start[disabled]")

      assert has_element?(
               view,
               "#run-codex-line",
               "Mark a Claude answer Right for every question first."
             )
    end
  end

  describe "Run and Retry" do
    @tag skip: awaits(:search)
    @tag spec: ["ontic.evals.acceptance_rows", "ontic.evals.run_in_eval_session"]
    test "Run on Claude starts an eval session on the fake harness and the row runs", %{
      conn: conn,
      s: s,
      triage: t
    } do
      ready!(t)
      view = tab(conn)
      assert has_element?(view, "#run-claude-lamp", "Not run")

      view |> element("#run-claude-start") |> render_click()

      assert [%Run{status: :running, harness: :claude} = run] = Repo.all(Run)
      assert %Session{kind: :eval, agent_id: pm_id} = Repo.get!(Session, run.session_id)
      assert pm_id == s.pm.id
      assert_enqueued(worker: Ontic.Jobs.EvalRun, args: %{"run_id" => run.id})
      assert has_element?(view, "#run-claude-lamp", "Running")
      assert has_element?(view, "#run-claude-line", "Question 1 of 10")
      assert has_element?(view, "#hs-acceptance-lamp", "Running")
    end

    @tag skip: awaits(:search)
    @tag spec: [
           "ontic.evals.failed_run_retry",
           "ontic.evals.scn.quota_at_question_four",
           "ontic.evals.scn.retry_starts_over",
           "ontic.evals.scn.restart_shows_retry"
         ]
    test "a failed run shows its reason and Retry, which starts a new run from question 1", %{
      conn: conn,
      s: s,
      triage: t
    } do
      ready!(t)
      old = eval_session!(s, :claude, %{status: :ended, end_reason: :quota})

      failed =
        run!(t, :claude, %{
          session_id: old.id,
          status: :failed,
          failure_reason: "quota",
          reset_at: ~U[2026-12-05 19:00:00.000000Z],
          stopped_at: 4
        })

      for n <- 1..3, do: answer!(failed, n)

      view = tab(conn)
      assert has_element?(view, "#run-claude-lamp", "Failed")
      assert has_element?(view, "#run-claude-line", "Quota ran out at question 4 of 10.")

      assert has_element?(
               view,
               "#run-claude-line",
               "Resets #{Ontic.Stamp.at(~U[2026-12-05 19:00:00.000000Z])}."
             )

      assert has_element?(view, "#run-claude-toggle", "Show 3 answers")

      view |> element("#run-claude-retry") |> render_click()

      run = Repo.one!(from r in Run, where: r.status == :running)
      assert run.id != failed.id and run.session_id != old.id
      assert Repo.reload!(failed).status == :failed
      assert has_element?(view, "#run-claude-line", "Question 1 of 10")
    end
  end

  describe "the rows" do
    @tag skip: awaits(:search)
    @tag spec: [
           "ontic.evals.acceptance_rows",
           "ontic.evals.scn.row_updates_live",
           "ontic.evals.scn.four_rows_four_states"
         ]
    test "a recorded answer and the next question show without a reload", %{
      conn: conn,
      s: s,
      triage: t
    } do
      ready!(t)
      {_f, [s1]} = fact!(t, "poller every 30 seconds", ["S1"])
      accept_all!(t, [s1])
      session = eval_session!(s, :codex)
      run = run!(t, :codex, %{status: :running, asking: 4, session_id: session.id})
      for n <- 1..3, do: answer!(run, n, %{grader_grade: :pass, grade: :pass, graded_by: :grader})

      put_env(FakeHarness,
        history:
          Enum.flat_map(
            1..4,
            &[message(:user, "Question #{&1}"), message(:assistant, "Answer #{&1}.")]
          )
      )

      view = tab(conn)
      assert has_element?(view, "#run-codex-line", "Question 4 of 10")
      refute has_element?(view, "#run-codex-answer-4")

      Evals.record!(run, 4, 4, [])
      Evals.asking!(run, 5)
      deliver(t.id)

      assert Ontic.RuntimeCase.eventually(fn ->
               has_element?(view, "#run-codex-line", "Question 5 of 10")
             end)

      render_async(view)
      assert has_element?(view, "#run-codex-answer-4", "Answer 4.")
      assert has_element?(view, "#run-codex-answer-4", "Grader: fail")
    end
  end

  describe "answers" do
    setup %{s: s, triage: t} do
      ready!(t)
      {f, [s1]} = fact!(t, "poller every 30 seconds", ["S1"])
      unknown = Ref.generate()
      session = eval_session!(s, :claude)
      run = run!(t, :claude, %{session_id: session.id})

      answers =
        for n <- 1..10 do
          attrs =
            if n == 2,
              do: %{cited_refs: [f.ref], cited_source_ids: [s1], unknown_refs: [unknown]},
              else: %{}

          answer!(run, n, attrs)
        end

      put_env(FakeHarness,
        history:
          Enum.flat_map(1..10, fn n ->
            text =
              if n == 2,
                do: "The poller runs every 30 seconds since 2026-10-22.",
                else: "Answer #{n}."

            [message(:user, "Question #{n}"), message(:assistant, text)]
          end)
      )

      %{run: run, answers: answers, fact: f, unknown: unknown, sources: [s1]}
    end

    @tag skip: awaits(:search)
    @tag spec: [
           "ontic.evals.answers_inline",
           "ontic.evals.scn.answers_as_table_rows",
           "ontic.evals.scn.answers_as_phone_cards",
           "ontic.web.shell.req.meaning_first",
           "ontic.evals.claude_graded_by_owner",
           "ontic.evals.accept_copies_sources",
           "ontic.evals.scn.reread_keeps_its_delay"
         ]
    test "each answer is a row with its text and chips, and Right marks it and accepts its sources",
         %{conn: conn, fact: f, unknown: unknown, answers: answers, sources: sources} do
      view = tab(conn)
      render_async(view)

      assert has_element?(view, "#run-claude-answers")

      positions =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#run-claude-answers tbody tr")
        |> LazyHTML.attribute("id")

      assert positions == for(n <- 1..10, do: "run-claude-answer-#{n}")

      row = "#run-claude-answer-2"
      assert has_element?(view, row, "The poller runs every 30 seconds since 2026-10-22.")
      assert has_element?(view, "#{row}-cited-#{f.ref}[data-chip]")

      # A citation reads its fact's label, never its raw id; an unknown one
      # is quiet, with its ref after the words.
      chip = view |> element("#{row}-cited-#{f.ref}") |> render() |> LazyHTML.from_fragment()
      refute LazyHTML.text(chip) =~ f.ref
      assert LazyHTML.text(chip) =~ "S1"
      assert has_element?(view, "#{row}-unknown-#{unknown}[data-chip=unknown].text-graphite")
      assert has_element?(view, "#{row}-unknown-#{unknown}", "Unknown fact")
      assert has_element?(view, "#{row}-unknown-#{unknown} .font-mono", unknown)

      # Wrong then Right, on the right edge, each the 44 px hit size on the
      # phone, in one radiogroup.
      assert has_element?(view, "#{row}-grade[role=radiogroup]")

      for word <- ~w(wrong right),
          do: assert(has_element?(view, "#{row}-grade-#{word}[class*='max-desk:h-(--o-hit)']"))

      buttons =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#{row} button[phx-value-mark]")
        |> LazyHTML.attribute("phx-value-mark")

      assert buttons == ["wrong", "right"]

      assert has_element?(view, "#hs-acceptance-lamp", "10 to grade")
      view |> element("#run-claude-answer-2-grade-right") |> render_click()

      a2 = Repo.reload!(Enum.at(answers, 1))
      assert %Answer{grade: :right, graded_by: :owner} = a2
      assert question_of(a2).accepted_source_ids == sources
      assert has_element?(view, "#run-claude-answer-2-grade-right[role=radio][aria-checked=true]")
      assert has_element?(view, "#hs-acceptance-lamp", "9 to grade")
    end

    @tag skip: awaits(:search)
    @tag spec: [
           "ontic.evals.grade_run_item",
           "ontic.evals.scn.grade_item_on_home",
           "ontic.handover.item_opens_row",
           "ontic.handover.step_items_on_home",
           "ontic.handover.scn.grade_item_under_grade"
         ]
    test "the grade_run item waits on home under Grade and lands on #acceptance", %{
      conn: conn,
      run: run,
      triage: t
    } do
      fresh_store!()
      mcpd!(fn -> [] end)

      for item <- Pending.list_open(DateTime.utc_now()),
          do: {:ok, _} = Pending.settle(:owner, item.id)

      run = system!(fn -> run |> Ecto.Changeset.change(status: :running) |> Repo.update!() end)
      Evals.done!(run)
      [item] = Pending.open_for(:grade_run, "run_id", run.id)

      {:ok, home, _html} = live(conn, ~p"/")
      render_async(home)
      assert has_element?(home, "#waiting-row-item-#{item.id}[data-group=grade]")
      assert has_element?(home, "#waiting-row-item-#{item.id}", "Grade")

      href = ObjectComponents.handover_href(item, t.slug)
      assert href == "/projects/triage?tab=handover&item=#{item.id}"

      {:ok, view, _html} = live(conn, href)
      render_async(view)
      assert has_element?(view, "#hs-acceptance[data-target]")
      assert has_element?(view, "#hs-acceptance #acceptance #run-claude")
    end
  end

  describe "the chief's re-run" do
    setup %{s: s, triage: t} do
      fresh_store!()
      mcpd!(fn -> [] end)
      ready!(t)

      # Uncited turns on a harness put the offer in the chief's lead line.
      for harness <- [:codex, :grok] do
        chat =
          session!(s.pm, %{
            harness: harness,
            profile: if(harness == :grok, do: "personal", else: "work"),
            turn: 0
          })

        Repo.insert!(%Turn{
          session_id: chat.id,
          seq: 1,
          by: :owner,
          started_at: DateTime.utc_now(),
          uncited: true
        })
      end

      :ok
    end

    defp home(conn) do
      {:ok, view, _html} = live(conn, ~p"/")
      render_async(view)
      view
    end

    @tag skip: awaits(:search)
    @tag spec: [
           "ontic.evals.chief_rerun",
           "ontic.evals.scn.rerun_from_lead_line",
           "ontic.evals.run_refused_until_ready",
           "ontic.evals.scn.rerun_before_review",
           "ontic.evals.scn.rerun_refused_like_row"
         ]
    test "Re-run acceptance on Codex starts a run and opens its row", %{conn: conn, triage: t} do
      {_f, [s1]} = fact!(t, "poller every 30 seconds", ["S1"])
      accept_all!(t, [s1])

      view = home(conn)
      assert has_element?(view, "#rerun-codex[phx-hook]", "Re-run acceptance on Codex")

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> element("#rerun-codex")
               |> render_hook("att_rerun", %{"harness" => "codex"})

      assert to == "/projects/triage?tab=handover#acceptance"
      assert [%Run{harness: :codex, status: :running}] = Repo.all(Run)

      {:ok, tab, _html} = live(conn, to)
      render_async(tab)
      assert has_element?(tab, "#run-codex-line", "Question 1 of 10")
    end
  end
end
