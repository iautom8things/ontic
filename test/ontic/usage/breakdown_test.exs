defmodule Ontic.Usage.BreakdownTest do
  # What all sessions used in a time, told apart by what it was for.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.usage.breakdown"

  alias Ontic.{Ledger, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Fleet.RemoteNotify
  alias Ontic.PrWatcher.Watch
  alias Ontic.Threads.Lineage

  alias Ontic.Usage.{
    Breakdown,
    Entries,
    Entry,
    LinkedMachine,
    LinkedSession,
    LinkedWork,
    WorkLinks
  }

  alias Ontic.Workers.Worker

  @repo "harbor/quay"
  @day ~U[2026-12-01 00:00:00.000000Z]
  @annex "0199a000-0000-7000-8000-00000000000a"

  setup do
    s = ToolsHelpers.seed!()
    {:ok, project} = Projects.create(:owner, %{name: own("Harbor"), domain: :work})
    project = ledger!(fn -> change!(project, repo_key: "Harbor/Quay-#{project.id}") end)
    %{pm: s.pm, project: project, key: String.downcase(project.repo_key)}
  end

  defp ledger!(fun) do
    {:ok, {_change, done}} =
      Ledger.transact({:system, :test}, "Set up", fn _change -> {:ok, fun.()} end)

    done
  end

  defp change!(row, fields),
    do: row |> Repo.reload!() |> Ecto.Changeset.change(fields) |> Repo.update!()

  defp session!(c, attrs),
    do: ToolsHelpers.session!(c.pm, Map.merge(%{domain: :work, project_id: c.project.id}, attrs))

  defp worker!(c, ref, fields \\ []) do
    row = %Worker{
      ticket_ref: ref,
      title: "About " <> ref,
      repo: "/r",
      status: :started,
      domain: :work
    }

    ledger!(fn -> Repo.insert!(struct!(row, fields)) end)
    session!(c, %{kind: :worker, ticket_ref: ref})
  end

  defp helper!(c, s),
    do:
      session!(c, %{
        kind: :helper,
        parent_session_id: s.id,
        root_session_id: s.id,
        project_id: nil
      })

  defp at(hour), do: DateTime.add(@day, hour, :hour)
  defp used!(s, usd, hour), do: Entries.add!(s, %{"cost_usd" => usd, "input" => 10}, at(hour))

  defp read(only \\ :all), do: Breakdown.read(@day, at(24), only: only)
  defp by(rows, field), do: Map.new(Breakdown.by(rows, field), &{&1.key, &1.usd})

  test "a helper counts where its worker does, and a worker on a prompt where its starter does",
       c do
    quay = worker!(c, "quay-1")
    used!(quay, 1.0, 1)
    used!(helper!(c, quay), 2.0, 1)
    used!(worker!(c, "adhoc-1", mode: :prompt, started_by_session_id: quay.id), 4.0, 1)
    used!(worker!(c, "adhoc-2", mode: :prompt), 8.0, 1)
    used!(session!(c, %{kind: :extractor, project_id: nil}), 16.0, 1)
    used!(quay, 99.0, 30)

    %{rows: rows, names: names} = read()
    assert by(rows, :ticket) == %{"quay-1" => 7.0, nil => 24.0}
    assert by(rows, :project) == %{c.key => 15.0, :ontic => 16.0}
    assert names.ticket == %{"quay-1" => "About quay-1"}
    assert names.project[c.key] == c.project.name

    for field <- ~w(project ticket pull model harness login machine)a do
      table = Breakdown.by(rows, field)
      assert table |> Enum.map(& &1.usd) |> Enum.sum() == 31.0
      assert_in_delta table |> Enum.map(& &1.share) |> Enum.sum(), 1.0, 1.0e-9
      assert table |> Enum.map(& &1.all) |> Enum.sum() == 50
    end
  end

  test "use counts for the pull request of its time, and a lead's for none", c do
    worker = worker!(c, "quay-1")
    # The first session opened it before this time, and a later one went on.
    WorkLinks.opened!(worker.id, @repo, 7, at(-5))
    later = session!(c, %{kind: :worker, ticket_ref: "quay-1"})
    used!(later, 1.0, 1)
    watch = %Watch{repo_slug: @repo, pr_number: 7, status: :merged, state_changed_at: at(2)}
    WorkLinks.ended!(%{watch | details: %{"title" => "Read the moon"}})
    used!(later, 2.0, 3)

    {:ok, thread} = Threads.create(Projects.get(c.project.id, as: :owner), %{}, by: :owner)
    lead = session!(c, %{thread_id: thread.id})
    WorkLinks.touched!(lead.id, {@repo, 7}, at(1))
    used!(lead, 4.0, 1)
    ledger!(fn -> change!(c.project, lead_thread_id: thread.id) end)

    %{rows: rows, names: names} = read()
    assert by(rows, :pull) == %{{@repo, 7} => 1.0, nil => 6.0}
    assert by(rows, :project) == %{c.key => 7.0}
    assert names.pull == %{{@repo, 7} => "Read the moon"}
  end

  test "a linked machine's rows join the project, the ticket and the pull request", c do
    used!(worker!(c, "quay-1"), 1.0, 1)
    now = DateTime.utc_now()
    Repo.insert!(%LinkedMachine{id: @annex, name: "annex", domains: [:work]})

    [worker, helper, chat] = for _ <- 1..3, do: Ecto.UUID.generate(version: 7)

    for {id, kind, more} <- [
          {worker, "worker", %{ticket_ref: "quay-1"}},
          {helper, "helper", %{parent_session_id: worker}},
          {chat, "chat", %{}}
        ] do
      row = %LinkedSession{id: id, machine: @annex, domain: "work", kind: kind, repo_key: c.key}
      Repo.insert!(struct!(row, more))
    end

    # The chat there only reviewed it.
    for {id, event} <- [{worker, :opened}, {chat, :touched}] do
      row = %LinkedWork{id: Ecto.UUID.generate(version: 7), machine: @annex, session_id: id}
      Repo.insert!(%{row | repo_slug: @repo, pr_number: 7, event: event, at: at(0)})
    end

    for {id, usd} <- [{worker, 2.0}, {helper, 4.0}, {chat, 8.0}] do
      row = %Entry{id: id, machine: @annex, linked_session_id: id, bucket_at: at(1)}
      row = %{row | harness: "claude", profile: "default", domain: "work", reported_usd: usd}
      Repo.insert!(%{row | inserted_at: now, updated_at: now})
    end

    %{rows: rows, names: names} = read()
    assert by(rows, :project) == %{c.key => 15.0}
    assert by(rows, :ticket) == %{"quay-1" => 7.0, nil => 8.0}
    assert by(rows, :pull) == %{{@repo, 7} => 6.0, nil => 9.0}
    assert by(rows, :machine) == %{nil => 1.0, @annex => 14.0}
    assert names.machine == %{@annex => "annex"}

    # A thread that started that worker there has it, with its helper.
    top = session!(c, %{})
    used!(top, 32.0, 1)
    agent = top.agent_id

    Repo.insert!(%RemoteNotify{
      peer: "annex",
      ticket_ref: "quay-1",
      starter_session_id: top.id,
      starter_agent_id: agent,
      domain: :work,
      status: :active
    })

    key = Lineage.key_of(top)
    %{rows: rows} = Breakdown.read(@day, at(24), thread: key)
    assert by(rows, :machine) == %{nil => 32.0, @annex => 6.0}
    assert %{sessions: 3, turns: 1} = Breakdown.total(rows)
  end

  test "a domain hides the other one, and tokens without a price are in no share", c do
    s = session!(c, %{})
    used!(s, 1.0, 1)
    Entries.add!(s, %{"model" => "nobody-1", "input" => 500}, at(1))
    used!(session!(c, %{domain: :personal, project_id: nil}), 3.0, 1)

    %{rows: rows} = read(:work)
    assert %{usd: 1.0, unpriced: 500, all: 510} = Breakdown.total(rows)
    assert [%{usd: 1.0, share: 1.0}, %{key: "nobody-1", share: +0.0}] = Breakdown.by(rows, :model)
    assert [%{share: nil}] = Breakdown.by(Enum.filter(rows, &(&1.model == "nobody-1")), :model)
    assert %{rows: []} = Breakdown.read(at(48), nil)
  end

  test "a row is of one day of UTC, and says whether it is for work alone", c do
    s = session!(c, %{})
    used!(s, 1.0, 1)
    used!(s, 2.0, 23)
    used!(s, 4.0, 24)
    used!(session!(c, %{domain: :personal, project_id: nil}), 8.0, 1)

    %{rows: rows} = Breakdown.read(@day, at(48))

    assert Enum.sort(for row <- rows, do: {row.day, row.personal?, row.usd}) == [
             {~D[2026-12-01], false, 3.0},
             {~D[2026-12-01], true, 8.0},
             {~D[2026-12-02], false, 4.0}
           ]
  end

  test "an account has one key everywhere, and old rows go with the one their profile has", c do
    base = %{harness: "codex", profile: "team", domain: "work", bucket_at: at(1), session_id: nil}

    for {id, key, usd} <- [{"a", "acct-1", 1.0}, {"b", nil, 2.0}] do
      Repo.insert!(
        struct!(Entry, Map.merge(base, %{id: id, account_key: key, reported_usd: usd}))
      )
    end

    row = %{base | profile: "default"} |> Map.merge(%{id: "c", machine: @annex})
    Repo.insert!(struct!(Entry, Map.merge(row, %{account_key: "acct-1", reported_usd: 4.0})))
    assert by(read().rows, :login) == %{"codex:acct-1" => 7.0}
    assert c.pm
  end
end
