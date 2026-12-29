defmodule OnticWeb.RailTreeTest do
  # Which row stands under which in the rail and on /threads
  # (ontic.web.shell.req.rail_tree), over plain rows.
  use ExUnit.Case, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.shell.req.rail_tree"

  alias OnticWeb.RailTree

  @now ~U[2026-12-11 18:00:00Z]

  defp row(id, fields \\ []),
    do: Enum.into(fields, %{key: "thread:" <> id, label: id, presence: :idle})

  defp child(id, up, fields \\ []),
    do: row(id, [up: ["thread:" <> up], by_agent?: true] ++ fields)

  # {"a", ["b", {"c", ["d"]}]} for a with b and c under it, and d under c.
  defp shape(trees) do
    Enum.map(trees, fn
      %{under: []} = row -> row.label
      row -> {row.label, shape(row.under)}
    end)
  end

  defp build(rows, opts \\ []), do: rows |> RailTree.build(opts) |> shape()

  defp by_label(trees), do: trees |> RailTree.rows() |> Map.new(&{&1.label, &1})

  test "children of children stand under their own parent, in the order they came" do
    rows = [row("a"), child("b", "a"), row("mine"), child("c", "b"), child("d", "a")]
    assert build(rows) == [{"a", [{"b", ["c"]}, "d"]}, "mine"]
  end

  test "a hidden parent hands its children to the one above it" do
    known = %{
      "thread:gone" => %{up: ["thread:gone too"]},
      "thread:gone too" => %{up: ["thread:a"]}
    }

    assert build([row("a"), child("b", "gone")], known: known) == [{"a", ["b"]}]
    assert build([child("b", "gone")], known: known) == ["b"]
    assert build([child("b", "nobody knows")]) == ["b"]
  end

  test "an orphan of an agent goes to the lead, then to the project's row, then alone" do
    home = %{key: "project:billing", label: "Billing"}
    orphan = row("orphan", by_agent?: true, leads: ["chat:pm"], home: home)
    other = row("other", by_agent?: true, leads: ["chat:pm"], home: home)
    lead = %{key: "chat:pm", label: "PM", presence: :idle, lead?: true}
    mine = row("mine", leads: ["chat:pm"], home: home)

    assert build([orphan, mine, lead]) == ["mine", {"PM", ["orphan"]}]
    assert build([orphan, mine, other]) == ["mine", {"Billing", ["orphan", "other"]}]
    assert build([Map.delete(orphan, :home)]) == ["orphan"]

    # A project's row with nothing left to hold is not drawn.
    assert build([orphan], lifted: fn _row -> true end) == ["orphan"]
  end

  test "one project's threads on two machines stand under one row, this machine's" do
    home = &%{key: "project:docs", label: "Docs", path: &1}
    far = row("far", by_agent?: true, instance: "annex", home: home.("/there"))
    old = %{last_active_at: DateTime.add(@now, -1, :day), home: home.("/here"), by_agent?: true}

    assert [%{path: "/here"} = docs] = RailTree.build([far, Map.merge(row("near"), old)])
    assert shape([docs]) == [{"Docs", ["far", "near"]}]
    # It is as recent as what stands under it.
    assert docs.last_active_at == old.last_active_at
  end

  test "a lead that an agent started stands on top and takes its own opener" do
    top = row("t", by_agent?: true, leads: ["thread:l"])
    lead = child("l", "t", lead?: true, leads: ["thread:l"])
    assert build([top, lead]) == [{"l", ["t"]}]
  end

  test "a ring opens at its oldest row, which goes to the lead when it has one" do
    at = &DateTime.add(@now, &1, :day)
    a = child("a", "b", created_at: at.(-1))
    b = child("b", "c", created_at: at.(-3))
    c = child("c", "a", created_at: at.(-2))
    assert build([a, b, c]) == [{"b", [{"a", ["c"]}]}]
    assert build([child("self", "self")]) == ["self"]

    lead = row("l", lead?: true)
    b = Map.put(b, :leads, ["thread:l"])
    assert build([a, b, c, lead]) == [{"l", [{"b", [{"a", ["c"]}]}]}]
  end

  test "a parent that moved is found on the other machine, or else where it was" do
    child = child("child", "old")
    old = row("old", moved_to: "annex:thread:new")
    new = %{key: "annex:thread:new", label: "new", presence: :idle}

    assert build([child, old, new]) == ["old", {"new", ["child"]}]
    assert build([child, new], known: %{"thread:old" => old}) == [{"new", ["child"]}]
    assert build([child, old]) == [{"old", ["child"]}]
  end

  test "rows of two domains never nest" do
    rows = [
      row("a", domain: :work),
      child("b", "a", domain: :personal),
      child("c", "b", domain: :work),
      child("asks", "a", domain: nil)
    ]

    assert build(rows) == [{"a", ["c", "asks"]}, "b"]
  end

  test "a lifted row stands on top with what is under it, and counts there alone" do
    rows = [
      row("a"),
      child("b", "a", presence: :waiting),
      child("c", "b", presence: :working, ref: "T-1", helpers: [%{presence: :working}])
    ]

    trees = RailTree.build(rows, lifted: &(&1.presence == :waiting))
    assert shape(trees) == ["a", {"b", ["c"]}]

    rows = by_label(trees)
    assert rows["b"].above.label == "a"
    assert rows["a"].active == RailTree.none()
    assert rows["b"].active == %{threads: 0, workers: 1, helpers: 1}
    assert rows["c"].active == %{threads: 0, workers: 0, helpers: 1}
    assert RailTree.active_count(rows["b"]) == 2

    # What it came from is not done yet, so it neither ages nor can be put away.
    assert Enum.map(~w(a b c), &RailTree.works_below?(rows[&1])) == [true, true, true]
  end

  # The rule above all others. Settled, snoozed, archived and filtered parents are the ones
  # with no row, and an older machine sends rows that say nothing of where they stand.
  test "every row is drawn exactly once, whatever the tree" do
    for seed <- 1..3_000 do
      :rand.seed(:exsss, seed)
      {rows, known} = random_view()
      drawn = rows |> RailTree.build(known: known, lifted: & &1.lift?) |> RailTree.rows()
      {homes, drawn} = Enum.split_with(drawn, &String.starts_with?(&1.key, "project:"))
      keys = Enum.map(drawn, & &1.key)

      assert Enum.sort(keys) == rows |> Enum.map(& &1.key) |> Enum.sort(), "seed #{seed}"
      assert homes == Enum.uniq_by(homes, & &1.key), "seed #{seed}"
      assert Enum.all?(homes, &(&1.under != [])), "seed #{seed}"

      # What a row counts is what works among the rows it unfolds to.
      for row <- drawn do
        busy = row.under |> RailTree.rows() |> Enum.count(&(&1.presence in [:working, :waiting]))
        assert RailTree.active_count(row) == busy, "seed #{seed}"
      end
    end
  end

  defp random_view do
    n = :rand.uniform(14)
    machines = ["", "", "annex:", "depot:"]
    keys = for i <- 1..n, do: Enum.random(machines) <> "thread:#{i}"
    lead = Enum.random(keys)

    all =
      for key <- keys do
        %{
          key: key,
          label: key,
          presence: Enum.random([:idle, :off, :working, :waiting, :stuck]),
          domain: Enum.random([nil, :work, :work, :personal]),
          created_at: Enum.random([nil, DateTime.add(@now, -:rand.uniform(9), :day)]),
          lift?: :rand.uniform(5) == 1
        }
        |> Map.merge(random_place(key, keys, lead))
      end

    {shown, hidden} = Enum.split_with(all, fn _row -> :rand.uniform(4) > 1 end)
    {shown, Map.new(hidden, &{&1.key, &1})}
  end

  defp random_place(key, keys, lead) do
    if :rand.uniform(6) == 1 do
      %{}
    else
      %{
        up: Enum.take_random(["thread:nowhere" | keys], :rand.uniform(3) - 1),
        moved_to: Enum.random([nil, nil, nil, Enum.random(keys)]),
        lead?: key == lead,
        by_agent?: :rand.uniform(3) > 1,
        leads: Enum.random([[], [lead]]),
        home: Enum.random([nil, %{key: "project:p", label: "P"}])
      }
    end
  end
end
