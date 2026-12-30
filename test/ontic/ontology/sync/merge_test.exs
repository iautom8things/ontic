defmodule Ontic.Ontology.Sync.MergeTest do
  use ExUnit.Case, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.ontology.req.fact_sync"

  alias Ontic.Ontology.Sync.Merge

  @ids for n <- 1..4, do: "0197a000-0000-7000-8000-00000000000#{n}"
  @times [nil | for(n <- 1..3, do: "2026-12-0#{n}T09:00:00.000000Z")]

  defp state(id \\ hd(@ids)) do
    pick = &Enum.random/1

    some = fn list, value ->
      list |> Enum.take_random(:rand.uniform(3) - 1) |> Map.new(&{&1, value.()})
    end

    %{
      id: id,
      at: "2026-12-01T09:00:00.000000Z",
      life: %{
        rev: pick.(1..3),
        ended: pick.([true, false]),
        retired_at: pick.(@times),
        end_reason: pick.([nil, "merged", "retracted"]),
        valid_from: nil,
        valid_to: pick.(@times),
        replaced_by: pick.([nil | @ids]),
        qualifiers: pick.([%{}, %{"role" => "a"}, %{"note" => "b", "role" => "a"}])
      },
      review: %{
        rev: pick.(1..3),
        state: pick.(~w(unreviewed confirmed corrected overridden)),
        agent_changed: pick.([true, false])
      },
      sources: some.(~w(a b c), fn -> %{"excerpt" => pick.([nil, "x", "y"])} end),
      premises: some.(@ids, fn -> %{settled_at: pick.(@times), retired_at: pick.(@times)} end),
      beside: some.(@ids, fn -> true end),
      corrected_from: pick.([nil | @ids]),
      twin_corrected: pick.([true, false])
    }
  end

  defp join(states), do: Enum.reduce(states, &Merge.join(&2, &1))

  test "the order does not matter and twice changes nothing" do
    for _ <- 1..2_000 do
      [a, b, c] = for _ <- 1..3, do: state()
      whole = join([a, b, c])

      for order <- [[a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]],
          do: assert(join(order) == whole)

      assert Merge.join(whole, a) == whole
      assert Merge.join(Merge.join(a, b), c) == Merge.join(a, Merge.join(b, c))
      assert Merge.mark(join([c, b, a, b])) == Merge.mark(whole)
    end
  end

  test "three machines that meet in any order end the same" do
    for _ <- 1..300 do
      machines = for _ <- 1..3, do: state()

      # Any two at a time, and then once around.
      meetings = for(_ <- 1..5, do: Enum.take_random(0..2, 2)) ++ [[0, 1], [1, 2], [0, 1]]

      ended =
        Enum.reduce(meetings, machines, fn [i, j], machines ->
          both = Merge.join(Enum.at(machines, i), Enum.at(machines, j))
          machines |> List.replace_at(i, both) |> List.replace_at(j, both)
        end)

      assert ended |> Enum.uniq() |> length() == 1
    end
  end

  test "the higher counter wins, and at a tie ended and confirmed do" do
    base = state()
    stands = %{base.life | rev: 2, ended: false, retired_at: nil}
    ended = %{stands | ended: true, end_reason: "superseded"}
    later = %{stands | rev: 3}

    assert Merge.join(%{base | life: stands}, %{base | life: ended}).life == ended
    assert Merge.join(%{base | life: later}, %{base | life: ended}).life == later

    waits = %{rev: 2, state: "unreviewed", agent_changed: true}
    confirmed = %{rev: 2, state: "confirmed", agent_changed: false}
    assert Merge.join(%{base | review: waits}, %{base | review: confirmed}).review == confirmed
  end

  test "only a fact that lost the link to what it was corrected from has another mark" do
    corrected = %{
      state()
      | life: %{
          rev: 1,
          ended: false,
          retired_at: nil,
          end_reason: nil,
          valid_from: "2026-12-01T09:00:00.000000Z",
          valid_to: nil,
          replaced_by: nil,
          qualifiers: %{"role" => "rule"}
        },
        review: %{rev: 2, state: "confirmed", agent_changed: false},
        sources: %{"manual  a" => %{"locator" => %{"correction_of" => "f-abc1234"}}},
        premises: %{},
        beside: %{},
        corrected_from: hd(@ids),
        twin_corrected: false
    }

    # The one that the first releases with the sync give it. Linked machines run different
    # releases, and another mark would send all facts again in each run.
    assert Merge.mark(corrected) == "21238f0490112356"

    lost = %{corrected | corrected_from: nil}
    assert Merge.mark(lost) != Merge.mark(corrected)
    assert Merge.join(lost, corrected) == corrected
    assert Merge.join(corrected, lost) == corrected
    assert Merge.mark(%{lost | twin_corrected: true}) == Merge.mark(corrected)
    assert Merge.mark(%{lost | sources: %{}}) == Merge.mark(%{corrected | sources: %{}})
  end

  test "of facts that were merged into one another the newest stands again, on every machine" do
    ring =
      for {id, n} <- Enum.with_index(@ids),
          do: %{state(id) | at: "2026-12-0#{n + 1}T09:00:00.000000Z"}

    again = Merge.stands_again(Enum.shuffle(ring))

    assert again.id == List.last(@ids)
    assert Merge.standing?(again)
    assert Merge.join(List.last(ring), again).life == again.life
  end

  test "of one statement under two ids the older stays, with the sources of both" do
    for _ <- 1..500 do
      [a, b] = for id <- Enum.take(@ids, 2), do: state(id)
      assert Merge.same_statement(a, b) == Merge.same_statement(b, a)

      {older, newer} = Merge.same_statement(a, b)
      assert older.id == a.id
      assert Map.keys(older.sources) == Enum.uniq(Map.keys(Map.merge(a.sources, b.sources)))
      refute Merge.standing?(newer)
      assert newer.life.replaced_by == a.id
      # So that the end wins on every machine that still has it standing.
      assert Merge.join(b, newer).life == newer.life

      if "confirmed" in [a.review.state, b.review.state],
        do: assert(older.review.state == "confirmed")
    end
  end
end
