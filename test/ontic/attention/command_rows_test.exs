defmodule Ontic.Attention.CommandRowsTest do
  # Which command routines wait on Home, under which id, and what puts them away
  # (ontic.command_routines.req.home).
  use Ontic.DataCase, async: true

  @moduletag :attention

  alias Ontic.{Attention, Projects, Spaces}
  alias Ontic.Attention.{Commands, Row}
  alias Ontic.CommandRoutines.{Routine, Run}
  alias OnticWeb.DomainFocus

  @now ~U[2026-12-26 09:00:00.000000Z]
  @since ~U[2026-12-24 04:47:00.000000Z]

  defp routine!(fields \\ []) do
    %Routine{name: "Nightly tests", script: "make test", domain: :work, cron: "47 4 * * *"}
    |> struct!(fields)
    |> Repo.insert!()
  end

  defp failing!(fields \\ []),
    do: routine!(Keyword.merge([failing_since: @since, failed_runs: 3], fields))

  defp run!(routine, fields) do
    %Run{
      routine_id: routine.id,
      trigger: "scheduled",
      name: routine.name,
      script: routine.script,
      folder: "~",
      time_limit_minutes: 240,
      started_at: DateTime.add(@now, -3600),
      finished_at: DateTime.add(@now, -60),
      outcome: "ok"
    }
    |> struct!(fields)
    |> Repo.insert!()
  end

  defp failed!(routine, fields \\ []) do
    run!(routine, [outcome: "failed", exit_code: 1, reason: "Exit code 1."] ++ fields)
  end

  defp said!(routine, text, fields \\ []),
    do: run!(routine, Keyword.merge([tell: "home", tell_kind: "result", result: text], fields))

  defp rows(now \\ @now) do
    [cards: [], agents: false, fleet: false, now: now]
    |> Attention.state()
    |> then(&(&1.rows ++ &1.notes))
    |> Enum.filter(&(&1.kind in [:failed_command, :command_result]))
  end

  defp set!(record, changes), do: record |> Ecto.Changeset.change(changes) |> Repo.update!()

  describe "a routine that fails" do
    @tag spec: "ontic.command_routines.req.home"
    @tag spec: "ontic.attention.command_rows"
    test "waits in one row that names its newest failed run" do
      routine = failing!()
      failed!(routine, finished_at: DateTime.add(@now, -86_400))
      newest = failed!(routine, last_line: "3 suites failed")
      run!(routine, outcome: "stopped", finished_at: @now)
      run!(routine, trigger: "test", outcome: "failed", finished_at: @now)

      assert [%Row{group: :retry, action: :retry, at: @since} = row] = rows()
      assert row.title == "Nightly tests failed"
      assert row.data.run.id == newest.id
      assert row.data.run.last_line == "3 suites failed"

      # Every page reads the rows, so no script travels with them.
      assert row.data.routine.script == nil and row.data.run.script == nil
    end

    @tag spec: "ontic.command_routines.req.home"
    test "gets a new row id with each streak" do
      routine = failing!()
      assert [%{id: first}] = rows()
      assert first == "command-fail-#{routine.id}-#{DateTime.to_unix(@since)}"

      again = DateTime.add(@since, 86_400)
      set!(routine, failing_since: again)
      assert [%{id: second}] = rows()
      assert second == "command-fail-#{routine.id}-#{DateTime.to_unix(again)}"
    end

    @tag spec: "ontic.command_routines.req.home"
    @tag spec: "ontic.attention.command_rows"
    test "put away stays away for 6 days, and a new streak waits again" do
      seen = DateTime.add(@since, 3600)
      routine = failing!(failure_seen_at: seen)

      assert rows(DateTime.add(seen, 6 * 86_400 - 1)) == []
      assert [%{kind: :failed_command}] = rows(DateTime.add(seen, 6 * 86_400))

      set!(routine, failing_since: DateTime.add(seen, 60))
      assert [%{kind: :failed_command}] = rows(DateTime.add(seen, 120))
    end

    test "waits only while it is on" do
      failing!(enabled: false)
      failing!(deleted_at: @now)
      routine!()
      assert rows() == []
    end

    @tag spec: "ontic.command_routines.req.home"
    test "reads that it has not run once three slots were missed" do
      routine = failing!(failed_runs: 1, missed_runs: 3)
      failed!(routine)
      run!(routine, outcome: "missed", reason: "Missed while this machine was off")

      assert [%{title: "Nightly tests has not run", data: %{run: nil}}] = rows()

      set!(routine, missed_runs: 2)
      assert [%{title: "Nightly tests failed", data: %{run: %Run{}}}] = rows()
    end
  end

  describe "what a run said" do
    @tag spec: "ontic.command_routines.req.home"
    @tag spec: "ontic.attention.command_rows"
    test "waits when nobody was picked or the agent was not reached, until it is put away" do
      for tell <- [nil, "pending", "sent", "same"], do: said!(routine!(), "Quiet", tell: tell)
      said!(routine!(deleted_at: @now), "Gone")
      home = said!(routine!(), "# 3 suites failed\n\na, b, c\n")
      failed = said!(routine!(name: "Backup"), nil, tell: "failed", tell_kind: "asked")

      assert %{home.id => "3 suites failed", failed.id => "Backup finished"} ==
               Map.new(rows(), &{&1.data.run.id, &1.title})

      assert Enum.all?(rows(), &match?(%{group: :thumbs_up, action: :dismiss}, &1))
      assert "command-result-#{home.id}" in Enum.map(rows(), & &1.id)

      for run <- [home, failed], do: set!(run, seen_at: @now)
      assert rows() == []
    end

    @tag spec: "ontic.command_routines.req.home"
    test "takes one row per routine: the newest, and none once that is put away" do
      routine = routine!()
      said!(routine, "Old", finished_at: DateTime.add(@now, -7200))
      newest = said!(routine, "New")

      assert [%{title: "New"}] = rows()
      set!(newest, seen_at: @now)
      assert rows() == []
    end

    @tag spec: "ontic.command_routines.req.home"
    test "goes with the failure while the routine fails" do
      routine = failing!()
      run = failed!(routine, tell: "home", tell_kind: "result", result: "a, b, c")

      assert [%{kind: :failed_command, data: %{said: %{id: id, result: "a, b, c"}}}] = rows()
      assert id == run.id

      set!(routine, failure_seen_at: @now)
      assert [%{kind: :command_result, title: "a, b, c"}] = rows()
    end
  end

  @tag spec: "ontic.command_routines.req.home"
  test "split/1 cuts the headline off, and leaves a long first line whole in the text" do
    assert Commands.split("One line") == {"One line", ""}
    assert Commands.split("\n## Head\n\n- a\n- b\n") == {"Head", "- a\n- b"}
    assert Commands.split(nil) == {nil, ""}

    long = String.duplicate("word ", 40) <> "end"
    assert {headline, ^long} = Commands.split(long)
    assert String.length(headline) == 120 and String.ends_with?(headline, "…")
  end

  @tag spec: "ontic.attention.command_rows"
  test "the page's focus reads the routine's project, else its own domain" do
    {:ok, space} = Spaces.create(:work, "Lab")

    project = fn slug, space_id ->
      u = System.unique_integer([:positive])

      {:ok, project} =
        Projects.create(:owner, %{name: "#{slug} #{u}", slug: "#{slug}-#{u}", domain: :work})

      if space_id, do: {:ok, _} = Spaces.move_project(project.id, space_id)
      project
    end

    said!(routine!(domain: :personal), "Personal")
    said!(routine!(project_id: project.("inside", space.id).id), "Inside")
    said!(routine!(project_id: project.("outside", nil).id), "Outside")
    failing!(domain: :personal, name: "Backup")

    shown = fn focus ->
      lookup = DomainFocus.lookup(focus: focus)
      in_focus? = &DomainFocus.matches?(DomainFocus.domain_of(&1, lookup), focus)
      for row <- rows(), in_focus?.(row), into: MapSet.new(), do: row.title
    end

    assert shown.(:work) == MapSet.new(["Inside", "Outside"])
    assert shown.(:personal) == MapSet.new(["Personal", "Backup failed"])
    assert shown.({:space, space.slug}) == MapSet.new(["Inside"])

    assert %{work: 2, personal: 2, all: 4} = DomainFocus.waiting_by(rows())
    assert DomainFocus.waiting_by(rows())[{:space, space.slug}] == 1
  end

  test "no batch of Home takes a command's row" do
    failing!()
    said!(routine!(), "Text")

    assert %{thumbs_up: [], ack: [], stale: []} =
             Attention.batch_candidates(rows(), now: DateTime.add(@now, 30 * 86_400))
  end
end
