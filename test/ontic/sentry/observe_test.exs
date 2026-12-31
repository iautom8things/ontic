defmodule Ontic.Sentry.ObserveTest do
  # What the machine that watches a Sentry project saves of the states it gets
  # (ontic.sentry.observe). This machine is harbor. The states are as pine would send them.
  use Ontic.DataCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.sentry.observe"

  import Ontic.ToolsHelpers, only: [env_project!: 0, put_env: 2]

  alias Ontic.Events.Source
  alias Ontic.Sentry
  alias Ontic.Sentry.{Incident, Link, Observe}

  @noon ~U[2026-12-30 12:00:00.000000Z]

  setup do
    put_env(Ontic.Instances.Config, name: "harbor")

    source =
      Repo.insert!(%Source{
        provider: "sentry",
        workspace: "sentry.example/acme",
        login: "acme",
        domain: :work
      })

    link =
      Repo.insert!(%Link{
        project_id: env_project!().id,
        source_id: source.id,
        home_machine: "harbor",
        home_gen: 1,
        tenant: "sentry.example/acme",
        sentry_project_id: "41",
        sentry_project_slug: "checkout-api",
        environment: "production",
        status: :seeding,
        board: "checkout",
        claims_board: "checkout",
        claims_remote: "github.com/acme/claims",
        claim_ticket_id: "chk-1"
      })

    {:ok, link: link}
  end

  defp at(minutes), do: DateTime.add(@noon, minutes, :minute)
  defp text(minutes), do: minutes |> at() |> DateTime.to_iso8601()

  defp state(kind, obs, facts, more) do
    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "kind" => kind,
        "resource" => "41/production",
        "obs" => obs,
        "wish_gen" => 1,
        "facts" => facts
      },
      more
    )
  end

  # The newest issue of the project began at minute newest, and it was read since minute since.
  defp place(obs, newest, ids, more \\ %{}) do
    {since, more} = Map.pop(more, :since, 0)
    facts = %{"newest_at" => newest && text(newest), "newest_ids" => ids, "since" => text(since)}
    state("place.state", obs, facts, more)
  end

  defp first(obs, newest, ids), do: place(obs, newest, ids, %{"initial" => true})

  defp issue(obs, id, first_seen, more \\ %{}, state \\ %{}) do
    facts = %{
      "id" => id,
      "short_id" => "CHECKOUT-#{id}",
      "url" => "https://acme.sentry.example/issues/#{id}/",
      "level" => "error",
      "regressed" => false,
      "count" => 3,
      "users" => 1,
      "first_seen" => text(first_seen),
      "last_seen" => text(first_seen)
    }

    state("issue.state", obs, Map.merge(facts, more), state)
  end

  defp take(link, states, minutes \\ 0), do: Observe.take(link.id, 1, states, at(minutes))
  defp rows(link), do: Repo.all(from i in Incident, where: i.link_id == ^link.id, order_by: i.n)
  defp again(link), do: Repo.get!(Link, link.id)

  test "the first state is the baseline, and an issue after it gets a row", %{link: link} do
    assert {:ok, []} = take(link, [first(1, -5, ["7"]), issue(2, "7", -5), issue(3, "6", -90)])
    assert %{status: :shadow, last_obs: 3, baseline_ids: ["7"], baseline_obs: 1} = again(link)
    assert rows(link) == []

    assert {:ok, [{id, [:follow]}]} = take(link, [issue(4, "8", 3)], 4)
    assert [%{id: ^id, n: 1, state: :new, sentry_issue_id: "8", count: 3}] = rows(link)
    assert %{last_n: 1, last_obs: 4} = again(link)
  end

  # Ontic.Events.SentryStatesTest holds the part of the machine that reads.
  test "Home slept while an issue began: it still counts as new", %{link: link} do
    slept = [first(1, -5, ["7"]), place(9, 30, ["8"]), issue(8, "8", 30)]
    assert {:ok, [_]} = take(link, slept, 600)
    assert [%{sentry_issue_id: "8"}] = rows(link)
    assert %{baseline_ids: ["7"], baseline_obs: 1, last_obs: 9} = again(link)
  end

  test "an empty project opens its first issue", %{link: link} do
    assert {:ok, [_]} = take(link, [first(1, nil, []), issue(2, "1", 0)])
    assert [%{n: 1}] = rows(link)
  end

  test "a state of an older watch, or one that was taken, changes nothing", %{link: link} do
    take(link, [first(5, -5, []), issue(6, "8", 3)])
    before = {again(link), rows(link)}

    old = [
      issue(7, "9", 4, %{}, %{"wish_gen" => 2}),
      issue(6, "9", 4),
      issue(4, "8", 3, %{"count" => 99}),
      issue(8, "9", 4, %{}, %{"resource" => "42/production"})
    ]

    assert {:ok, []} = take(link, old)
    {link_before, rows_before} = before
    assert rows(link) == rows_before
    assert Map.delete(again(link), :updated_at) == Map.delete(link_before, :updated_at)
  end

  test "an issue with a row only gets its numbers, however small", %{link: link} do
    take(link, [first(1, -5, []), issue(2, "8", 3, %{"count" => 40})])
    assert {:ok, []} = take(link, [issue(3, "8", 3, %{"count" => 2, "last_seen" => text(9)})])
    assert [%{count: 2, state: :new, revision: 1} = row] = rows(link)
    assert row.last_seen == at(9)
  end

  test "the link's own numbers decide what is big enough", %{link: link} do
    Repo.update!(Ecto.Changeset.change(link, settings: %{"min_events" => 10, "min_users" => 4}))
    take(link, [first(1, -5, []), issue(2, "8", 3), issue(3, "9", 3, %{"count" => 10})])
    assert [%{sentry_issue_id: "9"}] = rows(link)
  end

  test "a time that nobody read is noted, and a quiet time starts again", %{link: link} do
    take(link, [first(1, -5, []), issue(2, "8", 3)])
    [row] = rows(link)

    Repo.update!(
      Ecto.Changeset.change(row, state: :watching, quiet_from: at(5), watch_until: at(1445))
    )

    take(link, [place(3, 3, ["8"])], 10)
    assert %{gap_since: nil} = again(link)
    assert [%{quiet_restarts: 0}] = rows(link)

    take(link, [place(4, 3, ["8"], %{since: 60})], 61)
    assert again(link).gap_since == at(10)
    assert [%{state: :watching, quiet_from: nil, quiet_restarts: 1}] = rows(link)
  end

  @tag spec: "ontic.sentry.chart"
  test "a release that began while it was watched keeps its first event", %{link: link} do
    releases = fn obs, list, minutes ->
      list = for {version, last} <- list, do: %{"version" => version, "last_event" => last}
      state = place(obs, -5, [], %{"initial" => obs == 1})
      take(link, [put_in(state, ["facts", "releases"], list)], minutes)

      for release <- again(link).place["releases"],
          do: {release["version"], release["first_event"]}
    end

    # Nobody saw when 1.0 began. 1.1 has no event yet.
    assert [{"1.1", nil}, {"1.0", nil}] = releases.(1, [{"1.1", nil}, {"1.0", text(0)}], 0)
    began = text(7)
    assert [{"1.1", ^began}, {"1.0", nil}] = releases.(2, [{"1.1", began}, {"1.0", text(1)}], 8)
    assert [{"1.1", ^began}, _old] = releases.(3, [{"1.1", text(14)}, {"1.0", text(1)}], 15)
  end

  test "only its Home saves, under its number, and not while it is paused", %{link: link} do
    states = [first(1, -5, []), issue(2, "8", 3)]
    assert {:error, :not_home} = Observe.take(link.id, 2, states)
    assert {:error, :not_home} = Observe.take(Ecto.UUID.generate(), 1, states)

    for change <- [
          %{status: :paused},
          %{status: :ended},
          %{home_machine: "ridge", status: :shadow}
        ] do
      Repo.update!(Ecto.Changeset.change(again(link), change))
      assert {:error, :not_home} = take(link, states)
    end

    assert %{last_obs: 0, baseline_obs: nil} = again(link)
    assert rows(link) == []
  end

  test "a row that moved meanwhile is not written over", %{link: link} do
    take(link, [first(1, -5, []), issue(2, "8", 3)])
    [old] = rows(link)
    ask = {:asked, %{at: at(4), ask_id: Ecto.UUID.generate()}}
    assert {:ok, []} = Sentry.write(link.id, 1, &Sentry.move!(&1, old, ask))
    assert_raise MatchError, fn -> Sentry.write(link.id, 1, &Sentry.move!(&1, old, ask)) end
    assert [%{state: :asked, revision: 1}] = rows(link)
  end

  @tag :capture_log
  test "a state that is not whole is left out, and the others of its page count", c do
    {:ok, _} = take(c.link, [first(1, 0, ["1"])])

    broken =
      for {facts, n} <-
            Enum.with_index([
              %{"first_seen" => nil},
              %{"last_seen" => nil},
              %{"last_seen" => 7},
              %{"count" => "many"},
              %{"users" => nil},
              %{"short_id" => nil},
              %{"level" => %{}},
              %{"file" => <<0>>}
            ]),
          do: issue(n + 2, "9#{n}", 5, facts)

    no_facts = 11 |> issue("80", 5) |> Map.put("facts", nil)
    no_ids = place(12, 0, nil)
    # As loud as an issue can get.
    loud = issue(13, "2", 5, %{"count" => 5_000_000_000})

    assert {:ok, [_one]} = take(c.link, broken ++ [no_facts, no_ids, loud])
    assert [%{sentry_issue_id: "2", count: 5_000_000_000}] = rows(c.link)
    assert %{last_obs: 13, baseline_ids: ["1"]} = again(c.link)

    # A known issue that comes broken keeps what it had.
    assert {:ok, []} = take(c.link, [issue(14, "2", 5, %{"last_seen" => nil, "count" => 1})])
    assert [%{count: 5_000_000_000}] = rows(c.link)
  end
end
