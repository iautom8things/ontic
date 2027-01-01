defmodule Ontic.Usage.EntriesTest do
  use Ontic.DataCase, async: true

  @moduletag :web_platform

  import Ecto.Query

  alias Ontic.{Agents, Repo}
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Usage.{Entries, Entry, Filler}

  @at ~U[2027-01-01 10:07:30.000000Z]

  setup do
    pm = Agents.get("triage-pm")

    session =
      Repo.insert!(%Session{
        agent_id: pm.id,
        agent_version_id: Agents.current_version(pm).id,
        kind: :chat,
        harness: :codex,
        model: "gpt-6.3-astra",
        profile: "work",
        domain: :work,
        status: :running
      })

    %{session: session}
  end

  defp turn!(session, seq, attrs \\ %{}) do
    Repo.insert!(
      struct!(%Turn{session_id: session.id, seq: seq, by: :owner, started_at: @at}, attrs)
    )
  end

  defp end!(session, seq, usage, at \\ @at) do
    turn!(session, seq)
    ended = %{seq: seq, ended_at: at, stop_reason: "end_turn", usage: usage}
    :ok = Records.apply!(session, {:turn_ended, ended})
    ended
  end

  defp entries(session),
    do: Repo.all(from e in Entry, where: e.session_id == ^session.id, order_by: e.bucket_at)

  @tag spec: "ontic.usage.spend"
  test "the sums of the database cost what the single entries do", %{session: s} do
    gemini = fn write ->
      %{"model" => "gemini-4-neon", "input" => 1_000, "cache_write" => write}
    end

    claude = %{"model" => "claude-opus-5-5", "service_tier" => "standard", "input" => 10}
    five = Map.merge(claude, %{"cache_write" => 7, "cache_write_5m" => 7})

    uses = [
      # Its cache writes have a price from January 12 on.
      {gemini.(0), ~U[2027-01-11 23:20:00Z]},
      {gemini.(500), ~U[2027-01-11 23:50:00Z]},
      {gemini.(500), ~U[2027-01-12 00:00:00Z]},
      {claude, @at},
      {five, @at},
      {Map.put(claude, "cache_write", 9), DateTime.add(@at, 1, :hour)},
      {%{"cost_usd" => 0.25, "output" => 3}, @at},
      {%{"cost_usd" => 0.5, "output" => 3}, DateTime.add(@at, 1, :hour)},
      {%{"output" => 11}, @at}
    ]

    for {usage, at} <- uses, do: Entries.add!(s, usage, at)

    cost = fn entries ->
      for entry <- entries, reduce: {0.0, 0} do
        {usd, unpriced} ->
          case Entries.price(entry) do
            {:ok, price} -> {usd + price, unpriced}
            :unknown -> {usd, unpriced + entry.input + entry.cache_write + entry.output}
          end
      end
    end

    {usd, unpriced} = cost.(entries(s))
    assert {summed, ^unpriced} = cost.(Entries.sums([s.id]))
    assert_in_delta summed, usd, 1.0e-9
    assert unpriced == 1_500 + 19 + 11
    assert {_usd, 0} = cost.(Entries.sums([s.id], ~U[2027-01-12 00:00:00Z]))

    # Apart by day they come to the same.
    days = Entries.add_up(from(e in Entry, where: e.session_id == ^s.id), :day)
    assert {by_day, ^unpriced} = cost.(days)
    assert_in_delta by_day, usd, 1.0e-9

    assert days |> Enum.map(&DateTime.to_date(&1.bucket_at)) |> Enum.uniq() |> Enum.sort(Date) ==
             [~D[2027-01-01], ~D[2027-01-11], ~D[2027-01-12]]
  end

  @tag spec: "ontic.usage.entries"
  test "turns add up by quarter, model, tier and length, and each counts once", %{session: s} do
    part = fn model, tier, n ->
      %{"model" => model, "model_confirmed" => true, "service_tier" => tier} |> Map.merge(n)
    end

    parts = [
      part.("gpt-6.3-astra", "priority", %{"input" => 100, "output" => 10, "band" => "short"}),
      part.("gpt-6-luna", nil, %{"input" => 7})
    ]

    usage = %{"input" => 107, "output" => 10, "model" => "gpt-6.3-astra", "parts" => parts}
    ended = end!(s, 1, usage)
    # A second end of one turn changes nothing.
    :ok = Records.apply!(s, {:turn_ended, ended})
    end!(s, 2, usage, ~U[2027-01-01 10:14:59.000000Z])
    end!(s, 3, usage, ~U[2027-01-01 10:15:00.000000Z])

    rows = entries(s)
    assert length(rows) == 4
    assert rows |> Enum.map(& &1.turns) |> Enum.sum() == 3
    assert Enum.sum_by(rows, & &1.input) == 3 * 107

    assert %{input: 200, output: 20, turns: 2, band: "short", filled: false, assumed: false} =
             Enum.find(rows, &(&1.tier == "priority" and &1.bucket_at.minute == 0))

    # Fast: 200 in at 16 and 20 out at 80 dollars a million.
    first = Enum.find(rows, &(&1.tier == "priority" and &1.bucket_at.minute == 0))
    assert {:ok, usd} = Entries.price(first)
    assert_in_delta usd, 0.0048, 1.0e-9
    # The subagent's tier is not known, so its tokens have no price.
    assert Entries.price(Enum.find(rows, &(&1.model == "gpt-6-luna"))) == :unknown
  end

  @tag spec: "ontic.usage.entries"
  test "what a program says its tokens cost stands apart from tokens with no price", %{session: s} do
    end!(s, 1, %{"input" => 5, "model" => "gpt-6.3-astra", "cost_usd" => 0.25})
    end!(s, 2, %{"input" => 6, "model" => "gpt-6.3-astra", "cost_usd" => 0.5})
    end!(s, 3, %{"input" => 9, "model" => "gpt-6.3-astra"})

    assert [%{input: 11, reported_usd: 0.75} = said, %{input: 9, reported_usd: nil} = silent] =
             s |> entries() |> Enum.sort_by(& &1.turns, :desc)

    assert Entries.price(said) == {:ok, 0.75}
    assert Entries.price(silent) == :unknown
  end

  @tag spec: "ontic.usage.filled_once"
  test "old turns are filled once, in steps, beside turns that end meanwhile", %{session: s} do
    old = fn seq, usage -> turn!(s, seq, %{ended_at: @at, usage: usage}) end
    # As an earlier Ontic counted them: one model, two models at once, and nothing at all.
    old.(1, %{"input" => 10, "model" => "gpt-6.3-astra", "model_confirmed" => true})

    old.(2, %{
      "input" => 20,
      "model" => "gpt-6.3-astra",
      "models" => ["gpt-6.3-astra", "gpt-6-sol"]
    })

    old.(3, %{})
    open = turn!(s, 4)

    assert Entries.fill(2) == 2
    # One ends live between two steps.
    ended = %{seq: 4, ended_at: @at, stop_reason: "end_turn", usage: %{"input" => 1}}
    :ok = Records.apply!(s, {:turn_ended, ended})
    assert Entries.fill(2) == 1
    assert Entries.fill(2) == 0

    sums = fn -> Enum.sum_by(entries(s), & &1.input) end
    assert sums.() == 31
    assert [10, 20] = for(%{filled: true} = e <- entries(s), do: e.input) |> Enum.sort()
    # No model is guessed where several answered.
    assert %{model: nil} = Enum.find(entries(s), &(&1.input == 20))
    assert Repo.reload!(open).usage_counted == "live"

    # It can be taken out and filled again, and leaves what ended live alone.
    :ok = Entries.unfill!()
    assert sums.() == 1
    assert Entries.fill() == 3
    assert sums.() == 31
  end

  @tag spec: "ontic.usage.filled_once"
  test "the filler counts what is there and ends", %{session: s} do
    turn!(s, 1, %{ended_at: @at, usage: %{"input" => 10}})
    state = %{pause: 1}
    assert {:noreply, ^state} = Filler.handle_info(:step, state)
    assert_receive :step
    assert {:stop, :normal, ^state} = Filler.handle_info(:step, state)
    assert [%{input: 10, filled: true}] = entries(s)
  end

  @tag spec: "ontic.usage.entries"
  test "the table leaves no history" do
    refute is_map_key(Ontic.Ledger.Triggers.audited(), "usage_entries")
  end
end
