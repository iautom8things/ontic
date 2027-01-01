defmodule Ontic.Usage.WorkLinksTest do
  # Which pull request a session worked on, and when.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.usage.work_links"

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{Ledger, Retention, ToolsHelpers}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Usage.WorkLinks
  alias Ontic.Workers.{Track, Worker}

  @repo "harbor/quay"
  @day ~U[2026-12-01 00:00:00.000000Z]

  setup do
    s = ToolsHelpers.seed!()
    %{pm: s.pm, session: ToolsHelpers.session!(s.pm)}
  end

  defp at(hour), do: DateTime.add(@day, hour, :hour)
  defp opened!(s, n, hour), do: WorkLinks.opened!(s.id, @repo, n, at(hour))
  defp touched!(s, what, hour), do: WorkLinks.touched!(s.id, what, at(hour))

  defp watch!(number, status, hour, more \\ []) do
    row = %Watch{
      repo_slug: @repo,
      pr_number: number,
      domain: :work,
      target_kind: :worker,
      target_ref: "app-1",
      status: status,
      details: %{"title" => "Work #{number}", "head_ref" => "branch-#{number}"},
      inserted_at: at(hour),
      updated_at: at(hour),
      state_changed_at: at(hour),
      expires_at: at(hour + 24)
    }

    Repo.insert!(struct!(row, more))
  end

  # Each span as the hour it starts at and the number that counts.
  defp spans(sessions) do
    for span <- sessions |> Enum.map(& &1.id) |> WorkLinks.log() |> WorkLinks.spans() do
      {span.from && DateTime.diff(span.from, @day, :hour), span.pull && elem(span.pull, 1)}
    end
  end

  test "use counts for the one being written, then while it is open, up to its merge", c do
    opened!(c.session, 1, 2)
    WorkLinks.ended!(watch!(1, :merged, 5))
    opened!(c.session, 2, 8)
    WorkLinks.ended!(watch!(2, :merged, 9))
    assert spans([c.session]) == [{nil, 1}, {5, 2}, {9, nil}]
    assert spans([]) == [{nil, nil}]
  end

  test "of two that are open the one touched last counts", c do
    opened!(c.session, 1, 1)
    opened!(c.session, 2, 2)
    touched!(c.session, {nil, 1}, 3)
    touched!(c.session, {@repo, 1}, 4)
    WorkLinks.ended!(watch!(1, :merged, 5))
    # A word on one that merged does not open it again.
    touched!(c.session, {nil, 1}, 6)
    assert spans([c.session]) == [{nil, 1}, {2, 2}, {3, 1}, {5, 2}]
  end

  test "one that was closed counts again once it is touched, and another's from the touch on",
       c do
    opened!(c.session, 1, 1)
    WorkLinks.ended!(watch!(1, :closed, 2))
    touched!(c.session, {nil, 1}, 4)
    assert spans([c.session]) == [{nil, 1}, {2, nil}, {4, 1}]

    other = ToolsHelpers.session!(c.pm)
    touched!(other, {@repo, 7}, 3)
    touched!(other, {nil, 99}, 4)
    assert spans([other]) == [{nil, nil}, {3, 7}]
  end

  test "one that is closed a second time ended then", c do
    opened!(c.session, 1, 1)
    WorkLinks.ended!(watch!(1, :closed, 2))
    touched!(c.session, {nil, 1}, 4)
    first = Repo.get_by!(WorkLinks, event: :closed)
    WorkLinks.ended!(watch!(1, :closed, 6))
    assert spans([c.session]) == [{nil, 1}, {6, nil}]
    # Linked machines read on by id, and hear of it so.
    assert Repo.get_by!(WorkLinks, event: :closed).id > first.id
    # An older word on it changes nothing.
    WorkLinks.ended!(watch!(1, :closed, 3))
    assert spans([c.session]) == [{nil, 1}, {6, nil}]
  end

  test "a push counts for the open one whose branch it names", c do
    for n <- [1, 2], do: watch!(n, :active, n)
    opened!(c.session, 1, 1)
    opened!(c.session, 2, 2)
    touched!(c.session, {:branch, ["branch-1"]}, 3)
    touched!(c.session, {:branch, ["elsewhere"]}, 4)
    assert spans([c.session]) == [{nil, 1}, {2, 2}, {3, 1}]
  end

  test "what a command works on", _c do
    assert Track.touched("cd /tmp && gh pr merge 12 --squash") == [{nil, 12}]

    assert Track.touched("gh pr edit https://github.com/Harbor/Quay/pull/3 -b 'see 4'") == [
             {@repo, 3}
           ]

    assert Track.touched("gh pr comment 5 -R harbor/quay --body 7") == [{@repo, 5}]
    assert Track.touched("git push -u origin HEAD:work") == [{:branch, ["work"]}]

    for reads <- ["gh pr view 12", "gh pr checks 12", "git push", "echo 'gh pr merge 12'"],
        do: assert(Track.touched(reads) == [])
  end

  test "a session's own calls are kept beside it", c do
    call = fn command, output ->
      %{name: "Bash", input: %{"command" => command}, output: output}
    end

    made = "https://github.com/#{@repo}/pull/4\n"
    assert WorkLinks.note(c.session, call.("gh pr create --fill", made)) == :ok

    assert eventually(fn ->
             match?([%{event: :opened, pr_number: 4}], WorkLinks.log([c.session.id]))
           end)

    assert WorkLinks.note(c.session, call.("ls", "")) == :ok
    assert WorkLinks.note(c.session, nil) == :ok
  end

  test "what a watch knew is kept before it goes, once", c do
    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        row = %Worker{
          ticket_ref: "app-1",
          title: "Read the moon",
          repo: "/tmp/x",
          status: :started
        }

        {:ok, Repo.insert!(%{row | domain: :work, pr_number: 1, session_id: c.session.id})}
      end)

    watch!(1, :merged, 5, inserted_at: at(1))
    # It watched this one and did not open it.
    watch!(2, :merged, 6, inserted_at: at(1))
    for _ <- 1..2, do: assert(Retention.clean(DateTime.add(@day, 90, :day)) == :ok)

    assert Repo.aggregate(Watch, :count) == 0
    assert [%{event: :opened}, %{event: :merged, title: "Work 1"}] = WorkLinks.log([c.session.id])
    assert spans([c.session]) == [{nil, 1}, {5, nil}]
  end
end
