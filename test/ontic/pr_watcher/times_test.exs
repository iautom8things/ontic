defmodule Ontic.PrWatcher.TimesTest do
  # Since when a pull request is in the state that its row names: GitHub's own time where it has
  # one, else when a look first saw it so. Each look goes through the real poller.
  use Ontic.DataCase, async: true

  @moduletag :workers
  @moduletag :capture_log
  @moduletag spec: "ontic.web.shell.req.pr_state_age"

  alias Ontic.PrWatcher.{GitHub, Poller, Times, Watch}

  @opened "2026-12-30T08:00:00Z"

  setup do
    Ontic.ToolsHelpers.seed!()
    {:ok, thread} = Ontic.Threads.create_standalone(%{title: "Watches a PR"}, by: :owner)
    start = DateTime.utc_now()

    watch =
      Repo.insert!(%Watch{
        repo_slug: "octocat/ontic",
        pr_number: 2141,
        domain: :personal,
        target_kind: :thread,
        target_ref: thread.id,
        wake_on: [],
        expires_at: DateTime.add(start, 30, :day)
      })

    %{start: start, watch: watch}
  end

  defp pull(checks, fields \\ %{}, contexts \\ %{}) do
    rollup = %{"state" => nil, "contexts" => Map.merge(%{"nodes" => checks}, contexts)}

    Map.merge(
      %{
        "state" => "OPEN",
        "headRefOid" => "a1",
        "mergeable" => "MERGEABLE",
        "mergeStateStatus" => "BLOCKED",
        "isDraft" => false,
        "createdAt" => @opened,
        "timelineItems" => %{"nodes" => []},
        "commits" => %{"nodes" => [%{"commit" => %{"statusCheckRollup" => rollup}}]}
      },
      fields
    )
  end

  defp check(name, conclusion, began, ended, required? \\ true) do
    %{
      "name" => name,
      "status" => if(conclusion, do: "COMPLETED", else: "IN_PROGRESS"),
      "conclusion" => conclusion,
      "startedAt" => clock(began),
      "completedAt" => clock(ended),
      "isRequired" => required?
    }
  end

  defp clock(nil), do: nil
  defp clock(minute), do: "2026-12-30T09:#{minute}:00Z"

  defp times(pull), do: GitHub.snapshot(pull).details["times"]

  # What the row says `minutes` after the start: the times that Ontic saw itself.
  defp look(c, minutes, fields, checks \\ []) do
    pr = pull(checks, fields)
    Req.Test.stub(Ontic.Req, &Req.Test.json(&1, %{"data" => %{"p0" => %{"pullRequest" => pr}}}))
    Poller.run("personal-account", DateTime.add(c.start, minutes, :minute))
    now = Repo.reload!(c.watch).details["times"]

    for {code, at} <- now, Times.seen?(String.to_existing_atom(code)), into: %{} do
      {:ok, at, _offset} = DateTime.from_iso8601(at || DateTime.to_iso8601(c.start))
      {code, if(now[code], do: DateTime.diff(at, c.start, :minute))}
    end
  end

  test "checks began with the first, failed with the first required one, passed with the last" do
    running = [check("a", "SUCCESS", 10, 12), check("b", nil, 11, nil), check("c", nil, nil, nil)]
    assert %{"running" => "2026-12-30T09:10:00Z"} = times = times(pull(running))
    refute is_map_key(times, "passing") or is_map_key(times, "checks_failed")

    failed = [
      check("a", "FAILURE", 10, 19),
      check("b", "FAILURE", 10, 15),
      check("c", "FAILURE", 10, 12, false)
    ]

    assert %{"checks_failed" => "2026-12-30T09:15:00Z"} = times(pull(failed))

    passed = [check("a", "SUCCESS", 10, 12), check("b", "SUCCESS", 10, 18)]
    assert %{"passing" => "2026-12-30T09:18:00Z"} = times(pull(passed))

    # A status has one time, and a part of the checks or one without a time tells nothing sure.
    status = %{"context" => "ci", "state" => "FAILURE", "createdAt" => clock(14)}
    assert %{"checks_failed" => "2026-12-30T09:14:00Z"} = times(pull([status]))
    assert times(pull(failed, %{}, %{"pageInfo" => %{"hasNextPage" => true}})) == %{}
    refute is_map_key(times(pull([check("a", "FAILURE", 10, nil) | failed])), "checks_failed")
  end

  test "merged, closed, draft and a review have the time that GitHub gives" do
    ended = %{"state" => "MERGED", "mergedAt" => clock(20), "closedAt" => clock(20)}
    assert %{"merged" => "2026-12-30T09:20:00Z"} = times(pull([], ended))

    draft = %{"isDraft" => true}
    turned = %{"__typename" => "ConvertToDraftEvent", "createdAt" => clock(30)}
    ready = %{"__typename" => "ReadyForReviewEvent"}
    assert times(pull([], draft)) == %{"draft" => @opened}

    for {event, at} <- [{turned, clock(30)}, {ready, nil}] do
      fields = Map.put(draft, "timelineItems", %{"nodes" => [event]})
      assert times(pull([], fields))["draft"] == at
    end

    review = %{
      "state" => "CHANGES_REQUESTED",
      "submittedAt" => clock(40),
      "authorCanPushToRepository" => true
    }

    fields = %{"latestOpinionatedReviews" => %{"nodes" => [review]}}
    assert times(pull([], fields)) == %{"changes_requested" => clock(40)}
  end

  test "a state without a time of GitHub keeps the one of the first look at it", c do
    conflict = %{"mergeable" => "CONFLICTING", "mergeStateStatus" => "DIRTY"}
    unknown = %{"mergeable" => "UNKNOWN", "mergeStateStatus" => "UNKNOWN"}

    assert look(c, 0, %{}) == %{"blocked" => 0}
    # News of another kind, and GitHub that works it out anew, change nothing.
    assert look(c, 5, %{"title" => "New words"}) == %{"blocked" => 0}
    assert look(c, 6, unknown) == %{"blocked" => 0}
    assert look(c, 7, %{}) == %{"blocked" => 0}

    assert look(c, 10, conflict) == %{"conflict" => 10}
    assert look(c, 11, conflict) == %{"conflict" => 10}

    # Blocked behind running checks is not what the row says, so it begins after them.
    assert look(c, 20, %{}, [check("a", nil, 10, nil)]) == %{}
    assert look(c, 25, %{}, [check("a", "SUCCESS", 10, 12)]) == %{"blocked" => 25}
  end

  test "what an older Ontic saw already has no time until it changes", c do
    look(c, 0, %{})
    watch = Repo.reload!(c.watch)
    old = Map.delete(watch.details, "times")
    watch |> Ecto.Changeset.change(details: old) |> Repo.update!()

    assert look(c, 5, %{}) == %{"blocked" => nil}
    assert look(c, 6, %{}) == %{"blocked" => nil}
    assert look(c, 7, %{"mergeStateStatus" => "BEHIND"}) == %{"behind" => 7}
  end

  test "only known states and real times cross a link" do
    sent = %{"blocked" => nil, "merged" => @opened, "running" => "soon", "title" => @opened}
    assert Times.safe(sent) == %{"blocked" => nil, "merged" => @opened}
    assert Times.safe(nil) == %{}
  end
end
