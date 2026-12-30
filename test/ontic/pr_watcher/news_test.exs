defmodule Ontic.PrWatcher.NewsTest do
  # A watched pull request is told by its news, not by each state it passes through
  # (ontic.workers.pr_watch). Each look goes through the real poller, as each minute does.
  use Ontic.DataCase, async: true

  @moduletag :workers
  @moduletag :capture_log
  @moduletag spec: "ontic.workers.pr_watch"

  alias Ontic.PrWatcher.{Poller, Watch}
  alias Ontic.Runtime.Inbox

  @account "personal-account"

  setup do
    seeded = Ontic.ToolsHelpers.seed!()
    {:ok, thread} = Ontic.Threads.create_standalone(%{title: "Watches a PR"}, by: :owner)
    session = Ontic.ToolsHelpers.session!(seeded.chief, thread_id: thread.id, domain: :personal)
    start = DateTime.utc_now()

    watch =
      Repo.insert!(%Watch{
        repo_slug: "octocat/ontic",
        pr_number: 2141,
        domain: :personal,
        target_kind: :thread,
        target_ref: thread.id,
        expires_at: DateTime.add(start, 30, :day)
      })

    %{session: session, start: start, watch: watch}
  end

  # Looks at `minutes` after the start and answers what the thread was told by then.
  defp look(ctx, minutes, checks, merge, opts \\ []) do
    pr = %{
      "state" => Keyword.get(opts, :state, "OPEN"),
      "headRefOid" => Keyword.get(opts, :sha, "a1"),
      "mergeable" => Keyword.get(opts, :mergeable, "MERGEABLE"),
      "mergeStateStatus" => merge,
      "isDraft" => Keyword.get(opts, :draft, false),
      "reviewDecision" => opts[:decision] || (opts[:review] && "CHANGES_REQUESTED"),
      "latestOpinionatedReviews" => %{
        "nodes" =>
          for {kind, state} <- [approved: "APPROVED", review: "CHANGES_REQUESTED"],
              at = opts[kind] do
            %{"state" => state, "submittedAt" => at}
          end
      },
      "commits" => %{
        "nodes" => [
          %{
            "commit" => %{
              "statusCheckRollup" => %{
                "state" => checks,
                "contexts" => %{"nodes" => [check(checks, Keyword.get(opts, :run, 1))]}
              }
            }
          }
        ]
      }
    }

    Req.Test.stub(Ontic.Req, &Req.Test.json(&1, %{"data" => %{"p0" => %{"pullRequest" => pr}}}))
    Poller.run(@account, DateTime.add(ctx.start, round(minutes * 60)))
    told(ctx)
  end

  defp check("PENDING", _run), do: %{"name" => "test", "status" => "IN_PROGRESS"}

  defp check(conclusion, run) do
    %{
      "name" => "test",
      "status" => "COMPLETED",
      "conclusion" => conclusion,
      "detailsUrl" => "https://github.com/octocat/ontic/actions/runs/7/job/#{run}"
    }
  end

  defp told(ctx) do
    for %{text: text} <- Inbox.waiting(ctx.session.id) do
      [_, words] = Regex.run(~r/\)\. (.*?)(?: \[|\. |\.$)/, text)
      words
    end
  end

  @passed "Checks passed on its latest commit, and it can merge"
  @blocked "Checks passed on its latest commit, but GitHub does not let it merge yet"
  @failed "Checks failed on its latest commit"

  # Three sequences from a busy thread, as minutes and what GitHub said. Each of these
  # woke the thread. Each runs on one commit and with a push before each pass.
  for {name, looks, told} <- [
        {"blocked three times", [{4, "BLOCKED"}, {6.9, "BLOCKED"}, {12.9, "BLOCKED"}],
         [@blocked]},
        {"blocked twice, then clean", [{0, "BLOCKED"}, {5, "BLOCKED"}, {7, "CLEAN"}], [@passed]},
        {"blocked twice", [{0, "BLOCKED"}, {3.9, "BLOCKED"}], [@blocked]}
      ],
      pushes? <- [false, true] do
    @tag spec: "ontic.workers.scenario.passing_checks_told_once"
    test "#{name} is one message, #{if pushes?, do: "with", else: "without"} pushes between",
         ctx do
      looks = unquote(Macro.escape(looks))

      for {{at, merge}, n} <- Enum.with_index(looks) do
        sha = if unquote(pushes?), do: "a#{n}", else: "a1"
        look(ctx, at - 1, "PENDING", "BLOCKED", sha: sha)
        look(ctx, at, "SUCCESS", merge, sha: sha)
      end

      {last, merge} = List.last(looks)
      sha = if unquote(pushes?), do: "a#{length(looks) - 1}", else: "a1"
      for m <- 1..30, do: look(ctx, last + m, "SUCCESS", merge, sha: sha)
      assert told(ctx) == unquote(told)
    end
  end

  test "a pass on a blocked PR is told once for all pushes, and once more when it can merge",
       ctx do
    assert look(ctx, 0, "SUCCESS", "BLOCKED") == []
    assert look(ctx, 9, "SUCCESS", "BLOCKED") == []
    assert look(ctx, 10, "SUCCESS", "BLOCKED") == [@blocked]

    for m <- 11..40, do: look(ctx, m, "SUCCESS", "BLOCKED", sha: "a2")
    assert told(ctx) == [@blocked]
    assert look(ctx, 41, "SUCCESS", "CLEAN", sha: "a2") == [@blocked, @passed]

    # GitHub works the merge state out again, and a late suite runs on the same commit.
    look(ctx, 42, "SUCCESS", "UNKNOWN", sha: "a2")
    look(ctx, 60, "PENDING", "BLOCKED", sha: "a2")
    assert look(ctx, 61, "SUCCESS", "CLEAN", sha: "a2") == [@blocked, @passed]

    # A push to a PR that can merge is told again.
    assert length(look(ctx, 62, "SUCCESS", "CLEAN", sha: "a3")) == 3
  end

  test "a failure is told for each run of a check, and the pass after it at any merge state",
       ctx do
    assert look(ctx, 0, "FAILURE", "BLOCKED") == [@failed]
    look(ctx, 1, "PENDING", "BLOCKED")
    assert look(ctx, 2, "FAILURE", "BLOCKED") == [@failed]

    look(ctx, 3, "PENDING", "BLOCKED")
    assert look(ctx, 4, "FAILURE", "BLOCKED", run: 2) == [@failed, @failed]

    look(ctx, 5, "SUCCESS", "BLOCKED", run: 3)
    assert look(ctx, 15, "SUCCESS", "BLOCKED", run: 3) == [@failed, @failed, @blocked]

    # A check that fails after the pass on that commit wakes at once, as does the next push.
    assert length(look(ctx, 16, "FAILURE", "BLOCKED", run: 4)) == 4
    assert length(look(ctx, 17, "FAILURE", "BLOCKED", run: 5, sha: "a2")) == 5
  end

  test "requested changes are told for each review and a conflict for each commit", ctx do
    changes = "A reviewer requested changes"
    conflict = "It has a merge conflict with its base branch"

    assert look(ctx, 0, "PENDING", "BLOCKED", review: "2026-12-30T01:00:00Z") == [changes]

    assert look(ctx, 1, "PENDING", "BLOCKED", review: "2026-12-30T01:00:00Z", sha: "a2") == [
             changes
           ]

    second = [review: "2026-12-30T02:00:00Z", sha: "a2"]
    assert look(ctx, 2, "PENDING", "BLOCKED", second) == [changes, changes]

    dirty = [mergeable: "CONFLICTING"] ++ second
    assert look(ctx, 3, "PENDING", "DIRTY", dirty) == [changes, changes, conflict]
    look(ctx, 4, "PENDING", "UNKNOWN", [mergeable: "UNKNOWN"] ++ second)
    assert look(ctx, 5, "PENDING", "DIRTY", dirty) == [changes, changes, conflict]
    look(ctx, 6, "PENDING", "BLOCKED", second)
    assert length(look(ctx, 7, "PENDING", "DIRTY", dirty)) == 4
  end

  @approved "A reviewer approved it"
  @first "2026-12-30T01:00:00Z"
  @second "2026-12-30T02:00:00Z"

  @changes "A reviewer requested changes"

  for {kind, words, decided} <- [
        {:approved, @approved, "APPROVED"},
        {:review, @changes, "CHANGES_REQUESTED"}
      ],
      decision <- ["", "REVIEW_REQUIRED", decided] do
    test "a new watch tells each review once: #{words}, when GitHub decides #{inspect(decision)}",
         ctx do
      decided = [decision: unquote(decision)]
      assert look(ctx, 0, "PENDING", "BLOCKED") == []

      assert look(ctx, 1, "PENDING", "BLOCKED", [{unquote(kind), @first}] ++ decided) == [
               unquote(words)
             ]

      assert look(ctx, 2, "PENDING", "BLOCKED", [{unquote(kind), @first}] ++ decided) == [
               unquote(words)
             ]

      # A push hides the review, and the same one comes back.
      look(ctx, 3, "PENDING", "BLOCKED", sha: "a2", decision: "REVIEW_REQUIRED")
      again = [{unquote(kind), @first}, sha: "a2"] ++ decided
      assert look(ctx, 4, "PENDING", "BLOCKED", again) == [unquote(words)]

      assert look(ctx, 5, "PENDING", "BLOCKED", [{unquote(kind), @second}, sha: "a2"] ++ decided) ==
               [unquote(words), unquote(words)]
    end
  end

  test "without a decision of GitHub the state is what the writers' newest reviews say", ctx do
    state = fn minute, opts ->
      look(ctx, minute, "PENDING", "CLEAN", [decision: ""] ++ opts)
      watch = Repo.reload!(ctx.watch)
      assert Ontic.PrWatcher.describe(watch)[:review] == watch.review_state
      watch.review_state
    end

    assert state.(0, []) == nil
    assert state.(1, approved: @first) == :approved
    assert state.(2, approved: @first, review: @second) == :changes_requested
    assert state.(3, approved: @first) == :approved

    # A push dismissed the last one.
    assert state.(4, sha: "a2") == nil

    # GitHub's own word stays where there is one.
    look(ctx, 5, "PENDING", "BLOCKED", approved: @first, decision: "REVIEW_REQUIRED")
    assert Repo.reload!(ctx.watch).review_state == :review_required
  end

  test "an approval that lets a PR merge is one message with the passing checks", ctx do
    look(ctx, 0, "SUCCESS", "BLOCKED")
    look(ctx, 1, "SUCCESS", "CLEAN", approved: @first, decision: "APPROVED")
    look(ctx, 2, "SUCCESS", "CLEAN", approved: @first, decision: "APPROVED")

    assert [%{text: text}] = Inbox.waiting(ctx.session.id)
    assert text =~ @passed
    assert text =~ @approved
  end

  test "a review that stood before the watch kept their times wakes nobody", ctx do
    for {kind, key, words} <- [
          {:approved, "approved_at", @approved},
          {:review, "changes_requested_at", @changes}
        ] do
      before = look(ctx, 0, "PENDING", "BLOCKED")
      watch = Repo.reload!(ctx.watch)
      watch |> Ecto.Changeset.change(told: Map.delete(watch.told, key)) |> Repo.update!()
      stood = [{kind, @first}, {:decision, ""}]

      assert look(ctx, 1, "PENDING", "BLOCKED", stood) == before
      assert look(ctx, 2, "PENDING", "BLOCKED", stood) == before

      assert look(ctx, 3, "PENDING", "BLOCKED", [{kind, @second}, {:decision, ""}]) ==
               before ++ [words]

      ctx.watch
      |> Repo.reload!()
      |> Ecto.Changeset.change(last_succeeded_at: nil)
      |> Repo.update!()
    end
  end

  test "an active watch with the old default list wakes on approvals, any other keeps its list",
       ctx do
    old = ~w(checks_failed checks_passed changes_requested merge_conflict)
    set = &(&1 |> Ecto.Changeset.change(&2) |> Repo.update!())
    copy = &Repo.insert!(struct(ctx.watch, [id: nil, pr_number: &1] ++ &2))

    active = set.(ctx.watch, wake_on: old)
    ended = copy.(1, wake_on: old, status: :merged)

    chosen =
      for {list, n} <- [{["checks_failed"], 2}, {[], 3}, {Enum.reverse(old), 4}],
          do: copy.(n, wake_on: list)

    dir = if inspect(Repo.__adapter__()) =~ "Postgres", do: "repo", else: "sqlite"
    [path] = Path.wildcard("priv/#{dir}/migrations/*_wake_pr_watches_on_approval.exs")
    [_, sql] = Regex.run(~r/execute\("""\n(.*?)"""\)/s, File.read!(path))
    Repo.query!(sql, [], write: true)

    assert Repo.reload!(active).wake_on == Watch.default_wake_on()
    for watch <- [ended | chosen], do: assert(Repo.reload!(watch).wake_on == watch.wake_on)
  end

  test "a draft that passes is told at once, and the end of a PR is the last message", ctx do
    assert look(ctx, 0, "SUCCESS", "CLEAN", draft: true) == ["Checks passed on its latest commit"]
    assert look(ctx, 1, "SUCCESS", "CLEAN", state: "MERGED") |> List.last() =~ "was merged"
    assert length(look(ctx, 2, "FAILURE", "CLEAN", sha: "a2")) == 2
  end

  test "a watch from an older release tells nothing again", ctx do
    look(ctx, 0, "SUCCESS", "BLOCKED")
    old = ctx.watch |> Repo.reload!() |> Ecto.Changeset.change(told: nil) |> Repo.update!()
    assert old.checks_state == :success

    for m <- 1..15, do: look(ctx, m, "SUCCESS", "BLOCKED")
    assert told(ctx) == []
    assert look(ctx, 16, "SUCCESS", "CLEAN") == [@passed]
  end
end
