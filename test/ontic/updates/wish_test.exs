defmodule Ontic.Updates.WishTest do
  use ExUnit.Case, async: true

  alias Ontic.Updates.{Updater, Wish}

  @moduletag :ops
  @moduletag spec: "ontic.web.shell.req.update_everywhere"

  @seen String.duplicate("a", 40)
  @id "0197a000-0000-7000-8000-00000000000a"
  @newer String.duplicate("d", 40)
  @now ~U[2026-12-20 10:00:00Z]

  defp status(more) do
    base = %{"runs" => %{"version" => "0.2.50", "commit" => "b"}}
    {:ok, status} = base |> Map.merge(more) |> Updater.parse()
    status
  end

  defp asks(commit, files),
    do: status(%{"waiting" => %{"why" => "approval", "commit" => commit, "files" => files}})

  defp wish,
    do: %Wish{version: "0.2.51", changes: [%{"commit" => @seen, "files" => ["bin/a", "bin/b"]}]}

  defp step(entry, status, seconds \\ 0),
    do: Wish.step(entry, status, wish(), DateTime.add(@now, seconds), "Intel Macs")

  defp says(why, text, more \\ %{}),
    do: status(Map.put(more, "waiting", %{"why" => why, "text" => text}))

  test "a newer build with the same files needs no second approval" do
    # The approval names the build the owner saw, and the updater compares the contents.
    assert {%{"stage" => "updating"} = entry, {:approve, @seen}} =
             step(%{}, asks(@newer, ["bin/b"]))

    assert {%{"stage" => "updating"}, nil} = step(entry, asks(@newer, ["bin/b"]), 5)
    # Same names, other contents: the updater still asks.
    assert {%{"stage" => "asks"}, nil} = step(entry, asks(@newer, ["bin/b"]), 90)
  end

  test "the commit the owner approved counts also for a machine on an older build that lists more files" do
    more = asks(@seen, ["bin/a", "bin/b", "bin/c"])
    assert {%{"stage" => "updating"}, {:approve, @seen}} = step(%{}, more)
  end

  test "release files that were not on the page are never approved" do
    assert {%{"stage" => "asks"}, nil} = step(%{}, asks(@newer, ["bin/b", "bin/c"]))
    assert {%{"stage" => "asks"}, nil} = step(%{}, asks(@newer, []))
  end

  test "a refusal counts only when the updater did not begin" do
    # An older Ontic refuses also what its updater took.
    {entry, {:approve, @seen}} = step(%{}, asks(@seen, ["bin/a"]))
    entry = Wish.said(entry, "The updater refused: Could not open file.")
    assert {%{"stage" => "updating"}, nil} = step(entry, asks(@seen, ["bin/a"]), 5)

    assert {%{"stage" => "failed", "why" => "The updater refused" <> _}, nil} =
             step(entry, asks(@seen, ["bin/a"]), 90)

    assert {%{"stage" => "updating"}, nil} = step(entry, status(%{"work" => "installing"}), 90)

    {entry, :now} = step(%{}, status(%{}))
    entry = Wish.said(entry, "An update is already under way.")
    assert {%{"stage" => "updating"}, nil} = step(entry, status(%{}), 5)
    assert {%{"stage" => "failed"}, nil} = step(entry, status(%{}), 90)
  end

  test "an updater that fails, never begins or never ends is a failure" do
    failed = %{"ok" => false, "at" => "2026-12-20T09:00:00Z", "text" => "It did not answer."}
    before = status(%{"last" => failed})
    assert {entry, :now} = step(%{}, before)
    # What failed before the tap is no news.
    assert {%{"stage" => "updating"}, nil} = step(entry, before, 5)
    after_it = status(%{"last" => %{failed | "at" => "2026-12-20T10:01:00Z"}})

    assert {%{"stage" => "failed", "why" => "It did not answer."}, nil} =
             step(entry, after_it, 90)

    assert {%{"stage" => "failed", "why" => "It did not begin."}, nil} = step(entry, before, 200)

    assert {%{"stage" => "failed", "why" => "It did not finish."}, nil} =
             step(entry, status(%{"work" => "installing"}), 3_000)
  end

  test "a build that is not out for one machine is named, asked for again and never a failure" do
    building = says("building", "GitHub is still building aaaaaaa.")
    assert {entry, :now} = step(%{}, building)
    assert {%{"stage" => "updating", "why" => why} = entry, nil} = step(entry, building, 200)

    assert why ==
             "0.2.51 is not out for Intel Macs yet. It takes the next build as soon as there is one."

    # It says the same while it asks again, and once its own look found nothing newer.
    assert {%{"why" => ^why} = entry, :now} = step(entry, building, 400)
    assert {%{"why" => ^why} = entry, nil} = step(entry, status(%{}), 650)

    assert {%{"why" => ^why} = entry, :now} =
             step(entry, says("tests_failed", "No build."), 9_000)

    # Then the next build comes, and the update has its whole time.
    assert {%{"stage" => "updating", "why" => nil} = entry, nil} =
             step(entry, status(%{"work" => "installing"}), 9_300)

    assert {%{"why" => "It did not finish."}, nil} =
             step(entry, status(%{"work" => "installing"}), 12_100)
  end

  test "GitHub's hourly limit is no failure, and nothing asks GitHub more often for it" do
    text = "ontic-fetch: HTTPError: HTTP Error 403: rate limit exceeded"
    {entry, :now} = step(%{}, status(%{}))

    # One updater keeps the request and looks again by itself, the other one ends.
    keeps = says("other", text, %{"work" => "waiting"})
    assert {%{"stage" => "updating", "why" => why} = entry, nil} = step(entry, keeps, 70)
    assert why =~ "GitHub's hourly limit for this network is used up."
    assert {%{"why" => ^why} = entry, nil} = step(entry, keeps, 3_000)
    assert {%{"why" => ^why}, :now} = step(entry, says("other", text), 3_000)
  end

  defp quiet(more \\ %{"work" => "waiting"}),
    do: says("quiet", "0.2.51 waits until Ontic is quiet: 2 sessions still busy.", more)

  test "a tap waits for quiet, at most 30 minutes, and then restarts anyway" do
    {entry, :now} = step(%{}, status(%{}))

    assert {%{"stage" => "updating"} = entry, nil} =
             step(entry, status(%{"work" => "waiting"}), 5)

    assert {entry, nil} = step(entry, quiet(), 1_790)
    assert {entry, :restart} = step(entry, quiet(), 1_800)
    assert {entry, nil} = step(entry, quiet(), 1_830)
    assert {entry, :restart} = step(entry, quiet(), 1_870)
    # Each ask but one for quiet can cost a question to GitHub.
    assert {_entry, nil} = step(entry, says("other", "No answer.", %{"work" => "waiting"}), 2_100)
  end

  test "an updater that gave up its own wait is asked again, and restarts after the 30 minutes" do
    {entry, :now} = step(%{}, status(%{}))
    assert {entry, nil} = step(entry, quiet(%{}), 20)
    assert {entry, :now} = step(entry, quiet(%{}), 610)
    assert {_entry, :restart} = step(entry, quiet(%{}), 1_801)
  end

  test "Now restarts at once, and a machine that begins late counts from the tap" do
    {entry, :now} = step(%{}, status(%{}))
    assert {entry, nil} = step(entry, quiet(), 60)
    assert {_entry, :restart} = entry |> Wish.hurry() |> step(quiet(), 65)

    {entry, :now} = @now |> Wish.tapped() |> step(status(%{}), 900)
    assert {entry, nil} = step(entry, quiet(), 1_700)
    assert {_entry, :restart} = step(entry, quiet(), 1_800)
  end

  test "a build that came late has its own 30 minutes" do
    building = says("building", "GitHub is still building aaaaaaa.")
    {entry, :now} = @now |> Wish.tapped() |> step(building)
    {entry, nil} = step(entry, building, 200)
    assert {entry, nil} = step(entry, quiet(), 7_200)
    assert {entry, nil} = step(entry, quiet(), 8_900)
    assert {_entry, :restart} = step(entry, quiet(), 9_000)
  end

  test "each system has a name a person knows" do
    assert Updater.machines("x86_64-apple-darwin24.6.0") == "Intel Macs"
    assert Updater.machines("aarch64-apple-darwin25.1.0") == "Apple silicon Macs"
    assert Updater.machines("aarch64-unknown-linux-gnu") == "Linux on ARM"
    assert Updater.machines("x86_64-pc-linux-gnu") == "Linux on Intel and AMD"
  end

  test "a request names a version and full commits with their files, and nothing else passes" do
    change = %{"commit" => @seen, "files" => ["bin/a"], "compare" => "x"}
    good = %{"version" => "0.2.51", "changes" => [change]}

    assert Wish.read(good) == %{
             version: "0.2.51",
             changes: [%{"commit" => @seen, "files" => ["bin/a"]}],
             now: false,
             retry: nil
           }

    assert %{now: true} = Wish.read(Map.put(good, "now", true))
    assert %{retry: @id} = Wish.read(Map.put(good, "retry", @id))
    assert %{retry: nil} = Wish.read(Map.put(good, "retry", true))

    for bad <- [
          %{good | "version" => "--help"},
          %{good | "changes" => nil},
          %{good | "changes" => [%{change | "commit" => "main"}]},
          %{good | "changes" => [%{change | "files" => []}]},
          %{good | "changes" => [%{change | "files" => [1]}]},
          %{"version" => "0.2.51"}
        ],
        do: assert(Wish.read(bad) == nil)
  end
end
