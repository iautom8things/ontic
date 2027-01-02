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

  test "a compaction counts once, and the newest 50 rows stay" do
    row = &%{"id" => "c-#{&1}"}

    {rows, total} =
      Enum.reduce([1 | Enum.to_list(1..60)], {nil, nil}, fn n, {rows, total} ->
        Fill.add(rows, total, row.(n))
      end)

    assert total == 60
    assert length(rows) == 50
    assert hd(rows) == row.(60)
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
