defmodule Ontic.SentryChartRows do
  @moduledoc """
  A watched Sentry project with an error in each place that the Sentry tab knows. All of it is
  made up.
  """
  alias Ontic.Events.Source
  alias Ontic.Repo
  alias Ontic.Sentry.{Incident, Link, Question}

  @titles %{
    "28" => "Tax rates did not come in time",
    "31" => "Cart of a guest has no currency",
    "29" => "Receipt without a store number",
    "24" => "Order saved twice",
    "26" => "Total is below zero",
    "22" => "Shipping webhook could not be read"
  }

  @doc "What the made-up Sentry calls them, by the number of the issue."
  def titles, do: @titles

  @doc "A watch of `project` that asks, or with `status: :shadow` one that only looks."
  def link!(project, now, more \\ %{}) do
    source =
      Repo.get_by(Source, provider: "sentry") ||
        Repo.insert!(%Source{
          provider: "sentry",
          workspace: "sentry.test/northstar",
          login: "sentry",
          domain: :work,
          connected: true
        })

    releases =
      for {version, hours} <- [{"checkout@0.311.4", 21}, {"checkout@0.312.0", 1}],
          at = iso(now, hours),
          do: %{"version" => version, "last_event" => iso(now, 0), "first_event" => at}

    %Link{
      project_id: project.id,
      source_id: source.id,
      home_machine: Ontic.Instances.name(),
      home_gen: 1,
      tenant: "sentry.test/northstar",
      sentry_project_id: "1",
      sentry_project_slug: "checkout-api",
      environment: "production",
      status: :active,
      board: "checkout",
      claims_board: "checkout",
      claims_remote: "github.com/acme/claims",
      claim_ticket_id: "chk-1",
      last_state_at: DateTime.add(now, -2, :minute),
      place: %{"releases" => releases}
    }
    |> struct!(more)
    |> Repo.insert!()
  end

  @doc "One error for each who can have it, or those with the numbers `only`."
  def rows!(link, now, only \\ nil) do
    ago = &DateTime.add(now, -round(&1 * 3600))
    log = fn lines -> for {to, hours} <- lines, do: line(ago.(hours), to) end

    for {n, fields} <- [
          {28,
           %{
             state: :asked,
             asked_count: 3,
             count: 64,
             users: 19,
             first_seen: ago.(18.3),
             ticket_id: "chk-5c1",
             log: log.(new: 18.3, asked: 18.2, asked: 14.2, asked: 12.2)
           }},
          {31,
           %{
             state: :asked,
             asked_count: 1,
             due_at: DateTime.add(now, 3, :hour),
             count: 48,
             users: 11,
             first_seen: ago.(1.2),
             log: log.(new: 1.2, asked: 1.1)
           }},
          {5, %{state: :new, count: 14, users: 6, first_seen: ago.(6), log: log.(new: 6)}},
          {29,
           %{
             state: :being_fixed,
             worker_ref: "chk-6d0",
             pr_repo: "acme/checkout",
             pr_number: 1158,
             count: 22,
             users: 9,
             first_seen: ago.(6),
             log: log.(new: 6, asked: 5.9, being_fixed: 5.5)
           }},
          {24,
           %{
             state: :being_fixed,
             pr_repo: "acme/checkout",
             pr_number: 1149,
             merged_at: ago.(20),
             count: 17,
             users: 6,
             first_seen: ago.(47),
             last_seen: ago.(1.5),
             log: log.(new: 47, asked: 46.9, being_fixed: 46)
           }},
          {26,
           %{
             state: :watching,
             pr_repo: "acme/checkout",
             pr_number: 1152,
             deployed_at: ago.(21),
             deploy_proof: :proven,
             watch_until: DateTime.add(now, 3, :hour),
             count: 312,
             users: 41,
             first_seen: ago.(25),
             last_seen: ago.(21.2),
             log: log.(new: 25, asked: 24.9, being_fixed: 24, fix_deployed: 21, watching: 20.4)
           }},
          {22,
           %{
             state: :closed,
             pr_repo: "acme/checkout",
             pr_number: 1147,
             deployed_at: ago.(54),
             deploy_proof: :proven,
             closed_at: ago.(29),
             closed_reason: :fixed,
             count: 31,
             users: 8,
             first_seen: ago.(130),
             last_seen: ago.(54.5),
             log: log.(new: 130, asked: 129, being_fixed: 120, fix_deployed: 54, closed: 29)
           }}
        ],
        only == nil or n in only do
      %Incident{
        link_id: link.id,
        ask_id: if(fields.state == :asked, do: ask!(link, n, now)),
        n: n,
        sentry_issue_id: to_string(n),
        short_id: "CHECKOUT-#{n}",
        url: "https://sentry.test/issues/#{n}/",
        level: "error",
        reason: :created,
        last_seen: ago.(0.1)
      }
      |> struct!(fields)
      |> Repo.insert!()
    end
  end

  # A watch that only looks writes its questions down as taken back.
  defp ask!(link, n, now) do
    void = if link.status == :shadow, do: %{void_at: now, void_reason: "shadow"}, else: %{}

    %Question{
      link_id: link.id,
      code: "Q#{n}",
      home_machine: link.home_machine,
      home_gen: link.home_gen,
      incidents: [%{"n" => n, "short_id" => "CHECKOUT-#{n}"}],
      about: %{"nobody" => if(n == 28, do: "Checkout has no PM, so nobody was asked.")}
    }
    |> struct!(void)
    |> Repo.insert!()
    |> Map.fetch!(:id)
  end

  defp line(at, to) do
    from = if to == :new, do: nil, else: "asked"
    %{"at" => DateTime.to_iso8601(at), "actor" => "ontic", "from" => from, "to" => to_string(to)}
  end

  defp iso(now, hours), do: now |> DateTime.add(-hours, :hour) |> DateTime.to_iso8601()
end
