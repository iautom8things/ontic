defmodule Ontic.SentryRows do
  @moduledoc "A watched Sentry project and its incidents, written as rows. This machine is harbor."
  alias Ontic.{Projects, Repo}
  alias Ontic.Events.Source
  alias Ontic.Sentry.{Incident, Link}

  @noon ~U[2026-12-30 12:00:00.000000Z]

  @doc "The time at which every row begins."
  def noon, do: @noon
  def at(minutes), do: DateTime.add(@noon, round(minutes * 60))

  @doc "The watch of the Sentry project checkout-api for a new project, with `more` over its fields."
  def link!(more \\ %{}) do
    Ontic.ToolsHelpers.put_env(Ontic.Instances.Config, name: "harbor")

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Checkout",
        slug: "checkout",
        domain: :work,
        repo_key: "acme/checkout"
      })

    source =
      Repo.insert!(%Source{
        provider: "sentry",
        workspace: "sentry.example/acme",
        login: "acme",
        domain: :work
      })

    Repo.insert!(
      struct!(
        %Link{
          project_id: project.id,
          source_id: source.id,
          home_machine: "harbor",
          home_gen: 1,
          tenant: "sentry.example/acme",
          sentry_project_id: "41",
          sentry_project_slug: "checkout-api",
          environment: "production",
          status: :shadow,
          board: "/tmp/checkout-board",
          claims_board: "/tmp/checkout-board",
          claims_remote: "github.com/acme/claims",
          claim_ticket_id: "chk-1",
          inserted_at: @noon
        },
        more
      )
    )
  end

  @doc "The incident `n` of `link`, new and due at noon, with `more` over its fields."
  def incident!(link, n, more \\ %{}) do
    Repo.insert!(
      struct!(
        %Incident{
          link_id: link.id,
          n: n,
          sentry_issue_id: "55#{n}",
          short_id: "CHECKOUT-3#{n}",
          state: :new,
          reason: :created,
          count: 3,
          users: 1,
          due_at: @noon,
          first_seen: @noon,
          last_seen: @noon
        },
        more
      )
    )
  end
end
