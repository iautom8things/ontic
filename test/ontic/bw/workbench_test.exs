defmodule Ontic.Bw.WorkbenchTest do
  use Ontic.DataCase, async: true

  @moduletag :bw

  alias Ontic.Bw.{Store, Workbench}

  @now ~U[2026-12-10 12:00:00Z]

  setup do
    u = System.unique_integer([:positive])
    %{core: "/bwui-wb/#{u}/core", side: "/bwui-wb/#{u}/side"}
  end

  @tag spec: "ontic.web.project.req.bw_workbench"
  test "each view applies its rule, and Ready to start skips blocked, deferred and future work",
       t do
    seed(t.core, [
      ticket("c-1", %{"priority" => 2}),
      ticket("c-2", %{"priority" => 0}),
      ticket("c-3", %{"status" => "in_progress", "priority" => 1}),
      ticket("c-4", %{"blocked_by" => ["c-1"]}),
      ticket("c-5", %{"defer_until" => "2999-01-01T00:00:00Z"}),
      ticket("c-6", %{"status" => "deferred"}),
      ticket("c-7", %{"status" => "closed", "updated_at" => "2026-12-10T11:30:00Z"}),
      ticket("c-8", %{"defer_until" => "2026-12-01"})
    ])

    snapshot = Workbench.snapshot(Store.boards())

    ids = fn params ->
      Enum.map(Workbench.query(snapshot, base(params)).rows, & &1.ticket["id"])
    end

    assert ids.(view: :ready) == ["c-2", "c-1", "c-8"]
    assert ids.(view: :in_progress) == ["c-3"]
    assert ids.(view: :blocked) == ["c-4"]
    assert "c-7" not in ids.(view: :all)
    assert ids.(view: :all, status: "closed") == ["c-7"]

    # Recent keeps closed work and reads newest first within the window.
    assert ids.(view: :recent, window: "1h") == ["c-7"]
    assert length(ids.(view: :recent, window: "24h")) == 1
    assert length(ids.(view: :recent, window: "7d")) == 8

    result = Workbench.query(snapshot, base(view: :ready, q: "c-2"))
    assert Enum.map(result.rows, & &1.ticket["id"]) == ["c-2"]
    assert result.counts.ready == 1
    assert ids.(view: :all, priority: "1") == ["c-3"]
  end

  @tag spec: "ontic.web.project.req.bw_workbench"
  test "screen refs resolve on the scoped boards first, then every board, in order seen", t do
    seed(t.core, [ticket("c-1"), ticket("dup-1", %{"title" => "On core"})])
    seed(t.side, [ticket("s-1"), ticket("dup-1", %{"title" => "On side"})])
    [core, side] = Enum.sort_by(Store.boards(), & &1.slug)

    rows = Workbench.resolve_refs(["s-1", "nope-9", "dup-1", "c-1", "s-1"], [side])

    assert Enum.map(rows, &{&1.board.slug, &1.ticket["id"]}) ==
             [{"side", "s-1"}, {"side", "dup-1"}, {"core", "c-1"}]

    assert [%{board: %{slug: "core"}}] = Workbench.resolve_refs(["dup-1"], [core])
    assert Workbench.resolve_refs(List.duplicate("c-1", 100), []) |> length() == 1
    assert Workbench.resolve_refs([], [core]) == []
  end

  defp base(params) do
    Map.merge(%{now: @now, today: ~D[2026-12-10]}, Map.new(params))
  end

  defp seed(path, tickets), do: :ok = Store.put_for_test(%{path: path}, tickets)

  defp ticket(id, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "title" => "Ticket " <> id,
        "status" => "open",
        "updated_at" => "2026-12-05T10:00:00Z"
      },
      attrs
    )
  end
end
