defmodule Ontic.Usage.SummaryTest do
  use Ontic.DataCase, async: true

  @moduletag :ops

  alias Ontic.{Repo, ToolsHelpers}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Usage.Summary

  # Far past every row another test or the seeds write, so only this
  # test's turns fall in range.
  @now ~U[2031-01-15 12:00:00.000000Z]

  setup do
    %{pm: pm, triage: triage} = ToolsHelpers.seed!()
    %{pm: pm, triage: triage}
  end

  @tag spec: "ontic.web.shell.req.usage_summary"
  test "sums usage by harness/profile across ranges, respects domain focus and projects, and lists quota pauses",
       %{pm: pm, triage: triage} do
    claude = session!(pm, :claude, "personal", :personal, project_id: nil)
    codex = session!(pm, :codex, "work", :work, project_id: triage.id)
    agy = session!(pm, :antigravity, "personal", :personal, project_id: nil)

    turn!(claude, 1, hours(2), %{
      "input" => 100,
      "cache_read" => 1_000,
      "cache_write" => 50,
      "output" => 20,
      "cost_usd" => 0.5,
      "context_used" => -5_000,
      "model" => "claude-opus-5-5",
      "models" => ["claude-opus-5-5", "claude-haiku-5-5"],
      "model_confirmed" => true,
      "binary_version" => "2.1.358"
    })

    turn!(claude, 2, hours(48), %{"input" => 10, "output" => 5, "cost_usd" => 0.25})
    turn!(claude, 3, hours(24 * 10), %{"input" => 7})
    turn!(codex, 1, hours(3), %{"input" => 200, "cache_read" => 70, "output" => 30})
    turn!(agy, 1, hours(4), %{"model" => "gemini-4-neon", "model_confirmed" => false})

    session!(pm, :claude, "personal", :personal,
      end_reason: :quota,
      status: :ended,
      started_at: DateTime.add(@now, -30, :day),
      ended_at: DateTime.add(@now, -1, :hour),
      reset_at: DateTime.add(@now, 3, :hour)
    )

    session!(pm, :codex, "work", :work,
      end_reason: :quota,
      status: :ended,
      ended_at: DateTime.add(@now, -2, :hour)
    )

    session!(pm, :claude, "personal", :personal,
      end_reason: :quota,
      status: :ended,
      ended_at: DateTime.add(@now, -9, :day)
    )

    week = Summary.load(:week, :all, now: @now)
    rows = Map.new(week.by_profile, &{&1.harness, &1})

    assert %{
             turns: 2,
             sessions: 1,
             input: 110,
             cache_read: 1_000,
             cache_write: 50,
             output: 25,
             cost_usd: 0.75,
             reported?: true
           } = rows.claude

    assert %{input: 200, cache_read: 70, output: 30, cost_usd: nil, reported?: true} = rows.codex
    assert %{turns: 1, reported?: false, input: 0, cost_usd: nil} = rows.antigravity
    assert %{turns: 4, sessions: 3, input: 310, cost_usd: 0.75, reported?: true} = week.totals
    assert [%{slug: nil, name: nil, input: 110}, %{slug: "triage", input: 200}] = week.by_project

    assert [%{harness: :claude, agent: "Triage PM", cleared?: false}, %{harness: :codex}] =
             week.pauses

    focused = Summary.load(:week, :work, now: @now)
    assert [%{harness: :codex, profile: "work", input: 200}] = focused.by_profile
    assert [%{slug: "triage", input: 200}] = focused.by_project
    assert focused.totals.input == 200
    assert [%{harness: :codex, domain: :work}] = focused.pauses

    day = Summary.load(:day, :all, now: @now)
    assert day.totals.turns == 3
    assert Enum.find(day.by_profile, &(&1.harness == :claude)).input == 100

    month = Summary.load(:month, :all, now: @now)
    assert Enum.find(month.by_profile, &(&1.harness == :claude)).input == 117
    assert length(month.pauses) == 3
  end

  @tag spec: "ontic.web.shell.req.linked_usage"
  test "counts only the sessions it is given, also more than one statement can bind", %{pm: pm} do
    counted = session!(pm, :claude, "work", :work, project_id: nil)
    other = session!(pm, :claude, "work", :work, project_id: nil)

    for {session, input} <- [{counted, 100}, {other, 7}],
        do: turn!(session, 1, hours(2), %{"input" => input})

    many = [counted.id | for(_n <- 1..33_000, do: Ecto.UUID.generate())]

    assert %{totals: %{input: 100, sessions: 1}} =
             Summary.load(:week, :work, now: @now, sessions: many)

    assert %{by_profile: [], pauses: []} = Summary.load(:week, :all, now: @now, sessions: [])
  end

  defp hours(n), do: DateTime.add(@now, -n, :hour)

  defp session!(pm, harness, profile, domain, attrs) do
    ToolsHelpers.session!(
      pm,
      Map.merge(
        %{turn: 0, harness: harness, profile: profile, domain: domain, started_at: hours(1)},
        Map.new(attrs)
      )
    )
  end

  defp turn!(%Session{} = session, seq, at, usage) do
    Repo.insert!(%Turn{
      session_id: session.id,
      seq: seq,
      by: :owner,
      started_at: at,
      project_id: session.project_id,
      usage: usage
    })
  end
end
