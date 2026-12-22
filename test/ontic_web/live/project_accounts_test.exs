defmodule OnticWeb.ProjectAccountsTest do
  # The project's Accounts tab: the owner links the Slack, Jira and GitHub
  # accounts that wrote a project's sources to its people, or to a person
  # they name there, and only within the project's domain.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ontic.{Ledger, Ontology, People, Projects, Repo}
  alias Ontic.Ledger.{Listener, Schema}
  alias Ontic.Ontology.{Node, Source}
  alias Ontic.People.Account
  alias OnticWeb.ProjectLive.People, as: AccountsTab

  setup :register_and_log_in_owner

  setup do
    u = System.unique_integer([:positive])

    {:ok, work} =
      Projects.create(:owner, %{name: "Accounts #{u}", slug: "acc-#{u}", domain: :work})

    {:ok, home} =
      Projects.create(:owner, %{name: "Home #{u}", slug: "acc-home-#{u}", domain: :personal})

    {:ok, zuri} =
      Ontology.create_node(:owner, %{kind: :person, name: "Zuri Yale #{u}", project_id: work.id})

    {:ok, ana_home} =
      Ontology.create_node(:owner, %{kind: :person, name: "Ana Home #{u}", project_id: home.id})

    %{u: u, work: work, home: home, zuri: zuri, ana_home: ana_home}
  end

  # An account that wrote one Slack message in each project given.
  defp seen_in!(raw, projects) do
    {:ok, {_change, account}} =
      Ledger.transact({:system, :test}, "Observed #{raw}", fn _ ->
        account = People.observe_slack!(raw, ~U[2026-12-01 09:00:00Z])

        for project <- projects do
          locator = %{
            "channel" => "C0ACC00001",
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

  defp accounts_tab(conn, project) do
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}?tab=accounts")
    render_async(view)
    view
  end

  @tag spec: "ontic.web.project.req.account_linking"
  test "unlinked accounts exclude retired and cross-domain people and link to a person as the owner",
       %{conn: conn, u: u, work: work, zuri: zuri, ana_home: ana_home} do
    {:ok, gone} =
      Ontology.create_node(:owner, %{kind: :person, name: "Gone #{u}", project_id: work.id})

    {:ok, private} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Private #{u}",
        project_id: work.id,
        domain: :personal
      })

    {:ok, _} = Ontology.retire_node(:owner, gone.id)
    account = seen_in!("U0ACC#{u}000000", [work])
    view = accounts_tab(conn, work)

    assert has_element?(view, "#tab-accounts[aria-selected=true]")
    assert has_element?(view, "#accounts-unlinked-count", "1 account")
    assert has_element?(view, "#account-#{account.id}", "Slack · 1 message · last seen")
    assert has_element?(view, "#link-#{account.id}-#{zuri.id}", zuri.name)
    assert has_element?(view, "#link-#{account.id}-new", "Create new person")
    refute has_element?(view, "#link-#{account.id}-#{ana_home.id}")
    refute has_element?(view, "#link-#{account.id}-#{gone.id}")
    refute has_element?(view, "#link-#{account.id}-#{private.id}")

    view |> element("#link-#{account.id}-#{zuri.id}") |> render_click()

    assert Repo.get!(Account, account.id).node_id == zuri.id
    refute has_element?(view, "#account-#{account.id}")
    assert has_element?(view, "#accounts-all-linked")
    assert has_element?(view, "#linked-account-#{account.id}", account.external_id)

    assert Repo.one(
             from c in Ledger.Change,
               join: r in "change_rows",
               on: r.change_id == c.id,
               where: r.row_id == ^account.id,
               order_by: [desc: c.at],
               limit: 1,
               select: {c.actor_kind, c.reason}
           ) == {:owner, "Linked a Slack account to #{zuri.name}"}
  end

  @tag spec: "ontic.web.project.req.account_linking"
  test "Create new person names a person in the project and links the account in one flow",
       %{conn: conn, u: u, work: work} do
    account = seen_in!("U0ACC#{u}000000", [work])
    view = accounts_tab(conn, work)

    view |> element("#link-#{account.id}-new") |> render_click()
    assert has_element?(view, "#new-person-sheet #new-person-name")

    view |> form("#new-person-form", person: %{name: "Rae Lin #{u}"}) |> render_submit()

    rae = Repo.one!(from n in Node, where: n.name == ^"Rae Lin #{u}")
    assert rae.kind_key == "person" and rae.project_id == work.id and rae.domain == :work
    assert Repo.get!(Account, account.id).node_id == rae.id
    refute has_element?(view, "#new-person-sheet")
    assert has_element?(view, "#person-accounts-#{rae.id}", "Rae Lin #{u}")
  end

  @tag spec: "ontic.web.project.req.account_linking"
  test "cross-domain accounts are refused without creating a person, and signed-out redirects to sign-in",
       %{conn: conn, u: u, work: work, home: home} do
    assert redirected_to(get(build_conn(), ~p"/projects/#{work.slug}?tab=accounts")) == ~p"/login"

    account = seen_in!("U0ACC#{u}000000", [work, home])
    view = accounts_tab(conn, work)

    view |> element("#link-#{account.id}-new") |> render_click()
    view |> form("#new-person-form", person: %{name: "Both #{u}"}) |> render_submit()

    assert has_element?(view, "#account-refused-#{account.id}", "both work and personal")
    refute Repo.exists?(from n in Node, where: n.name == ^"Both #{u}")
    assert Repo.get!(Account, account.id).node_id == nil
  end

  @tag spec: "ontic.web.project.req.account_linking"
  test "empty states read calmly and committed account changes refresh the open tab",
       %{conn: conn, u: u, work: work, zuri: zuri} do
    empty_view = accounts_tab(conn, work)
    assert has_element?(empty_view, "#accounts-empty", "No accounts yet.")

    all_linked =
      render_component(&AccountsTab.tab/1,
        project: work,
        ppl: %{empty?: false, unlinked: [], people: [], candidates: [], written: %{}}
      )

    assert all_linked =~ "Every account here is linked to a person."

    assert "accounts" in Listener.topics(
             %{tables: ["accounts"], project_ids: []},
             Schema.modules()
           )

    account = seen_in!("U0ACC#{u}000000", [work])
    view = accounts_tab(conn, work)
    assert has_element?(view, "#account-#{account.id}")

    {:ok, _} = People.link_account(account.id, zuri.id, :owner)
    send(view.pid, {:ledger_changed, %{tables: ["accounts"], change_id: Ecto.UUID.generate()}})

    %{socket: %{private: %{project_refresh: {token, _timer, ["accounts"]}}}} =
      :sys.get_state(view.pid)

    send(view.pid, {:project_refresh, token})
    assert has_element?(view, "#linked-account-#{account.id}")
    refute has_element?(view, "#account-#{account.id}")
  end
end
