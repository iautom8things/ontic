defmodule Ontic.Sessions.FillTest do
  use Ontic.DataCase, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.runtime.session.req.context_fill"

  alias Ontic.Repo
  alias Ontic.Runtime.Records
  alias Ontic.Runtime.Session.Core
  alias Ontic.Sessions.{Fill, Session}
  alias Ontic.ToolsHelpers

  @now ~U[2027-01-02 11:00:00.000000Z]

  describe "the list of compactions" do
    @describetag spec: "ontic.runtime.session.req.compactions_backfill"

    defp row(id, minute, more \\ %{}) do
      at = DateTime.add(@now, minute, :minute)
      info = Map.merge(%{message_id: id, pre_tokens: 178_204, post_tokens: 34_118}, more)
      Fill.compaction(info, "s-1", at)
    end

    defp ids(rows), do: Enum.map(rows, & &1["id"])

    test "keeps the newest 50 of 60 and counts them all, and an old one told again adds none" do
      all = for n <- 1..60, do: row("g-1:#{n}", n)

      {rows, total} =
        Enum.reduce(all, {nil, nil}, fn row, {rows, n} -> Fill.add(rows, n, row) end)

      assert {length(rows), total} == {50, 60}
      assert ids(rows) == for(n <- 60..11//-1, do: "g-1:#{n}")
      for replayed <- all, do: assert(Fill.add(rows, total, replayed) == {rows, total})

      assert {^rows, 60} = Fill.merge(rows, all)
      assert {^rows, 60} = Fill.merge(nil, Enum.shuffle(all))
    end

    test "segment 3 of two Grok conversations is two rows" do
      {rows, total} = Fill.merge([row("g-1:3", 1)], [row("g-2:3", 1)])
      assert {Enum.sort(ids(rows)), total} == {["g-1:3", "g-2:3"], 2}
    end

    test "a number that one of the two lacks comes from the other" do
      live = row("cb-1", 0, %{trigger: :auto, post_tokens: nil})
      read = %{row("cb-1", 0, %{pre_tokens: nil}) | "session_id" => "s-0"}
      assert {[one], 1} = Fill.merge([live], [read])
      assert %{"trigger" => "auto", "pre_tokens" => 178_204, "post_tokens" => 34_118} = one
      assert one["session_id"] == "s-1"
    end

    test "Codex's other name for one is the same compaction, and for no other program" do
      live = row("item_7", 0, %{conversation: "t-1"})
      read = %{live | "id" => "t-1:0193", "at" => "2027-01-02T11:00:02.500000Z"}
      assert {[%{"id" => "t-1:0193"}], 1} = Fill.merge([live], [read], twins: true)
      assert {[_, _], 2} = Fill.merge([live], [read])
      later = %{read | "at" => "2027-01-02T11:09:00.000000Z"}
      assert {[_, _], 2} = Fill.merge([live], [later], twins: true)
    end

    test "one told after later replies leaves their reading" do
      fill = %{"used" => 31_000, "at" => "2027-01-02T11:00:00.000000Z"}
      info = %{post_tokens: 28_386, at: "2027-01-02T10:59:00Z"}
      assert Fill.compacted(fill, info, @now) == fill

      assert %{"used" => 28_386} =
               Fill.compacted(fill, %{info | at: "2027-01-02T11:00:09Z"}, @now)
    end
  end

  describe "read/1" do
    test "the room left is up to where the program compacts, else up to the window" do
      fill = %{"used" => 108_400, "window" => 200_000}
      assert %{percent: 54, headroom: 91_600, auto_compact_at: nil} = Fill.read(%{fill: fill})

      at = Map.put(fill, "auto_compact_at", 180_000)
      assert %{headroom: 71_600, auto_compact_at: 180_000} = Fill.read(%{fill: at})
      assert %{headroom: 0} = Fill.read(%{fill: %{at | "used" => 190_000}})
    end

    test "an earlier automatic compaction is history, one they asked for is none" do
      rows = [
        %{"trigger" => "manual", "pre_tokens" => 9},
        %{"trigger" => "auto", "pre_tokens" => 231_020}
      ]

      read = Fill.read(%{fill: %{"used" => 1, "window" => 256_000}, compactions: rows})
      assert %{last_auto: 231_020, auto_compact_at: nil, headroom: 255_999} = read
    end

    test "no window is guessed, and no share passes 100" do
      assert %{used: 142_300, percent: nil, headroom: nil} =
               Fill.read(%{fill: %{"used" => 142_300}})

      assert %{percent: 100, headroom: 0, tone: :stuck} =
               Fill.read(%{fill: %{"used" => 1_003_900, "window" => 1_000_000}})

      assert %{used: nil, percent: nil, at: nil} = Fill.read(nil)
    end

    test "the tone turns at 80 and at 90 percent" do
      assert Enum.map([nil, 79, 80, 89, 90], &Fill.tone/1) == [:quiet, :quiet, :ink, :ink, :stuck]
    end
  end

  test "another machine sends numbers and a time, and an older one sends two of them" do
    assert Fill.decode(%{"used" => 5, "window" => 10}) == %{"used" => 5, "window" => 10}
    sent = %{"used" => 5, "input" => "<b>", "window" => -1, "at" => "soon", "x" => 1}
    assert Fill.decode(sent) == %{"used" => 5}
    assert Fill.decode(nil) == nil
    assert Fill.json(nil) == %{}
  end

  describe "the session" do
    defp run(core, inputs) do
      Enum.reduce(inputs, {core, []}, fn input, {core, effects} ->
        {core, more} = Core.handle(core, input)
        {core, effects ++ more}
      end)
    end

    defp event(event), do: {:event, event, @now}

    defp apply_all!(session, effects) do
      for {:record, {kind, _} = record} <- effects,
          kind in [:turn_started, :turn_ended, :fill, :compacted],
          do: Records.apply!(session, record)

      Repo.get!(Session, session.id)
    end

    setup do
      %{session: ToolsHelpers.session!(ToolsHelpers.seed!().pm)}
    end

    test "keeps the last reading of two turns, and tells its pages at once", %{session: session} do
      core = Core.new(id: session.id)

      turn = fn used ->
        [
          event({:turn_started, %{by: :agent}}),
          event({:fill, %{used: used, window: 200_000}}),
          event({:turn_done, %{stop: :end_turn}})
        ]
      end

      {core, effects} = run(core, turn.(100_000) ++ turn.(108_400))

      assert [%{"used" => 100_000}, %{"used" => 108_400}] =
               for({:broadcast, {:fill, fill}} <- effects, do: fill)

      row = apply_all!(session, effects)
      assert %{"used" => 108_400, "window" => 200_000, "at" => _} = row.fill
      assert row.fill == core.fill
      assert row.usage == %{}
      assert {row.compactions, row.compactions_total} == {nil, nil}
    end

    test "a compaction takes the old number away and is stored once", %{session: session} do
      core =
        Core.new(id: session.id, fill: %{"used" => 178_204, "input" => 4, "window" => 200_000})

      info = %{message_id: "c-1", trigger: :auto, pre_tokens: 178_204}
      compacted = event({:compacted, info})
      {core, effects} = run(core, [compacted, compacted])

      assert %{"window" => 200_000, "at" => _} = core.fill
      refute is_map_key(core.fill, "used") or is_map_key(core.fill, "input")

      # A page that hears of it finds the row written.
      assert [:record, :broadcast | _] =
               for({kind, {what, _}} <- effects, what in [:compacted, :event, :fill], do: kind)

      row = apply_all!(session, effects)
      assert row.compactions_total == 1
      assert row.compactions_backfilled_at == nil

      assert [%{"id" => "c-1", "trigger" => "auto", "pre_tokens" => 178_204} = kept] =
               row.compactions

      assert kept["session_id"] == session.id
      assert Map.keys(kept) == ~w(at id post_tokens pre_tokens session_id trigger)
      assert %{last_auto: 178_204, used: nil} = Fill.read(row)
    end

    test "one with a made up id is not stored, and its transcript is read again", %{
      session: session
    } do
      session |> Ecto.Changeset.change(compactions_backfilled_at: @now) |> Repo.update!()
      info = %{message_id: "compact-1", made_up_id?: true, post_tokens: 34_118}
      {_core, effects} = run(Core.new(id: session.id), [event({:compacted, info})])

      assert %{compactions: nil, compactions_total: nil, compactions_backfilled_at: nil} =
               row = apply_all!(session, effects)

      assert row.fill["used"] == 34_118
    end

    test "no row stored and an empty list are told apart", %{session: session} do
      assert %{compactions: nil, fill: nil} = Repo.get!(Session, session.id)
      session |> Ecto.Changeset.change(compactions: []) |> Repo.update!()
      assert %{compactions: []} = Repo.get!(Session, session.id)
    end
  end
end
