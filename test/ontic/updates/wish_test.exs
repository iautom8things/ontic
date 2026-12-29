defmodule Ontic.Updates.WishTest do
  use ExUnit.Case, async: true

  alias Ontic.Updates.{Updater, Wish}

  @moduletag :ops
  @moduletag spec: "ontic.web.shell.req.update_everywhere"

  @seen String.duplicate("a", 40)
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
    do: Wish.step(entry, status, wish(), DateTime.add(@now, seconds))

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

  test "a build that GitHub still makes for one machine is waited for" do
    building = status(%{"waiting" => %{"why" => "building", "text" => "0.2.51 is built."}})
    assert {entry, :now} = step(%{}, building)
    assert {%{"why" => "Its build is not ready yet."} = entry, nil} = step(entry, building, 300)
    assert {_entry, :now} = step(entry, building, 700)
  end

  test "a request names a version and full commits with their files, and nothing else passes" do
    change = %{"commit" => @seen, "files" => ["bin/a"], "compare" => "x"}
    good = %{"version" => "0.2.51", "changes" => [change]}

    assert Wish.read(good) == %{
             version: "0.2.51",
             changes: [%{"commit" => @seen, "files" => ["bin/a"]}]
           }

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
