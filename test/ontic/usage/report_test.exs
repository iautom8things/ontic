defmodule Ontic.Usage.ReportTest do
  # What a conversation used, told apart, and the same report from another machine.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.usage.report"

  alias Ontic.{Ledger, Projects, Threads, ToolsHelpers}
  alias Ontic.Usage.{Entries, Report}
  alias Ontic.Workers.Worker

  setup do
    ToolsHelpers.clean_secrets(%{})
    s = ToolsHelpers.seed!()
    {:ok, work} = Projects.create(:owner, %{name: "Harbor", domain: :work})
    {:ok, thread} = Threads.create(work, %{title: "Top"}, by: :owner)
    top = ToolsHelpers.session!(s.pm, %{thread_id: thread.id, domain: :work, harness: :claude})
    %{pm: s.pm, key: "thread:" <> thread.id, top: top}
  end

  defp session!(c, kind, attrs) do
    base = %{kind: kind, domain: :work, harness: :claude}
    ToolsHelpers.session!(c.pm, Map.merge(base, Map.new(attrs)))
  end

  defp worker!(ref, title, by) do
    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        row = %Worker{ticket_ref: ref, title: title, repo: "/tmp/x", status: :started}
        {:ok, Repo.insert!(%{row | domain: :work, started_by_session_id: by.id})}
      end)
  end

  defp used!(session, usd, more \\ %{}, at \\ DateTime.utc_now()) do
    usage = %{"input" => 100, "cache_read" => 900, "output" => 20, "cost_usd" => usd}
    Entries.add!(session, Map.merge(usage, more), at)
  end

  test "the parts add up to the whole, and a part can be looked at alone", c do
    opus = %{"model" => "claude-opus-5-6", "model_confirmed" => true}
    used!(c.top, 1.0, opus)
    worker!("app-1", "Read the moon", c.top)
    for _ <- 1..2, do: used!(session!(c, :worker, ticket_ref: "app-1"), 2.0, opus)
    helper = session!(c, :helper, parent_session_id: c.top.id, title: "Check the tide")

    # At $40 for a million tokens it costs $0.50, on the word of who started it.
    astra = %{"model" => "gpt-6.3-astra", "service_tier" => "standard", "band" => "short"}
    Entries.add!(helper, Map.put(astra, "output", 12_500), DateTime.utc_now())
    Entries.add!(helper, %{"output" => 30}, DateTime.utc_now())

    report = Report.read(c.key, "all")
    assert %{usd: 5.5, unpriced: 30, all: 15_590} = Report.total(report.lines)
    assert %{usd: 1.0} = report |> Report.of("own") |> Report.total()

    assert [
             %{id: "worker:app-1", name: "Read the moon", usd: 4.0, kind: :worker},
             %{name: "Check the tide", usd: 0.5, unpriced: 30, kind: :helper}
           ] = Report.started(report)

    assert [
             %{model: "claude-opus-5-6", usd: 5.0, assumed: false},
             %{assumed: true},
             %{model: nil}
           ] =
             Report.by_model(report.lines)

    assert length(Report.sessions(report, nil)) == 4
    assert [%{usd: 2.0}, %{usd: 2.0}] = Report.sessions(report, "worker:app-1")
    assert report.exact_from == nil
  end

  test "a period leaves out what was used before it, and who used nothing in it", c do
    old = DateTime.add(DateTime.utc_now(), -3, :day)
    used!(c.top, 1.0)
    used!(session!(c, :helper, parent_session_id: c.top.id), 2.0, %{}, old)

    usd = &(c.key |> Report.read(&1) |> Map.fetch!(:lines) |> Report.total()).usd
    assert {usd.("1h"), usd.("24h"), usd.("7d"), usd.("all")} == {1.0, 1.0, 3.0, 3.0}
    assert Report.started(Report.read(c.key, "24h")) == []

    assert Report.default_period(old) == "all"
    assert Report.default_period(DateTime.add(old, -28, :day)) == "month"
    assert %{day: 1, hour: 0, time_zone: "Etc/UTC"} = Report.since("month")
    assert %{month: 1, day: 1, hour: 0} = Report.since("ytd")
  end

  test "with old turns in it, it says from when the numbers are exact", c do
    old = ~U[2026-11-01 10:00:00Z]
    Entries.add!(c.top, %{"cost_usd" => 1.0}, old, filled: true)
    now = DateTime.utc_now()
    used!(c.top, 1.0, %{}, now)
    assert DateTime.compare(Report.read(c.key, "all").exact_from, old) == :gt
    assert Report.read(c.key, "24h").exact_from == nil
  end

  test "another machine's report joins, and what gave no answer stays as not known", c do
    used!(c.top, 1.0)
    here = Report.read(c.key, "all")

    far = session!(c, :worker, ticket_ref: "far-1")
    used!(far, 4.0)
    used!(session!(c, :helper, parent_session_id: far.id, title: "Below"), 8.0)

    there = "worker:far-1" |> Report.read("all") |> Jason.encode!() |> Jason.decode!()
    there = %{Report.from_json(there) | away: [%{machine: "third", kind: :worker, id: "x-1"}]}
    asked = [%{kind: :worker, id: "far-1"}, %{kind: :helper, id: "gone"}]
    both = Report.join(here, "annex", asked, %{"worker:far-1" => there})

    assert %{usd: 13.0} = Report.total(both.lines)

    assert [
             %{name: "Below", usd: 8.0, machine: "annex", kind: :helper},
             %{id: "annex/worker:far-1", usd: 4.0, machine: "annex", kind: :worker},
             %{known?: false},
             %{known?: false}
           ] = Report.started(both)

    assert for(m <- both.members, !m.known?, do: m.machine) |> Enum.sort() == ["annex", "third"]
    assert [%{machine: "annex"}] = Report.sessions(both, "annex/worker:far-1")
  end

  test "what is no report is none, and odd parts of one are left out", c do
    assert Report.read("thread:" <> Ecto.UUID.generate(), "all") == nil

    for odd <- [nil, [], %{}, %{"period" => "week", "members" => [1], "lines" => []}],
        do: assert(Report.from_json(odd) == nil)

    used!(c.top, 1.0)
    json = c.key |> Report.read("all") |> Jason.encode!() |> Jason.decode!()
    [line] = json["lines"]
    odd = [line, 4, %{line | "harness" => "other"}, %{line | "member" => "nobody"}]
    odd = [%{line | "usd" => "much", "tokens" => %{"input" => -4}} | odd]

    assert %{lines: [%{usd: nil, tokens: %{input: 0}}, %{usd: 1.0}]} =
             Report.from_json(%{json | "lines" => odd})
  end
end
