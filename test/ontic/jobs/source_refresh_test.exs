Code.require_file("../backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.Jobs.SourceRefreshTest do
  # The scheduled refresh against a fake mcpd: it ingests new Slack messages
  # and thread replies as sources rows only, keeps its marks out of the
  # ledger, reads Slack back only to the mark, backs off on a rate limit
  # and reads bw in the project's own domain.
  use Ontic.DataCase, async: true

  @moduletag :backfill
  use Oban.Testing, repo: Ontic.Repo

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.{Projects, Sources}
  alias Ontic.Backfill.{Candidate, Run}
  alias Ontic.BackfillHelper.FakeMcpd
  alias Ontic.Jobs.SourceRefresh
  alias Ontic.Ontology.Source
  alias Ontic.Pending.Item

  @channel %{"kind" => "slack", "name" => "#triage", "id" => "C07TRIAGE", "reason" => "Triage"}

  setup do
    %{triage: triage} = fresh_project!()
    put_env(Ontic.Mcpd.Client, impl: FakeMcpd)
    %{triage: triage}
  end

  defp ts(at), do: "#{DateTime.to_unix(at)}.000100"

  # mcpd's full layout, newest first, with a "↗N replies" mark on parents.
  defp history(messages, next) do
    "conversations.history — count=#{length(messages)} has_more=#{next != nil}\n" <>
      if(next, do: "next_cursor=#{next}\n", else: "") <>
      "\n" <>
      Enum.map_join(messages, "\n\n", fn {user, ts, text, replies} ->
        mark = if replies > 0, do: " ↗#{replies} replies", else: ""
        "─── @#{user}  ts=#{ts}#{mark} ───\n#{text}"
      end)
  end

  defp replies(parent, messages) do
    "conversations.replies — count=#{length(messages) + 1} has_more=false\n\n" <>
      Enum.map_join([{"U01", parent, "the parent"} | messages], "\n\n", fn {user, ts, text} ->
        "─── @#{user}  ts=#{ts}#{if ts != parent, do: " ↳#{parent}", else: ""} ───\n#{text}"
      end)
  end

  defp change_rows(table),
    do: Repo.aggregate(from(r in "change_rows", where: r.table_name == ^table), :count)

  defp waiting_jobs, do: all_enqueued(worker: SourceRefresh)

  @tag spec: "ontic.backfill.refresh_scheduled"
  @tag spec: "ontic.backfill.refresh_on_ask_only"
  @tag spec: "ontic.backfill.scn.scheduled_refresh_ingests_only"
  test "a run adds new messages and thread replies as sources only, then queues the next",
       %{triage: triage} do
    now = DateTime.utc_now()
    mark = ts(DateTime.add(now, -2 * 86_400, :second))
    parent = ts(DateTime.add(now, -3 * 3600, :second))
    fresh = ts(DateTime.add(now, -3600, :second))
    reply1 = ts(DateTime.add(now, -2 * 3600, :second))
    reply2 = ts(DateTime.add(now, -1800, :second))
    approved_sources!(triage, [@channel])
    Sources.put_marks!(triage, %{Sources.mark_key(@channel) => mark})
    Repo.delete_all(Oban.Job)

    put_env(FakeMcpd,
      test: self(),
      answer: fn
        "slack_conversations_history", _args ->
          {:ok,
           history(
             [
               {"U0ZURI0001", fresh, "the poller is back to 15 minutes", 0},
               {"U0ANA00001", parent, "who owns the poller?", 2},
               {"U0ANA00001", mark, "already read", 0}
             ],
             "more"
           )}

        "slack_conversations_replies", %{"thread_ts" => ^parent} ->
          {:ok,
           replies(parent, [{"U0ZURI0001", reply1, "I do"}, {"U0ZURI0001", reply2, "still me"}])}
      end
    )

    counts = fn ->
      {Repo.aggregate(Item, :count), Repo.aggregate(Run, :count),
       Repo.aggregate(Candidate, :count), change_rows("projects")}
    end

    before = counts.()
    sources = Repo.aggregate(Source, :count)

    assert {:ok, %{added: 4}} = perform_job(SourceRefresh, %{"backoff" => 1})

    # Read back only to the mark: a day window and no second page.
    assert_received {:mcpd_call, "slack_conversations_history", %{"limit" => "3d"} = args}
    refute Map.has_key?(args, "cursor")
    refute_received {:mcpd_call, "slack_conversations_history", _}
    assert_received {:mcpd_call, "slack_conversations_replies", %{"thread_ts" => ^parent}}

    added = Repo.all(from s in Source, where: s.project_id == ^triage.id)
    assert Repo.aggregate(Source, :count) == sources + 4

    assert Enum.sort(for s <- added, do: {s.locator["ts"], s.locator["thread_ts"]}) ==
             Enum.sort([{parent, nil}, {fresh, nil}, {reply1, parent}, {reply2, parent}])

    marks = Sources.marks(triage)
    assert marks[Sources.mark_key(@channel)] == fresh
    assert marks[Sources.thread_key("C07TRIAGE", parent)] == reply2

    # Sources only: no item, run or candidate, and the marks wrote no change row.
    assert counts.() == before

    assert [%Oban.Job{args: %{"backoff" => 1}, scheduled_at: at}] = waiting_jobs()
    assert_in_delta DateTime.diff(at, now), SourceRefresh.every(), 60

    # The same reply count again: the thread is not read twice.
    Repo.delete_all(Oban.Job)
    assert {:ok, %{added: 0}} = perform_job(SourceRefresh, %{"backoff" => 1})
    refute_received {:mcpd_call, "slack_conversations_replies", _}
  end

  @tag spec: "ontic.backfill.refresh_scheduled"
  test "Slack's rate limit doubles the wait before the next run and moves no mark",
       %{triage: triage} do
    approved_sources!(triage, [@channel])
    Repo.delete_all(Oban.Job)

    put_env(FakeMcpd,
      answer: fn "slack_conversations_history", _ ->
        {:error, "conversations.history failed: :rate_limited"}
      end
    )

    now = DateTime.utc_now()
    assert {:ok, %{failed: failed}} = perform_job(SourceRefresh, %{"backoff" => 2})
    assert [why] = failed[triage.slug]
    assert why =~ "Slack asked Ontic to slow down"
    assert Sources.marks(triage) == %{}

    assert [%Oban.Job{args: %{"backoff" => 4}, scheduled_at: at}] = waiting_jobs()
    assert_in_delta DateTime.diff(at, now), 4 * SourceRefresh.every(), 60

    # A list approved during the backoff joins the waiting run, not a second chain.
    assert {:ok, _job} = SourceRefresh.ensure()
    assert [%Oban.Job{args: %{"backoff" => 4}}] = waiting_jobs()
  end

  @tag spec: "ontic.backfill.refresh_scheduled"
  test "a work project's personal board is refused without a read", %{triage: triage} do
    u = System.unique_integer([:positive])
    home = Ontic.TestTmp.dir!("home-#{u}")

    {:ok, _} =
      Projects.create(:owner, %{
        name: "Home #{u}",
        slug: "home-#{u}",
        domain: :personal,
        workdir: home
      })

    board = Ontic.TestTmp.board!(Path.join(home, "board"))
    approved_sources!(triage, [%{"kind" => "bw", "name" => board, "reason" => "Mixed in"}])

    assert %{refused: refused, failed: failed} = SourceRefresh.run(DateTime.utc_now())
    assert refused[triage.slug] == ["Personal boards"]
    assert failed == %{}
  end

  @tag spec: "ontic.backfill.refresh_scheduled"
  test "scheduled refresh ingests approved Jira sources on work projects", %{triage: triage} do
    jira = %{"kind" => "jira", "name" => "TRI", "key" => "TRI", "reason" => "Triage Jira"}
    approved_sources!(triage, [jira])

    put_env(FakeMcpd,
      test: self(),
      answer: fn
        "jira_search", _args ->
          {:ok, "TRI-42 [In Progress] Bug — Poller stuck"}

        "jira_get_issue", %{"issue_key" => "TRI-42"} ->
          {:ok, "TRI-42 [In Progress] Bug — Poller stuck\nDetails here"}
      end
    )

    assert %{added: added, refused: %{}, failed: %{}} = SourceRefresh.run(DateTime.utc_now())
    assert added >= 1
    assert_received {:mcpd_call, "jira_search", _}

    assert Repo.exists?(
             from s in Source, where: s.project_id == ^triage.id and s.kind == :jira_issue
           )
  end
end
