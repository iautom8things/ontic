defmodule Ontic.Attention.SharedTest do
  # One thing that waits is one row on Home, whichever linked machines see it.
  use Ontic.DataCase, async: true

  @moduletag :attention

  alias Ontic.Attention.{Ack, Bw, Shared}
  alias Ontic.Fleet.Remote

  @link "https://github.com/o/triage/issues/7"

  # A linked machine's rows, as its snapshot reads here.
  defp linked(name, items, status \\ :online) do
    peer = %{
      name: name,
      enabled: true,
      status: status,
      allowed_domains: [:work],
      snapshot: %{"waiting" => items, "agents" => [], "capabilities" => %{"home_actions" => true}}
    }

    Remote.rows([peer])
  end

  defp ticket(board, detail) do
    %{
      "id" => Bw.row_id(board, "tri-7"),
      "kind" => "bw",
      "group" => "decide",
      "title" => "Breaker thresholds",
      "detail" => detail
    }
  end

  defp here(board, marker \\ "2026-12-11T09:00:00Z aa", link \\ nil) do
    %{
      key: Bw.key(board, "tri-7"),
      board: board,
      id: "tri-7",
      title: "Breaker thresholds",
      link: link,
      marker: marker
    }
  end

  defp left(linked, tickets \\ [], acks \\ %{}),
    do: for(row <- Shared.once(linked, tickets, acks), do: row.data.instance)

  @tag spec: "ontic.attention.shared_once"
  test "a shared ticket is one row under two paths, by its folder, its link or an older row's title" do
    folder = ticket("/srv/b/triage", %{"ref" => "tri-7", "board" => "triage"})
    link = ticket("/srv/b/other", %{"ref" => "tri-7", "board" => "other", "link" => @link})
    older = Map.delete(ticket("/srv/b/triage", nil), "detail")
    here = here("/srv/a/triage", "2026-12-11T09:00:00Z aa", @link)

    for item <- [folder, link, older] do
      rows = linked("annex", [item])
      assert left(rows, [here]) == []
      assert left(rows) == ["annex"]
      assert left(rows, [here], %{{:bw, here.key} => here.marker}) == []
    end

    apart = linked("annex", [ticket("/srv/b/kiln", %{"ref" => "tri-7", "board" => "kiln"})])
    assert left(apart, [here]) == ["annex"]
  end

  @tag spec: "ontic.attention.shared_once"
  test "a ticket cleared here comes back only when it is labeled again" do
    here = here("/srv/a/triage")
    acks = %{{:bw, here.key} => here.marker}

    row =
      &linked("annex", [
        ticket("/srv/b/triage", %{"ref" => "tri-7", "board" => "triage", "marker" => &1})
      ])

    for tickets <- [[here], []] do
      assert left(row.("2026-12-11T09:00:00Z aa"), tickets, acks) == []
      assert left(row.("created 2026-12-10T09:00:00Z"), tickets, acks) == []
      assert left(row.("2026-12-12T09:00:00Z bb"), tickets, acks) == ["annex"]
    end
  end

  @tag spec: "ontic.attention.shared_once"
  test "clearing a linked row settles the copies of the other machines too" do
    detail = %{"ref" => "tri-7", "board" => "triage", "marker" => "2026-12-11T09:00:00Z aa"}
    items = [ticket("/srv/b/triage", detail)]

    for row <- linked("annex", items), do: assert(Shared.settle(row) == :ok)

    acks = Ack.by_key()
    assert left(linked("homebox", items), [], acks) == []
  end
end
