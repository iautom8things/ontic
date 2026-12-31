defmodule Ontic.Fleet.SnapshotPollsTest do
  # The times of the last looks, which a 304 brings (ontic.access.req.peer_snapshot_reads).
  use ExUnit.Case, async: true

  @moduletag :ops
  @moduletag spec: "ontic.access.req.peer_snapshot_reads"

  alias Ontic.Fleet.SnapshotPolls

  @at ~U[2026-12-30 12:00:00.123456Z]

  defp snapshot(minutes) do
    at = DateTime.add(@at, minutes, :minute)

    %{
      "waiting" => [],
      "mcpd" => %{"state" => "connected", "checked_at" => at},
      "pr_watches" => [
        %{
          "id" => "a",
          "status" => "active",
          "checks_state" => "pending",
          "last_checked_at" => at,
          "last_succeeded_at" => at,
          "next_check_at" => DateTime.add(at, 1, :minute),
          "updated_at" => at,
          "checks_count" => 7 + minutes
        },
        %{"id" => "b", "status" => "merged", "updated_at" => @at}
      ]
    }
  end

  defp sent(term), do: term |> Jason.encode!() |> Jason.decode!()

  test "a look alone changes only the polls, and they make the old snapshot the new one" do
    {polls, still} = SnapshotPolls.split(snapshot(0))
    {later, same} = SnapshotPolls.split(snapshot(3))
    assert still == same and polls != later
    assert SnapshotPolls.put(sent(snapshot(0)), sent(later)) == sent(snapshot(3))
  end

  test "another state is no poll, and neither is the time of a watch that ended" do
    {_polls, still} = SnapshotPolls.split(snapshot(0))
    failed = put_in(snapshot(0), ["pr_watches", Access.at(0), "checks_state"], "failing")
    assert elem(SnapshotPolls.split(failed), 1) != still
    ended = put_in(snapshot(0), ["pr_watches", Access.at(1), "updated_at"], DateTime.utc_now())
    assert elem(SnapshotPolls.split(ended), 1) != still
  end

  test "a machine with no mcpd or an older Ontic there, and an unreadable poll, change nothing" do
    bare = %{"mcpd" => nil, "waiting" => []}
    assert {%{"mcpd" => nil, "prs" => %{}} = polls, ^bare} = SnapshotPolls.split(bare)
    assert SnapshotPolls.put(bare, polls) == bare
    old = sent(snapshot(0))
    assert SnapshotPolls.put(old, nil) == old
    odd = %{"mcpd" => old["mcpd"]["checked_at"], "prs" => %{"a" => "soon"}}
    assert SnapshotPolls.put(old, odd)["pr_watches"] == old["pr_watches"]
  end
end
