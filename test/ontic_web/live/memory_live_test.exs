defmodule OnticWeb.MemoryLiveTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Ledger, Ontology, Pending, People, Projects, Repo}
  alias Ontic.Ontology.{Fact, Kind, LinkKind, Source}
  alias Ontic.Sessions.Session
  alias OnticWeb.Components.FactAuthorSheet
  alias OnticWeb.MemoryLive

  setup [:register_and_log_in_owner]

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  @tag spec: "ontic.web.project.req.fact_panel"
  test "a fact that an agent of another machine changed opens here and on its project's page", %{
    conn: conn
  } do
    project = create_project!(:work)
    {_node, kept} = assert_fact!(project, value: "Once a day", confirm?: true)
    actor = {:remote_agent, "annex", "harbor-pm", Ecto.UUID.generate(), :work}

    evidence = %{kind: :artifact, locator: %{"path" => "/repo/#{unique("notes")}.md"}}
    {:ok, %{fact: fact}} = Ontology.replace(actor, kept.id, %{value: "Twice a day"}, evidence)
    assert %{agent_changed: true} = fact

    for path <- [~p"/memory?fact=#{fact.ref}", ~p"/projects/#{project.slug}?fact=#{fact.ref}"] do
      {:ok, view, _html} = live(conn, path)
      render_async(view)
      assert has_element?(view, "#fact-review", "Changed by harbor-pm on annex")
      assert has_element?(view, "#fact-changed-note", "harbor-pm on annex changed this")
      assert has_element?(view, "#fact-history [data-who]", "harbor-pm on annex")
    end

    entries =
      for %{fact: %{ref: ref}} = entry <- Ontology.Timeline.list(project), do: {ref, entry}

    {_ref, entry} = List.keyfind(entries, fact.ref, 0)
    assert %{actor: :remote, actor_name: "harbor-pm on annex"} = entry
  end

  @tag spec: "ontic.web.project.req.fact_panel"
  test "a source whose address is no web address shows it as text", %{conn: conn} do
    project = create_project!(:work)

    for url <- ["javascript:void(0)", "file:///srv/demo.html", "localhost:3000/demo"] do
      {_node, kept} = assert_fact!(project, confirm?: true)
      evidence = %{kind: :jira_issue, locator: %{"key" => unique("DEMO")}, url: url}
      {:ok, %{fact: fact}} = Ontology.replace(:owner, kept.id, %{value: url}, evidence)

      for path <- [~p"/memory?fact=#{fact.ref}", ~p"/projects/#{project.slug}?fact=#{fact.ref}"] do
        {:ok, view, _html} = live(conn, path)
        render_async(view)
        assert has_element?(view, "#fact-sources [id^=source-address-]", url)
        refute has_element?(view, "#fact-sources a")
      end
    end
  end

  defp create_project!(domain) do
    slug = unique("mem-proj")
    {:ok, project} = Projects.create(:owner, %{name: "Proj #{slug}", slug: slug, domain: domain})
    project
  end

  defp assert_fact!(project, opts) do
    kind = Keyword.get(opts, :kind, "note")
    name = Keyword.get(opts, :name, unique("Note"))
    predicate = Keyword.get(opts, :predicate, "note")
    value = Keyword.get(opts, :value, "checkout pipeline")
    confirm? = Keyword.get(opts, :confirm?, false)

    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: kind,
        name: name,
        project_id: project && project.id,
        domain: (project && project.domain) || :personal
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: predicate,
        value: value,
        project_id: project && project.id,
        sources: [
          %{
            kind: :slack_message,
            locator: %{channel: "C0MEMTEST", ts: unique("1700000")},
            title: "#memory-notes",
            excerpt: value
          }
        ]
      })

    fact =
      if confirm? do
        {:ok, confirmed} = Ontology.confirm(:owner, fact.id)
        confirmed
      else
        fact
      end

    {node, fact}
  end

  defp say!(node, predicate, attrs) do
    {:ok, %{fact: fact}} =
      Ontology.assert(
        :owner,
        Map.merge(attrs, %{subject_id: node.id, predicate: predicate, project_id: node.project_id})
      )

    fact
  end

  @tag spec: ["ontic.web.shell.req.memory_place", "ontic.ontology.req.decision_records"]
  test "Decisions draws who decided, why and what it replaced only when they need a row", %{
    conn: conn
  } do
    project = create_project!(:work)
    {_node, premise} = assert_fact!(project, value: "One database")
    {old, old_claim} = assert_fact!(project, kind: "decision", value: "Use Redis", confirm?: true)
    {new, claim} = assert_fact!(project, kind: "decision", value: "Use Postgres", confirm?: true)

    {:ok, bare} =
      Ontology.create_node(:owner, %{
        kind: :decision,
        name: unique("Bare"),
        project_id: project.id
      })

    link = say!(new, "supersedes", %{object_id: old.id})
    alone = say!(bare, "because", %{value: "Nothing else is known"})
    shaky = say!(new, "because", %{value: "It is one store", derived_from: [premise.ref]})
    # More than a page, all newer than the decision's own claim.
    reasons = for n <- 1..51, do: say!(new, "because", %{value: "Reason #{n}"})
    reason = List.last(reasons)

    row? = fn view, fact -> has_element?(view, "#fact-row-#{fact.ref}") end

    open = fn query ->
      {:ok, view, _} = live(conn, "/memory?tab=decisions&project=#{project.id}#{query}")
      render_async(view)
      view
    end

    view = open.("")
    assert row?.(view, claim) and row?.(view, old_claim) and row?.(view, alone)
    refute row?.(view, link) or row?.(view, shaky) or row?.(view, reason)
    refute has_element?(view, "#memory-load-more")

    assert has_element?(view, "#fact-row-#{old_claim.ref}", "Superseded by #{new.name}")
    refute has_element?(view, "#fact-row-#{claim.ref}", "Superseded by")

    # A filter that leaves the claim out draws no hidden fact in its place.
    refute row?.(open.("&review=needs_review"), reason)

    # The hidden reason opens from the decision's panel and takes a review there.
    view |> element("#fact-row-#{claim.ref}") |> render_click()
    view |> element("#fact-panel a[href*='#{reason.ref}']", reason.value) |> render_click()
    view |> element("#fact-confirm") |> render_click()
    assert Repo.reload!(reason).review == :confirmed

    {:ok, _} = Ontology.retract(:owner, premise.id)
    assert row?.(open.(""), shaky)

    {:ok, _} = Ontology.retract(:owner, claim.id)
    view = open.("")
    assert row?.(view, reason)
    refute has_element?(view, "#fact-row-#{old_claim.ref}", "Superseded by")
  end

  @tag spec: ["ontic.web.shell.req.memory_place", "ontic.ontology.req.linked_facts_wait"]
  test "a fact that ended on a linked machine waits under Needs review, and is kept or ended there",
       %{conn: conn} do
    project = create_project!(:work)
    :ok = Ontic.Safety.Switches.switch(:owner, :linked_facts, false)

    [kept, ended] =
      for value <- ["kept here", "ended here"] do
        {_node, fact} = assert_fact!(project, value: value, confirm?: true)
        %{rows: [row]} = Ontology.Sync.export(project, [fact.id])
        at = DateTime.to_iso8601(DateTime.utc_now())
        end_there = %{"rev" => 2, "retired_at" => at, "end_reason" => "retracted"}
        row = Map.update!(row, "life", &Map.merge(&1, end_there))
        {:ok, %{changed: 1}} = Ontology.Sync.import(project, "annex", [row])
        fact
      end

    {:ok, view, _html} = live(conn, "/memory?tab=facts&project=#{project.id}&review=needs_review")
    render_async(view)

    for fact <- [kept, ended],
        do: assert(has_element?(view, "#fact-row-#{fact.ref}", "Ended elsewhere"))

    view |> element("#fact-row-#{kept.ref}") |> render_click()
    assert has_element?(view, "#fact-there", "This ended on annex.")
    refute has_element?(view, "#fact-premise-note")
    view |> element("#fact-confirm") |> render_click()
    render_async(view)
    refute has_element?(view, "#fact-row-#{kept.ref}")
    assert Ontology.Fact.standing?(Repo.reload!(kept))

    view |> element("#fact-row-#{ended.ref}") |> render_click()
    view |> element("#fact-as-there") |> render_click()
    refute Ontology.Fact.standing?(Repo.reload!(ended))

    # Undo brings it back.
    view |> element("#memory-fact-toast-undo") |> render_click()
    assert Ontology.Fact.standing?(Repo.reload!(ended))
  end

  @tag spec: ["ontic.web.shell.req.memory_place", "ontic.ontology.req.linked_facts_wait"]
  test "a change and a replacement from a linked machine say what waits", %{conn: conn} do
    project = create_project!(:work)
    :ok = Ontic.Safety.Switches.switch(:owner, :linked_facts, false)
    {old, fact} = assert_fact!(project, kind: "decision", confirm?: true)
    {new, _claim} = assert_fact!(project, kind: "decision")

    {:ok, %{fact: link}} =
      Ontology.assert(:owner, %{
        subject_id: new.id,
        predicate: "supersedes",
        object_id: old.id,
        project_id: project.id
      })

    %{rows: rows} = Ontology.Sync.export(project, [fact.id, link.id])
    {[row], [replaces]} = Enum.split_with(rows, &(&1["id"] == fact.id))
    {:ok, _} = Ontology.retract(:owner, link.id)
    later = DateTime.utc_now() |> DateTime.add(9, :day) |> DateTime.to_iso8601()
    row = Map.update!(row, "life", &Map.merge(&1, %{"rev" => 2, "valid_from" => later}))
    id = Ecto.UUID.generate(version: 7)
    {:ok, %{changed: 1}} = Ontology.Sync.import(project, "annex", [row])
    {:ok, %{new: 1}} = Ontology.Sync.import(project, "annex", [%{replaces | "id" => id}])
    link = Repo.get!(Ontology.Fact, id)

    {:ok, view, _html} = live(conn, "/memory?tab=facts&project=#{project.id}&review=needs_review")
    render_async(view)
    assert has_element?(view, "#fact-row-#{link.ref}", "Would replace yours")
    view |> element("#fact-row-#{link.ref}") |> render_click()
    assert has_element?(view, "#fact-there", "would replace a decision you confirmed here")
    refute has_element?(view, "#fact-as-there")

    assert has_element?(view, "#fact-row-#{fact.ref}", "Changed elsewhere")
    view |> element("#fact-row-#{fact.ref}") |> render_click()
    assert has_element?(view, "#fact-there", "changed on annex")
    view |> element("#fact-as-there", "Take the change") |> render_click()
    assert Repo.reload!(fact).valid_from != fact.valid_from
  end

  @tag spec: [
         "ontic.web.shell.req.memory_place",
         "ontic.web.project.req.fact_authoring_and_autonomy"
       ]
  test "renders /memory tabs, filters facts by search/project/domain/kind/review, and opens inline fact panel with session context cue",
       %{conn: conn} do
    work_project = create_project!(:work)
    personal_project = create_project!(:personal)

    {_n1, confirmed_fact} =
      assert_fact!(work_project,
        kind: "note",
        name: "Billing API #{unique("s")}",
        predicate: "note",
        value: "invoice settlement alpha",
        confirm?: true
      )

    {_n2, unreviewed_fact} =
      assert_fact!(personal_project,
        kind: "person",
        name: "Samira #{unique("p")}",
        predicate: "note",
        value: "homelab advisor beta",
        confirm?: false
      )

    {:ok, view, _html} = live(conn, ~p"/memory")
    render_async(view)

    assert {:ok, _socket} = MemoryLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

    assert {:ok, _socket} =
             FactAuthorSheet.update(
               %{id: "fact-author-sheet", mode: :fact, projects: [], project: nil},
               %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}
             )

    assert has_element?(view, "#memory-page")
    assert has_element?(view, "#memory-tabs")
    assert has_element?(view, "#fact-row-#{confirmed_fact.ref}")
    assert has_element?(view, "#fact-row-#{unreviewed_fact.ref}")

    # Filter by search query
    view
    |> form("#memory-filters", %{
      "filters" => %{
        "q" => "invoice settlement alpha",
        "domain" => "",
        "project" => "",
        "kind" => "",
        "review" => ""
      }
    })
    |> render_change()

    render_async(view)
    assert has_element?(view, "#fact-row-#{confirmed_fact.ref}")
    refute has_element?(view, "#fact-row-#{unreviewed_fact.ref}")

    view |> form("#memory-filters", %{"filters" => %{"q" => "zzqxv"}}) |> render_change()
    render_async(view)

    assert has_element?(
             view,
             "#memory-facts-empty",
             ~r/matches these filters\.\s+\d+ facts are hidden/
           )

    # Clear filters restores both
    view |> element("#memory-filters-clear") |> render_click()
    render_async(view)
    assert has_element?(view, "#fact-row-#{confirmed_fact.ref}")
    assert has_element?(view, "#fact-row-#{unreviewed_fact.ref}")

    # Filter by project + kind + confirmed review state
    view
    |> form("#memory-filters", %{
      "filters" => %{
        "q" => "",
        "domain" => "work",
        "project" => work_project.id,
        "kind" => "note",
        "review" => "confirmed"
      }
    })
    |> render_change()

    render_async(view)
    assert has_element?(view, "#fact-row-#{confirmed_fact.ref}")
    refute has_element?(view, "#fact-row-#{unreviewed_fact.ref}")

    # Open inline fact panel and verify quiet "In session context" cue
    view |> element("#fact-row-#{confirmed_fact.ref}") |> render_click()
    assert has_element?(view, "#fact-panel")
    assert has_element?(view, "#fact-session-context", "In session context")
  end

  @tag spec: "ontic.web.shell.req.memory_place"
  test "facts that were put away show only under their own review filter", %{conn: conn} do
    project = create_project!(:work)
    {node, kept} = assert_fact!(project, kind: "ticket", name: unique("Ticket"), value: "a trap")

    {:ok, %{fact: away}} =
      Ontology.assert({:backfill, Ecto.UUID.generate()}, %{
        subject_id: node.id,
        predicate: "note",
        value: "moved to done",
        project_id: project.id
      })

    {:ok, %{total: 1}} =
      Ontology.put_away(:owner, project, subjects: ["ticket"], apply: true)

    {:ok, view, _html} = live(conn, ~p"/memory?domain=work&project=#{project.id}")
    render_async(view)
    assert has_element?(view, "#fact-row-#{kept.ref}")
    refute has_element?(view, "#fact-row-#{away.ref}")

    view |> form("#memory-filters", %{"filters" => %{"review" => "put_away"}}) |> render_change()
    render_async(view)
    refute has_element?(view, "#fact-row-#{kept.ref}")
    assert has_element?(view, "#fact-row-#{away.ref}")

    view |> element("#fact-row-#{away.ref}") |> render_click()
    assert has_element?(view, "#fact-panel", "Put away")
  end

  @tag spec: [
         "ontic.web.shell.req.memory_place",
         "ontic.web.project.req.fact_authoring_and_autonomy"
       ]
  test "supports confirm, correct, retract, and undo toast in /memory fact panel", %{conn: conn} do
    project = create_project!(:work)

    {_node, fact} =
      assert_fact!(project,
        kind: "note",
        name: "Mailer #{unique("m")}",
        predicate: "note",
        value: "nightly digest gamma",
        confirm?: false
      )

    {:ok, view, _html} = live(conn, ~p"/memory?fact=#{fact.ref}")
    render_async(view)

    assert has_element?(view, "#fact-panel")
    assert has_element?(view, "#fact-confirm")

    # Confirm and undo
    view |> element("#fact-confirm") |> render_click()
    assert Repo.get!(Fact, fact.id).review == :confirmed
    assert has_element?(view, "#memory-fact-toast", "Confirmed")

    view |> element("#memory-fact-toast-undo") |> render_click()
    assert Repo.get!(Fact, fact.id).review == :unreviewed

    # Correct inline
    view |> element("#fact-correct") |> render_click()

    view
    |> form("#correct-form", %{"correction" => %{"value" => "hourly digest gamma"}})
    |> render_submit()

    assert has_element?(view, "#fact-panel", "hourly digest gamma")
    assert has_element?(view, "#memory-fact-toast", "Corrected")

    # Retract the corrected fact
    view |> element("#fact-retract") |> render_click()
    assert has_element?(view, "#memory-fact-toast", "Retracted")
  end

  @tag spec: "ontic.ontology.req.personal_fact_own_entry"
  test "a personal fact about a picked work subject stands on a personal entry", %{conn: conn} do
    name = unique("Mira")
    {:ok, mira} = Ontology.create_node(:owner, %{kind: "person", name: name, domain: :work})

    {:ok, view, _html} = live(conn, ~p"/memory")
    render_async(view)
    view |> element("#memory-add-fact") |> render_click()

    view
    |> element("#fact-author-form")
    |> render_submit(%{
      "author" => %{
        "domain" => "personal",
        "subject_kind" => "person",
        "subject_id" => mira.id,
        "predicate" => "note",
        "value" => "Plays chess with #{name}."
      }
    })

    fact = Fact |> Repo.get_by!(value: "Plays chess with #{name}.") |> Repo.preload(:subject)
    assert %{name: ^name, domain: :personal} = fact.subject
  end

  @tag spec: "ontic.web.project.req.fact_authoring_and_autonomy"
  test "a new domain keeps the name of the subject they picked", %{conn: conn} do
    name = unique("Mira")
    {:ok, mira} = Ontology.create_node(:owner, %{kind: "person", name: name, domain: :work})
    {:ok, view, _html} = live(conn, ~p"/memory")
    render_async(view)
    view |> element("#memory-add-fact") |> render_click()
    change = &(view |> element("#fact-author-form") |> render_change(%{"author" => &1}))

    change.(%{"subject_kind" => "person"})
    change.(%{"subject_id" => mira.id})
    refute has_element?(view, "#fact-author-subject-name")
    change.(%{"subject_id" => mira.id, "domain" => "personal"})
    assert has_element?(view, "#fact-author-subject-name[value='#{name}']")

    view
    |> form("#fact-author-form", %{"author" => %{"value" => "Sings with #{name}."}})
    |> render_submit()

    fact = Fact |> Repo.get_by!(value: "Sings with #{name}.") |> Repo.preload(:subject)
    assert %{name: ^name, domain: :personal} = fact.subject
  end

  @tag spec: [
         "ontic.web.shell.req.memory_place",
         "ontic.web.project.req.fact_authoring_and_autonomy"
       ]
  test "authors a confirmed fact and a confirmed decision via FactAuthorSheet with Undo toasts",
       %{
         conn: conn
       } do
    project = create_project!(:work)
    subject_name = "Gateway #{unique("gw")}"
    fact_value = "serves webhook traffic delta"
    decision_title = "Freeze deploys on Fridays #{unique("dec")}"
    decision_text = "No production releases after 14:00 on Fridays."

    {:ok, view, _html} = live(conn, ~p"/memory")
    render_async(view)

    # Author a confirmed project-scoped fact
    view |> element("#memory-add-fact") |> render_click()
    assert has_element?(view, "#fact-author-sheet")

    view
    |> form("#fact-author-form", %{
      "author" => %{
        "project_id" => project.id,
        "subject_kind" => "note",
        "subject_name" => subject_name,
        "predicate" => "note",
        "value" => fact_value
      }
    })
    |> render_submit()

    refute has_element?(view, "#fact-author-sheet")
    assert has_element?(view, "#memory-fact-toast", "Added fact")
    assert has_element?(view, "#fact-panel", fact_value)

    authored_fact = Repo.get_by!(Fact, value: fact_value, project_id: project.id)
    assert authored_fact.review == :confirmed
    assert authored_fact.predicate == "note"

    # Undo authored fact retracts it
    view |> element("#memory-fact-toast-undo") |> render_click()
    assert Repo.get!(Fact, authored_fact.id).end_reason == :retracted

    # Author a confirmed decision directly from /memory
    view |> element("#memory-add-decision") |> render_click()
    assert has_element?(view, "#fact-author-sheet")
    assert has_element?(view, "#fact-author-title", "Add decision")

    view
    |> form("#fact-author-form", %{
      "author" => %{
        "project_id" => project.id,
        "subject_name" => decision_title,
        "value" => decision_text
      }
    })
    |> render_submit()

    refute has_element?(view, "#fact-author-sheet")
    assert has_element?(view, "#memory-fact-toast", "Added decision")
    assert has_element?(view, "#fact-panel", decision_text)

    decision_fact = Repo.get_by!(Fact, value: decision_text, predicate: "agreement")
    assert decision_fact.review == :confirmed

    # Switch to Decisions tab and verify the decision appears
    view |> element("#memory-tabs button[phx-value-tab='decisions']") |> render_click()
    render_async(view)
    assert has_element?(view, "#fact-row-#{decision_fact.ref}")

    # Undo decision removes it
    view |> element("#memory-fact-toast-undo") |> render_click()
    reloaded = Repo.get(Fact, decision_fact.id)
    assert reloaded == nil or reloaded.retired_at != nil
  end

  @tag spec: "ontic.web.project.req.fact_authoring_and_autonomy"
  test "one plain sentence is enough to add a fact or a decision, with Undo", %{conn: conn} do
    project = create_project!(:work)
    {:ok, view, _html} = live(conn, ~p"/memory")
    render_async(view)

    for {mode, text} <- [
          {"fact", "The archive is read only #{unique("s")}."},
          {"decision", "Invoices go out by post #{unique("s")}."}
        ] do
      view |> element("#memory-add-#{mode}") |> render_click()

      view
      |> form("#fact-author-form", %{"author" => %{"project_id" => project.id, "value" => text}})
      |> render_submit()

      refute has_element?(view, "#fact-author-sheet")
      fact = Repo.get_by!(Fact, value_text: text)
      assert fact.review == :confirmed
      assert fact.project_id == project.id

      view |> element("#memory-fact-toast-undo") |> render_click()
      assert Repo.reload!(fact).retired_at
    end
  end

  @tag spec: ["ontic.web.shell.req.memory_place"]
  test "People tab lists people with linked accounts and filters facts when clicked", %{
    conn: conn
  } do
    project = create_project!(:work)
    person_name = "Nadia #{unique("person")}"

    {person, fact} =
      assert_fact!(project,
        kind: "person",
        name: person_name,
        predicate: "note",
        value: "Principal architect",
        confirm?: true
      )

    slack_id = unique("U")
    now = DateTime.utc_now()

    {:ok, {_change, account}} =
      Ledger.transact({:system, :test}, "Observe Slack account", fn _ ->
        account = People.observe!(:slack_user, slack_id, now, now)

        Source.insert_or_get!(%Source{
          kind: :slack_message,
          locator: %{channel: "C0MEMTEST", ts: unique("1700001")},
          locator_key: Source.locator_key(%{channel: "C0MEMTEST", ts: unique("1700001")}),
          title: "#memory-notes",
          project_id: project.id,
          author_account_id: account.id,
          observed_at: now
        })

        {:ok, account}
      end)

    {:ok, _linked} = People.link_account(account.id, person.id, :owner)

    {:ok, view, _html} = live(conn, ~p"/memory?tab=people")
    render_async(view)

    assert has_element?(view, "#person-row-#{person.id}", person_name)
    assert has_element?(view, "#person-row-#{person.id}", slack_id)
    assert has_element?(view, "#person-row-#{person.id} [data-who='person']", "NP")
    refute has_element?(view, "#person-row-#{person.id} [data-mark='unknown']")
    refute has_element?(view, "#person-row-#{person.id} .hero-question-mark-circle")

    # Clicking person filters Facts tab to that person
    view |> element("#person-row-#{person.id}") |> render_click()
    render_async(view)
    assert has_element?(view, "#memory-subject-chip", person_name)
    assert has_element?(view, "#fact-row-#{fact.ref}")

    # Clearing subject chip removes subject filter
    view |> element("#memory-clear-subject") |> render_click()
    render_async(view)
    refute has_element?(view, "#memory-subject-chip")
  end

  @tag spec: ["ontic.web.shell.req.memory_place"]
  test "Schema tab lists approved and proposed kinds/link kinds with owner Approve and Reject", %{
    conn: conn
  } do
    project = create_project!(:work)

    {:ok, %{agent: proposer, version: version}} =
      Agents.create(:owner, %{
        slug: unique("proposer"),
        name: "Proposer #{unique("p")}",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    session =
      Repo.insert!(%Session{
        agent_id: proposer.id,
        agent_version_id: version.id,
        kind: :chat,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        domain: :work,
        project_id: project.id,
        status: :running
      })

    agent_actor = {:agent, proposer.id, session.id, 1}

    approve_kind_key = unique("runbook") |> String.replace("-", "_")
    reject_kind_key = unique("vendor") |> String.replace("-", "_")
    approve_link_key = unique("mirrors") |> String.replace("-", "_")

    {:ok, _k1} =
      Ontology.propose_kind(agent_actor, %{
        key: approve_kind_key,
        label: "Runbook",
        family: :artifacts
      })

    {:ok, _k2} =
      Ontology.propose_kind(agent_actor, %{
        key: reject_kind_key,
        label: "Vendor",
        family: :work
      })

    {:ok, _lk1} =
      Ontology.propose_link_kind(agent_actor, %{
        key: approve_link_key,
        label: "Mirrors",
        from_kinds: ["repo"],
        to_kinds: ["repo"],
        object: :node,
        cardinality: :many
      })

    [proposal_item] = Pending.open_for(:proposal, "kind_key", reject_kind_key)

    {:ok, view, _html} = live(conn, ~p"/memory?tab=schema")
    render_async(view)

    assert has_element?(view, "#schema-kinds")
    assert has_element?(view, "#schema-link-kinds")
    assert has_element?(view, "#proposed-kind-#{approve_kind_key}")
    assert has_element?(view, "#proposed-kind-#{reject_kind_key}")
    assert has_element?(view, "#proposed-link-#{approve_link_key}")

    # Approve proposed kind -> moves to approved kinds with Undo toast
    view |> element("#approve-kind-#{approve_kind_key}") |> render_click()
    assert Repo.get_by!(Kind, key: approve_kind_key).status == :approved
    assert has_element?(view, "#approved-kind-#{approve_kind_key}")
    assert has_element?(view, "#memory-fact-toast", "Approved kind Runbook")

    # Approve proposed link kind -> moves to approved link kinds
    view |> element("#approve-link-kind-#{approve_link_key}") |> render_click()
    assert Repo.get_by!(LinkKind, key: approve_link_key).status == :approved
    assert has_element?(view, "#approved-link-#{approve_link_key}")

    # Reject proposed kind -> settles pending proposal and hides from active proposed list
    view |> element("#reject-kind-#{reject_kind_key}") |> render_click()
    refute has_element?(view, "#proposed-kind-#{reject_kind_key}")
    assert has_element?(view, "#schema-declined")
    assert Repo.get!(Pending.Item, proposal_item.id).status == :settled
  end

  test "keeps stable toolbar height across all tabs including Schema and decouples ?fact= from tab reloads",
       %{conn: conn} do
    project = create_project!(:work)

    {_n1, fact_a} =
      assert_fact!(project,
        kind: "note",
        name: "Alpha #{unique("a")}",
        predicate: "note",
        value: "first note",
        confirm?: true
      )

    {_n2, fact_b} =
      assert_fact!(project,
        kind: "note",
        name: "Beta #{unique("b")}",
        predicate: "note",
        value: "second note",
        confirm?: true
      )

    {:ok, view, _html} = live(conn, ~p"/memory")
    render_async(view)

    for tab <- ~w(facts decisions people schema) do
      if tab != "facts" do
        view |> element("#memory-tabs button[phx-value-tab='#{tab}']") |> render_click()
        render_async(view)
      end

      assert has_element?(view, "#memory-toolbar[class*='min-h-(--o-control-sm)']")

      if tab == "schema" do
        assert has_element?(view, "#memory-toolbar #memory-schema-toolbar", "approved kinds")
      end
    end

    # Back to Facts tab: opening and closing ?fact= updates selection synchronously without reloading the tab.
    view |> element("#memory-tabs button[phx-value-tab='facts']") |> render_click()
    render_async(view)

    view |> element("#fact-row-#{fact_a.ref}") |> render_click()
    assert has_element?(view, "#fact-panel")
    assert has_element?(view, "#fact-row-#{fact_a.ref}[aria-current='true']")
    refute has_element?(view, "#memory-loading")

    view |> element("#fact-row-#{fact_b.ref}") |> render_click()
    assert has_element?(view, "#fact-row-#{fact_b.ref}[aria-current='true']")
    refute has_element?(view, "#fact-row-#{fact_a.ref}[aria-current='true']")
  end

  describe "merging two things" do
    @describetag spec: ["ontic.web.shell.req.memory_merge", "ontic.ontology.req.merge_by_hand"]

    setup do
      name = unique("Harbor")
      slug = unique("harbor")
      {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: :personal})

      {:ok, loose} =
        Ontology.create_node(:owner, %{kind: "project", name: name <> " app", domain: :personal})

      own = Repo.get!(Ontology.Node, project.node_id)
      say!(own, "note", %{value: "Runs on two machines"})
      say!(loose, "note", %{value: "Runs on two machines"})
      fact = say!(loose, "note", %{value: "Written in Elixir"})
      %{own: own, loose: loose, fact: fact}
    end

    defp open(conn, path) do
      {:ok, view, _html} = live(conn, path)
      render_async(view)
      view
    end

    test "from the loose one: the project's own stays, and Undo takes it back", ctx do
      %{own: own, loose: loose} = ctx
      view = open(ctx.conn, "/memory?subject=#{loose.id}&domain=")
      view |> element("#memory-merge") |> render_click()

      view |> element("#merge-find") |> render_change(%{words: own.name})
      view |> element("#merge-pick-#{own.id}") |> render_click()
      assert has_element?(view, "#merge-stays-#{own.id}-input[checked]")
      assert has_element?(view, "#merge-preview", "2 facts move to #{own.name}.")
      assert has_element?(view, "#merge-preview", "1 of them is there already")

      view |> form("#merge-stays") |> render_submit()
      assert_patch(view)
      render_async(view)
      refute has_element?(view, "#merge-sheet")
      assert has_element?(view, "#memory-subject-chip", own.name)
      assert %{merged_into_id: into} = Repo.reload!(loose)
      assert into == own.id

      view |> element("#memory-fact-toast-undo") |> render_click()
      assert %{retired_at: nil, merged_into_id: nil} = Repo.reload!(loose)
    end

    test "the owner turns it round, and takes it back from the sheet later", ctx do
      %{own: own, loose: loose} = ctx

      {:ok, _other} =
        Ontology.create_node(:owner, %{kind: "project", name: "zz", domain: :personal})

      view = open(ctx.conn, "/memory?subject=#{own.id}&merge=1&domain=")
      view |> element("#merge-pick-#{loose.id}") |> render_click()
      view |> element("#merge-stays") |> render_change(%{stays: loose.id})
      assert has_element?(view, "#merge-preview", "1 fact moves to #{loose.name}.")
      view |> element("#merge-stays") |> render_change(%{stays: own.id})
      view |> form("#merge-stays") |> render_submit()

      view = open(ctx.conn, "/memory?subject=#{own.id}&merge=1&domain=")
      view |> element("#merge-take-back-#{loose.id}") |> render_click()
      assert %{merged_into_id: nil} = Repo.reload!(loose)
    end

    test "says so in words when it is too late", ctx do
      %{own: own, loose: loose, fact: fact} = ctx
      {:ok, _merge} = Ontology.merge_nodes(:owner, own.id, loose.id)
      %{replaced_by_id: now} = Repo.reload!(fact)
      {:ok, _fact} = Ontology.confirm(:owner, now)

      view = open(ctx.conn, "/memory?subject=#{own.id}&merge=1&domain=")
      view |> element("#merge-take-back-#{loose.id}") |> render_click()
      assert has_element?(view, "#merge-sheet-error", "can no longer be taken back")
      assert %{merged_into_id: into} = Repo.reload!(loose)
      assert into == own.id
    end
  end
end
