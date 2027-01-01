defmodule Ontic.Usage.SpendTest do
  # What a conversation used with the helpers and workers it started.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.usage.spend"

  alias Ontic.Fleet.RemoteNotify
  alias Ontic.Helpers.Away
  alias Ontic.{Ledger, Projects, Threads, ToolsHelpers}
  alias Ontic.Usage.{Entries, Spend}
  alias Ontic.Workers.Worker

  doctest Ontic.Usage.Spend

  setup do
    ToolsHelpers.clean_secrets(%{})
    s = ToolsHelpers.seed!()
    {:ok, work} = Projects.create(:owner, %{name: "Harbor", domain: :work})
    {:ok, thread} = Threads.create(work, %{title: "Top"}, by: :owner)
    top = ToolsHelpers.session!(s.pm, %{thread_id: thread.id, domain: :work})
    %{pm: s.pm, key: "thread:" <> thread.id, top: top}
  end

  defp worker!(ref, by, domain \\ :work) do
    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: ref,
           repo: "/tmp/x",
           status: :started,
           domain: domain,
           started_by_session_id: by.id
         })}
      end)
  end

  defp session!(c, kind, attrs),
    do: ToolsHelpers.session!(c.pm, Map.merge(%{kind: kind, domain: :work}, Map.new(attrs)))

  defp used!(session, usd, at \\ DateTime.utc_now()),
    do: Entries.add!(session, %{"input" => 10, "cost_usd" => usd}, at)

  defp days_ago(n), do: DateTime.add(DateTime.utc_now(), -n, :day)

  test "it counts each session of the family once, however far down", c do
    used!(c.top, 1.0)
    assert %{usd: 1.0, with: nil, month?: false} = Spend.conversation(c.key, days_ago(1))

    helper = session!(c, :helper, parent_session_id: c.top.id)
    below = session!(c, :helper, parent_session_id: helper.id, root_session_id: c.top.id)
    for s <- [helper, below], do: used!(s, 2.0)
    assert %{usd: 5.0, with: :helpers} = Spend.conversation(c.key, days_ago(1))

    worker!("app-1", below)
    first = session!(c, :worker, ticket_ref: "app-1", status: :ended)
    second = session!(c, :worker, ticket_ref: "app-1")
    worker!("app-2", second)
    last = session!(c, :worker, ticket_ref: "app-2")
    for s <- [first, second, last], do: used!(s, 10.0)
    used!(session!(c, :worker, ticket_ref: "app-9"), 100.0)

    assert %{usd: 35.0, with: :workers} = Spend.conversation(c.key, days_ago(1))

    assert %{usd: 20.0 + 10.0, with: :workers} ==
             Map.take(Spend.conversation("worker:app-1", nil), [:usd, :with])
  end

  test "tokens with no known price stand apart, and alone give no price", c do
    Entries.add!(c.top, %{"input" => 700, "output" => 50, "model" => "nobody-knows"}, days_ago(0))
    assert Spend.conversation(c.key, days_ago(1)) == nil

    used!(c.top, 1.0)
    spend = Spend.conversation(c.key, days_ago(1))
    assert %{usd: 1.0, unpriced: 750} = spend
    assert Spend.left_out(spend) == "750 tokens have no known price."
    assert Spend.left_out(%{spend | unpriced: 0}) == nil
  end

  test "it names how many helpers and workers on other machines are not in it", c do
    used!(c.top, 1.0)
    helper = session!(c, :helper, parent_session_id: c.top.id)

    away! = fn ref, by, more ->
      base = %{peer: "annex", ticket_ref: ref, domain: :work}
      base = Map.merge(base, %{starter_session_id: by.id, starter_agent_id: by.agent_id})
      Repo.insert!(struct!(RemoteNotify, Map.merge(base, Map.new(more))))
    end

    away!.("far-1", helper, status: :cancelled, last_state: "merged")
    assert %{with: :helpers, away: %{workers: 1, helpers: 0}} = spend = spend(c)
    assert Spend.left_out(spend) == "Without 1 worker on another machine."

    # Started once more it is the same worker, and a start that never ran is none.
    away!.("far-1", c.top, status: :cancelled)
    away!.("far-2", c.top, domain: :personal)
    away!.("far-3", c.top, last_state: "lost")
    asked = %Away{instance: "annex", parent_session_id: c.top.id, domain: :work, status: :over}
    Repo.insert!(%{asked | session_id: Ecto.UUID.generate()})
    Repo.insert!(asked)
    assert Spend.left_out(spend(c)) == "Without 1 helper and 2 workers on other machines."

    linked = Spend.conversation(c.key, nil, only: :work, linked: true)
    assert linked.away == %{workers: 1, helpers: 1}
  end

  defp spend(c), do: Spend.conversation(c.key, nil)

  test "after 30 days it counts this month alone", c do
    used!(c.top, 1.0, days_ago(40))
    used!(c.top, 2.0)
    assert %{usd: 3.0, month?: false} = Spend.conversation(c.key, days_ago(30))
    assert %{usd: 2.0, month?: true} = Spend.conversation(c.key, days_ago(31))
  end

  test "what the focus hides and what a link may not know stays out", c do
    used!(c.top, 1.0)
    used!(session!(c, :helper, parent_session_id: c.top.id, domain: :personal), 2.0)
    worker!("home-1", c.top, :personal)
    used!(session!(c, :worker, ticket_ref: "home-1", domain: :personal), 4.0)

    spend = &Spend.conversation(c.key, nil, &1)
    assert %{usd: 7.0} = spend.([])
    assert %{usd: 1.0, with: nil} = spend.(only: :work)
    assert %{usd: 1.0, with: nil} = spend.(only: :work, linked: true)
    assert spend.(only: :personal, linked: true) == nil
  end
end
