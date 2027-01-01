defmodule Ontic.Usage.PullsTest do
  # What the work on a pull request used at API prices.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.usage.pulls"

  alias Ontic.{FleetStub, Instances, Ledger, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Helpers.Away
  alias Ontic.PrWatcher.Watch
  alias Ontic.Usage.{Entries, Entry, LinkedMachine, LinkedSession, LinkedWork, Pulls, WorkLinks}
  alias OnticWeb.PullPrices

  @repo "harbor/quay"
  @day ~U[2026-12-01 00:00:00.000000Z]

  setup do
    s = ToolsHelpers.seed!()
    %{pm: s.pm, worker: worker!(s.pm, "app-1")}
  end

  defp worker!(pm, ref, attrs \\ %{}) do
    ToolsHelpers.session!(
      pm,
      Map.merge(%{kind: :worker, ticket_ref: ref, domain: :work}, attrs)
    )
  end

  defp at(hour), do: DateTime.add(@day, hour, :hour)
  defp used!(s, usd, hour), do: Entries.add!(s, %{"cost_usd" => usd}, at(hour))
  defp opened!(s, n, hour), do: WorkLinks.opened!(s.id, @repo, n, at(hour))

  defp ended!(n, status, hour) do
    WorkLinks.ended!(%Watch{
      repo_slug: @repo,
      pr_number: n,
      status: status,
      state_changed_at: at(hour)
    })
  end

  defp price(n, opts \\ []), do: Pulls.prices([{@repo, n}], opts)[{@repo, n}]

  test "work counts from the first turn to the merge, and up to the opening apart", c do
    used!(c.worker, 2.0, 1)
    opened!(c.worker, 7, 2)
    used!(c.worker, 3.0, 3)
    assert %{usd: 5.0, opened: 2.0, unpriced: 0, away: 0} = price(7)

    ended!(7, :merged, 4)
    used!(c.worker, 10.0, 5)
    assert %{usd: 5.0, opened: 2.0} = price(7)
    assert Pulls.prices([{@repo, 8}, {"harbor/other", 7}]) == %{}
  end

  test "its helpers and the later sessions of the worker count, and no dollar twice", c do
    helper = %{kind: :helper, parent_session_id: c.worker.id, root_session_id: c.worker.id}
    helper = ToolsHelpers.session!(c.pm, Map.put(helper, :domain, :work))
    later = worker!(c.pm, "app-1")
    opened!(c.worker, 7, 2)
    # The helper worked on the same one itself.
    WorkLinks.touched!(helper.id, {@repo, 7}, at(3))
    opened!(later, 8, 5)
    used!(c.worker, 1.0, 1)
    used!(helper, 2.0, 3)
    used!(later, 4.0, 6)

    prices = Pulls.prices([{@repo, 7}, {@repo, 8}])
    assert %{usd: 3.0, opened: 1.0} = prices[{@repo, 7}]
    assert %{usd: 4.0, opened: +0.0} = prices[{@repo, 8}]
  end

  test "a lead that reviews or merges one counts for its project alone", c do
    {:ok, project} = Projects.create(:owner, %{name: own("Harbor"), domain: :work})
    {:ok, thread} = Threads.create(Projects.get(project.id, as: :owner), %{}, by: :owner)
    lead = ToolsHelpers.session!(c.pm, %{thread_id: thread.id, domain: :work})
    opened!(c.worker, 7, 2)
    used!(c.worker, 1.0, 1)
    WorkLinks.touched!(lead.id, {@repo, 7}, at(3))
    used!(lead, 50.0, 4)
    assert %{usd: 51.0} = price(7)

    {:ok, _} =
      Ledger.transact({:system, :test}, "Its lead", fn _change ->
        project = Repo.reload!(project)
        {:ok, Repo.update!(Ecto.Changeset.change(project, lead_thread_id: thread.id))}
      end)

    assert %{usd: 1.0} = price(7)
  end

  test "counts once when the rows of the machine that answers are here too", c do
    opened!(c.worker, 7, 2)
    used!(c.worker, 1.0, 1)
    there = %{machine: Ecto.UUID.generate(), session_id: Ecto.UUID.generate(version: 7)}
    link = %{id: Ecto.UUID.generate(version: 7), repo_slug: @repo, pr_number: 7}

    Repo.insert!(%LinkedMachine{id: there.machine, name: "annex", domains: [:work]})
    Repo.insert!(%LinkedSession{id: there.session_id, machine: there.machine, kind: "worker"})

    Repo.insert!(
      struct!(LinkedWork, Map.merge(there, Map.merge(link, %{event: :opened, at: at(1)})))
    )

    Repo.insert!(%Entry{
      id: "theirs",
      machine: there.machine,
      linked_session_id: there.session_id,
      bucket_at: at(0),
      harness: "claude",
      domain: "work",
      reported_usd: 20.0
    })

    assert %{usd: 1.0} = price(7)

    FleetStub.use_stub!()
    silent = :counters.new(1, [])
    answer = %{"repo" => @repo, "number" => 7, "usd" => 20.0, "opened" => 20.0}

    FleetStub.online!("annex", FleetStub.snapshot(), fn call ->
      if call.request_path =~ ~r{/pull_usage\z} and :counters.get(silent, 1) == 0,
        do: Req.Test.json(call, %{"usage" => [answer]}),
        else: Plug.Conn.send_resp(call, 503, "")
    end)

    group = %{id: "g", repo_slug: @repo, pr_number: 7, machines: ["annex", Instances.name()]}
    assert %{"g" => %{usd: 21.0, opened: 21.0}} = PullPrices.read([group])

    # Away or retired, its part comes from the rows here. They do not tell the opening.
    here = %{group | machines: []}
    assert %{"g" => %{usd: 21.0, opened: nil}} = PullPrices.read([here])
    :counters.add(silent, 1, 1)
    assert %{"g" => %{usd: 21.0, opened: nil}} = PullPrices.read([group])
    assert PullPrices.read([%{here | pr_number: 8}]) == %{}
  end

  test "says what is not in the price, and a link hears of its domain alone", c do
    opened!(c.worker, 7, 2)
    used!(c.worker, 1.0, 1)
    Entries.add!(c.worker, %{"model" => "nobody-1", "input" => 1200}, at(1))

    away = %Away{instance: "annex", session_id: Ecto.UUID.generate(), status: :over}
    Repo.insert!(%{away | parent_session_id: c.worker.id, domain: :work, inserted_at: at(3)})
    price = price(7)
    assert %{unpriced: 1200, away: 1} = price

    assert Pulls.left_out(price) ==
             "1.2k tokens have no known price. Without 1 helper on another machine."

    assert %{usd: 2.0, opened: 1.0} = Pulls.join(price, %{price | opened: nil})
    assert %{usd: 1.0} = price(7, only: :work, linked: true)
    assert price(7, only: :personal, linked: true) == nil
  end
end
