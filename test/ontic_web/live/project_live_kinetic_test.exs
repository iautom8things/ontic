defmodule OnticWeb.ProjectLiveKineticTest do
  # The fact panel shows a fact's qualifiers, a linked pull request's live
  # GitHub state and a linked person's accounts, none of them as facts.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Ledger, Ontology, People, Projects, Repo}
  alias Ontic.Ontology.Source
  alias Ontic.PrWatcher.Watch

  setup :register_and_log_in_owner

  setup do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Kinetic #{u}", slug: "kin-#{u}", domain: :work})

    node = fn kind, name, props ->
      Ontology.create_node(:owner, %{
        kind: kind,
        name: name,
        project_id: project.id,
        props: props
      })
    end

    {:ok, ticket} = node.(:ticket, "Move the poller #{u}", %{})

    {:ok, pr} =
      node.(:pull_request, "Poller PR #{u}", %{
        "url" => "https://github.com/acme/poller-#{u}/pull/12"
      })

    {:ok, zuri} = node.(:person, "Zuri Yale #{u}", %{})

    Repo.insert!(%Watch{
      repo_slug: "acme/poller-#{u}",
      pr_number: 12,
      domain: :work,
      target_kind: :worker,
      target_ref: "kin-#{u}",
      checks_state: :failure,
      review_state: :approved,
      last_checked_at: DateTime.utc_now(),
      expires_at: DateTime.add(DateTime.utc_now(), 7, :day)
    })

    {:ok, {_change, account}} =
      Ledger.transact({:system, :test}, "Observed Zuri", fn _ ->
        account = People.observe_slack!("U0ZURI#{u}0000000", ~U[2026-12-01 09:00:00Z])
        locator = %{"channel" => "C0KIN00001", "ts" => "#{u}.000100"}

        Source.insert_or_get!(%Source{
          kind: :slack_message,
          locator: locator,
          locator_key: Source.locator_key(locator),
          project_id: project.id,
          author_account_id: account.id
        })

        {:ok, account}
      end)

    {:ok, _} = People.link_account(account.id, zuri.id, :owner)

    {:ok, %{fact: blocked}} =
      Ontology.assert(:owner, %{
        subject_id: ticket.id,
        predicate: "blocked_by",
        object_id: pr.id,
        project_id: project.id,
        qualifiers: %{"via" => "#triage", "as_of" => "Dec 9 standup"}
      })

    {:ok, %{fact: works}} =
      Ontology.assert(:owner, %{
        subject_id: zuri.id,
        predicate: "works_on",
        object_id: ticket.id,
        project_id: project.id
      })

    %{project: project, pr: pr, zuri: zuri, blocked: blocked, works: works, u: u}
  end

  @tag spec: [
         "ontic.ontology.req.statement_qualifiers",
         "ontic.ontology.req.live_state_read_time",
         "ontic.people.req.link_account_domain_safe"
       ]
  test "the panel shows qualifiers, linked PR live state, and linked person accounts", ctx do
    {:ok, view, _html} = live(ctx.conn, "/projects/#{ctx.project.slug}?fact=#{ctx.blocked.ref}")
    render_async(view)

    assert has_element?(view, "#fact-qualifiers dt", "Via")
    assert has_element?(view, "#fact-qualifier-via", "#triage")
    assert has_element?(view, "#fact-qualifier-as_of", "Dec 9 standup")
    assert has_element?(view, "#fact-live-#{ctx.pr.id}", "Live on GitHub")
    assert has_element?(view, "#fact-live-#{ctx.pr.id}", "Open. Checks failing. Approved.")
    assert has_element?(view, "#fact-live-#{ctx.pr.id}", "acme/poller-#{ctx.u}#12")

    {:ok, view, _html} = live(ctx.conn, "/projects/#{ctx.project.slug}?fact=#{ctx.works.ref}")
    render_async(view)

    assert has_element?(view, "#fact-accounts-#{ctx.zuri.id}", "Slack")
    assert has_element?(view, "#fact-accounts-#{ctx.zuri.id}", "U0ZURI#{ctx.u}0000000")
    refute has_element?(view, "#fact-qualifiers")
    refute has_element?(view, "[id^='fact-live-']")
  end
end
