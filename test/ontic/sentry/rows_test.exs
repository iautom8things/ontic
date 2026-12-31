defmodule Ontic.Sentry.RowsTest do
  # What the database itself holds true for a watched Sentry project (ontic.sentry.rows).
  use Ontic.DataCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.sentry.rows"

  import Ontic.ToolsHelpers, only: [env_project!: 0]

  alias Ontic.Events.Source
  alias Ontic.Sentry.{Incident, Link, Question, State}

  @at ~U[2026-12-30 14:20:00.000000Z]

  setup do
    source =
      Repo.insert!(%Source{
        provider: "sentry",
        workspace: "sentry.example/acme",
        login: "acme",
        domain: :work
      })

    {:ok, project: env_project!(), source: source}
  end

  defp link!(c, more \\ %{}) do
    %Link{
      project_id: c.project.id,
      source_id: c.source.id,
      home_machine: "harbor",
      home_gen: 1,
      tenant: "sentry.example/acme",
      sentry_project_id: "41",
      sentry_project_slug: "checkout-api",
      environment: "production",
      status: :shadow,
      board: "checkout",
      claims_board: "checkout",
      claims_remote: "github.com/acme/claims",
      claim_ticket_id: "chk-1"
    }
    |> struct!(more)
    |> Repo.insert!()
  end

  defp incident!(link, n, more \\ %{}) do
    place = %{
      resource: "41/production",
      wish_gen: 1,
      last_obs: 1,
      baseline: %{at: nil, ids: [], obs: 1}
    }

    facts = %{
      "id" => "55#{n}",
      "short_id" => "CHECKOUT-#{n}",
      "url" => "https://acme.sentry.example/issues/55#{n}/",
      "level" => "error",
      "regressed" => false,
      "count" => 3,
      "users" => 1,
      "first_seen" => "2026-12-30T14:18:00Z",
      "last_seen" => "2026-12-30T14:19:30.5Z"
    }

    {fields, [:follow]} = State.open(place, facts, @at)

    %Incident{link_id: link.id, n: n} |> struct!(fields) |> struct!(more) |> Repo.insert!()
  end

  defp refused(name, insert), do: assert_raise(Ecto.ConstraintError, ~r/#{name}/, insert)

  test "a row comes back from the database as the rules left it", c do
    row = c |> link!() |> incident!(1)
    row = Repo.get!(Incident, row.id)
    assert %{state: :new, reason: :created, urgent: false, history: [], answer: nil} = row
    assert [%{"actor" => "ontic", "from" => nil, "to" => "new"}] = row.log

    ask = Ecto.UUID.generate()
    {changes, []} = State.next(row, {:asked, %{at: @at, ask_id: ask}})
    Repo.update!(Ecto.Changeset.change(row, changes))
    assert %{state: :asked, ask_id: ^ask, log: [_, _]} = Repo.get!(Incident, row.id)
  end

  test "a Sentry project has one open link, and an ended one makes room", c do
    link = link!(c)

    refused("sentry_project_links_tenant_sentry_project_id_index", fn ->
      link!(c, %{environment: "staging"})
    end)

    Repo.update!(Ecto.Changeset.change(link, status: :ended, ended_at: @at))
    assert link!(c)
  end

  test "an issue has one row in its link", c do
    link = link!(c)
    incident!(link, 1)

    refused("sentry_incidents_link_id_sentry_issue_id_index", fn ->
      incident!(link, 2, %{sentry_issue_id: "551"})
    end)
  end

  test "a ticket belongs to one incident, and so does the key of its job", c do
    link = link!(c)
    key = Ecto.UUID.generate()
    ticket = %{ticket_board: "checkout", ticket_id: "chk-7", ticket_key: key}
    incident!(link, 1, ticket)

    refused("sentry_incidents_ticket_board_ticket_id_index", fn ->
      incident!(link, 2, %{ticket | ticket_key: nil})
    end)

    refused("sentry_incidents_ticket_key_index", fn -> incident!(link, 3, %{ticket_key: key}) end)

    # Without a ticket there is nothing to share.
    assert incident!(link, 4) && incident!(link, 5)
  end

  test "a question needs no link on this machine, and its code stands once" do
    ask = %Question{
      link_id: Ecto.UUID.generate(),
      code: "q-8f3a",
      home_machine: "harbor",
      home_gen: 1
    }

    assert %{incidents: [], to_ref: %{}} = Repo.insert!(ask)
    refused("sentry_asks_link_id_code_index", fn -> Repo.insert!(ask) end)
  end
end
