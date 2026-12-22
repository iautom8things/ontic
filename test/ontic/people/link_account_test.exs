defmodule Ontic.People.LinkAccountTest do
  # The owner links an account to a person explicitly, and only within the
  # domain the account was seen in; the person then shows the account on
  # read, and a refresh observes each author once.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ecto.Query

  alias Ontic.{Ledger, Ontology, People, Projects}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.Source
  alias Ontic.People.Account
  alias Ontic.Tools.Render

  setup do
    u = System.unique_integer([:positive])
    {:ok, work} = Projects.create(:owner, %{name: "Work #{u}", slug: "work-#{u}", domain: :work})

    {:ok, home} =
      Projects.create(:owner, %{name: "Home #{u}", slug: "home-#{u}", domain: :personal})

    {:ok, ana} = Ontology.create_node(:owner, %{kind: :person, name: "Ana #{u}", domain: :work})

    {:ok, ana_home} =
      Ontology.create_node(:owner, %{kind: :person, name: "Ana Home #{u}", domain: :personal})

    %{u: u, work: work, home: home, ana: ana, ana_home: ana_home}
  end

  # An account seen as the author of one source in each project given.
  defp seen_in!(raw, projects) do
    {:ok, {_change, account}} =
      Ledger.transact({:system, :test}, "Observed #{raw}", fn _ ->
        account = People.observe_slack!(raw, ~U[2026-12-01 09:00:00Z])

        for project <- projects do
          locator = %{
            "channel" => "C0WORK0001",
            "ts" => "#{System.unique_integer([:positive])}.1"
          }

          Source.insert_or_get!(%Source{
            kind: :slack_message,
            locator: locator,
            locator_key: Source.locator_key(locator),
            project_id: project.id,
            author_account_id: account.id
          })
        end

        {:ok, account}
      end)

    account
  end

  defp account_changes(id),
    do:
      Repo.aggregate(
        from(r in "change_rows", where: r.table_name == "accounts" and r.row_id == ^id),
        :count
      )

  @tag spec: "ontic.people.req.link_account_domain_safe"
  test "an account links within its own domain in one change and refuses cross-domain or unseen links",
       %{u: u, work: work, home: home, ana: ana, ana_home: ana_home} do
    account = seen_in!("U0ANA#{u}00000000", [work])
    before = account_changes(account.id)

    assert {:ok, %Account{node_id: node_id}} = People.link_account(account.id, ana.id, :owner)
    assert node_id == ana.id
    assert account_changes(account.id) == before + 1

    assert Repo.one(
             from c in Change,
               join: r in "change_rows",
               on: r.change_id == c.id,
               where: r.row_id == ^account.id,
               order_by: [desc: c.at],
               limit: 1,
               select: c.reason
           ) =~ "Linked a Slack account to Ana"

    # Again: nothing new is written.
    assert {:ok, _} = People.link_account(account.id, ana.id, :owner)
    assert account_changes(account.id) == before + 1

    # The person shows it on read, to an agent and on the fact panel alike.
    assert {:ok, read} = Ontology.get(ana.id, as: {:agent, :work})
    assert read.accounts == [%{system: "Slack", id: "U0ANA#{u}00000000"}]
    assert Render.node_full(read).accounts == [%{system: "Slack", id: "U0ANA#{u}00000000"}]

    # Cross-domain, seen in both domains, unobserved, and non-person links are refused.
    work_account = seen_in!("U0WRK#{u}00000000", [work])
    both = seen_in!("U0BTH#{u}00000000", [work, home])

    {:ok, {_, unseen}} =
      Ledger.transact({:system, :test}, "Observed", fn _ ->
        {:ok, People.observe_slack!("U0NEW#{u}00000000", ~U[2026-12-01 09:00:00Z])}
      end)

    assert Enum.sort(People.domains(both.id)) == [:personal, :work]
    assert {:error, :cross_domain} = People.link_account(work_account.id, ana_home.id, :owner)
    assert {:error, :cross_domain} = People.link_account(both.id, ana.id, :owner)
    assert {:error, :cross_domain} = People.link_account(both.id, ana_home.id, :owner)
    assert {:error, :unobserved} = People.link_account(unseen.id, ana.id, :owner)
    assert {:error, :not_person} = People.link_account(work_account.id, work.node_id, :owner)

    for id <- [work_account.id, both.id, unseen.id],
        do: assert(%Account{node_id: nil} = Repo.get!(Account, id))
  end

  @tag spec: "ontic.people.req.observed_once_per_refresh"
  test "observe_all! writes one row per account over the earliest and latest sighting", %{u: u} do
    raw = "U0ONE#{u}00000000"
    t1 = ~U[2026-12-01 09:00:00.000000Z]
    t2 = ~U[2026-12-01 09:05:00.000000Z]
    t3 = ~U[2026-12-01 09:10:00.000000Z]

    {:ok, {_change, accounts}} =
      Ledger.transact({:system, :test}, "Refreshed", fn _ ->
        {:ok,
         People.observe_all!([
           {:slack_user, raw, t2},
           {:slack_user, raw, t3},
           {:slack_user, raw, t1},
           {:jira_user, "Ana Diaz #{u}", t2}
         ])}
      end)

    assert %Account{first_seen: ^t1, last_seen: ^t3, id: id} = accounts[{:slack_user, raw}]
    assert %Account{system: :jira_user} = accounts[{:jira_user, "Ana Diaz #{u}"}]
    assert account_changes(id) == 1
  end
end
