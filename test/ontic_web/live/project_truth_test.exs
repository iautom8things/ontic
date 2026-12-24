defmodule OnticWeb.ProjectTruthTest do
  use OnticWeb.ConnCase, async: true
  @moduletag :web_pages
  import Phoenix.LiveViewTest
  alias Ontic.{Ontology, Projects}

  setup :register_and_log_in_owner

  defp agreement(project, topic, value) do
    {:ok, %{fact: fact}} =
      Ontology.capture_agreement(:owner, project, topic, value, %{
        "message" => Ecto.UUID.generate()
      })

    fact
  end

  @tag spec: "ontic.web.project.req.fact_retract"
  test "Change refuses an agreement opened from another project in the same domain", %{conn: conn} do
    {:ok, p} = Projects.create(:owner, %{name: "Databases", domain: :work})
    {:ok, other} = Projects.create(:owner, %{name: "Other", domain: :work})
    foreign = agreement(other, "Cache", "Redis")
    {:ok, view, _} = live(conn, "/projects/#{p.slug}?tab=truth&fact=#{foreign.ref}")
    render_async(view)
    view |> element("#fact-correct") |> render_click()
    view |> form("#correct-form", correction: %{value: "Postgres"}) |> render_submit()
    assert has_element?(view, "[role=alert]", "Open this fact in its own project")
    assert Ontology.Fact.standing?(Ontic.Repo.reload!(foreign))
  end

  @tag spec: ["ontic.web.project.req.fact_retract", "ontic.ontology.req.project_truth"]
  test "Change keeps the decision and Retire never restores an older revision", %{conn: conn} do
    {:ok, p} = Projects.create(:owner, %{name: "Databases", domain: :work})

    {:ok, %{fact: old} = receipt} =
      Ontology.capture_agreement(:owner, p, "Storage", "SQLite", %{"message" => "first"})

    {:ok, view, _} = live(conn, "/projects/#{p.slug}?tab=truth&fact=#{old.ref}")
    render_async(view)
    assert has_element?(view, "#fact-correct", "Change")
    view |> element("#fact-correct") |> render_click()
    view |> form("#correct-form", correction: %{value: "Postgres"}) |> render_submit()
    assert [current] = Ontology.Resolver.agreements(p).current
    assert current.subject_id == old.subject_id
    assert current.value == "Postgres"
    assert Ontic.Repo.reload!(old).replaced_by_id == current.id
    assert {:error, :changed_since} = Ontology.undo(:owner, receipt.change_id)
    assert {:error, :decision_changed} = Ontology.revise_agreement(:owner, old, :retire)
    assert has_element?(view, "#fact-retract", "Retire")
    view |> element("#fact-retract") |> render_click()
    assert %{current: [], history: [_, _]} = Ontology.Resolver.agreements(p)
  end

  @tag spec: ["ontic.ontology.req.project_truth", "ontic.web.project.req.overview_sections"]
  test "the affected plan explains its premise and the prior decision names its dependent", %{
    conn: conn
  } do
    {:ok, project} = Projects.create(:owner, %{name: "Review plans", domain: :work})

    decision = fn name, text, premises ->
      {:ok, node} =
        Ontology.create_node(:owner, %{kind: :decision, name: name, project_id: project.id})

      {:ok, %{fact: fact}} =
        Ontology.assert(:owner, %{
          subject_id: node.id,
          predicate: "note",
          value: text,
          project_id: project.id,
          derived_from: premises
        })

      fact
    end

    premise = decision.("Schedule", "Start Monday", [])
    plan = decision.("Rollout", "Enable sync", [premise.ref])
    {:ok, _} = Ontology.retract(:owner, premise.id)
    {:ok, view, _} = live(conn, "/projects/#{project.slug}")
    render_async(view)
    assert has_element?(view, "#sec-attention #fact-row-#{plan.ref}", "A premise changed")
    refute has_element?(view, "#sec-decisions")
    render_patch(view, "/projects/#{project.slug}?tab=truth")
    render_async(view)
    view |> element("#decision-filter-attention") |> render_click()
    render_async(view)
    view |> element("#fact-row-#{plan.ref}") |> render_click()
    assert has_element?(view, "#fact-panel", "Start Monday")
    view |> element("#decision-filter-history") |> render_click()
    render_async(view)
    view |> element("#fact-row-#{premise.ref}") |> render_click()
    assert has_element?(view, "#fact-panel a[href*='#{plan.ref}']", "Rollout")
  end

  @tag spec: ["ontic.web.project.req.fact_panel", "ontic.ontology.req.decision_records"]
  test "a decision's panel shows who decided, why and what it supersedes once recorded", %{
    conn: conn
  } do
    {:ok, project} = Projects.create(:owner, %{name: "Queue plans", domain: :work})
    old = agreement(project, "Queue", "Use Redis")
    new = agreement(project, "Job store", "Use Postgres")

    {:ok, ana} =
      Ontology.create_node(:owner, %{kind: :person, name: "Ana Diaz", project_id: project.id})

    for attrs <- [
          %{predicate: "decided_by", object_id: ana.id},
          %{predicate: "because", value: "One store to back up"},
          %{predicate: "supersedes", object_id: old.subject_id}
        ] do
      {:ok, _} =
        Ontology.assert(
          :owner,
          Map.merge(attrs, %{subject_id: new.subject_id, project_id: project.id})
        )
    end

    {:ok, view, _} = live(conn, "/projects/#{project.slug}?tab=truth&fact=#{new.ref}")
    render_async(view)

    assert has_element?(view, "#truth-rows", "Use Postgres")
    refute has_element?(view, "#truth-rows", "One store to back up")
    assert has_element?(view, "#fact-row-#{old.ref}", "Superseded by Job store")
    refute has_element?(view, "#fact-row-#{new.ref}", "Superseded by")

    for {label, value} <- [
          {"Decided by", "Ana Diaz"},
          {"Because", "One store to back up"},
          {"Supersedes", "Queue"}
        ] do
      assert has_element?(view, "#fact-panel h3", label)
      assert has_element?(view, "#fact-panel h3 + ul a", value)
    end

    {:ok, view, _} = live(conn, "/projects/#{project.slug}?tab=truth&fact=#{old.ref}")
    render_async(view)
    assert has_element?(view, "#fact-panel h3", "Applies to")
    refute has_element?(view, "#fact-panel h3", "Because")

    {:ok, view, _} = live(conn, "/memory?tab=decisions&fact=#{new.ref}")
    render_async(view)
    assert has_element?(view, "#fact-panel h3 + ul a", "One store to back up")
  end

  @tag spec: ["ontic.web.project.req.fact_panel", "ontic.ontology.req.decision_records"]
  test "a replaced decision's panel names its replacement once, while the link stands", %{
    conn: conn
  } do
    {:ok, project} = Projects.create(:owner, %{name: "Queue plans", domain: :work})
    old = agreement(project, "Queue", "Use Redis")
    name = "Job store " <> String.duplicate("kept beside the rest of the data ", 4) <> "for good"
    new = agreement(project, name, "Use Postgres")

    {:ok, %{fact: link}} =
      Ontology.assert(:owner, %{
        subject_id: new.subject_id,
        predicate: "supersedes",
        object_id: old.subject_id,
        project_id: project.id
      })

    open = fn path ->
      {:ok, view, _} = live(conn, path)
      render_async(view)
      view
    end

    paths = ["/projects/#{project.slug}?tab=truth&fact=#{old.ref}", "/memory?fact=#{old.ref}"]

    for path <- paths do
      view = open.(path)
      assert has_element?(view, "#fact-panel h3", "Superseded by")
      assert has_element?(view, "#fact-panel h3 + ul a[href*='#{link.ref}']", name)
      refute has_element?(view, "#fact-links")
    end

    {:ok, _} = Ontology.retract(:owner, link.id)

    for path <- paths do
      view = open.(path)
      assert has_element?(view, "#fact-panel h3", "Applies to")
      refute has_element?(view, "#fact-panel h3", "Superseded by")
      refute has_element?(view, "#fact-panel", "Job store")
    end
  end

  @tag spec: ["ontic.attention.conflict_object", "ontic.evals.answers_inline"]
  test "Work conflict labels and Keep buttons omit Personal and projectless citations", %{
    conn: conn
  } do
    n = System.unique_integer([:positive])
    {:ok, work} = Projects.create(:owner, %{name: "Office #{n}", domain: :work})
    {:ok, home} = Projects.create(:owner, %{name: "Home #{n}", domain: :personal})

    private = %{
      kind: :slack_message,
      locator: %{channel: home.slug, ts: "1.2"},
      project_id: home.id
    }

    projectless = %{private | project_id: nil, locator: %{channel: work.slug, ts: "1.3"}}
    visible = %{kind: :jira_issue, locator: %{issue: work.slug}, project_id: work.id}
    attrs = %{subject_id: work.node_id, project_id: work.id, predicate: "status"}

    {:ok, %{fact: fact}} =
      Ontology.assert(
        :owner,
        Map.merge(attrs, %{value: "active", sources: [private, projectless]})
      )

    {:ok, %{outcome: :conflict}} =
      Ontology.assert(
        :owner,
        Map.merge(attrs, %{value: "paused", sources: [private, projectless, visible]})
      )

    {:ok, view, _} = live(conn, "/projects/#{work.slug}?fact=#{fact.ref}")
    render_async(view)

    refute has_element?(view, "#fact-conflict", "Slack")
    refute has_element?(view, "#fact-conflict [aria-label*='Slack']")

    for {side, label} <- [{"a", "You"}, {"b", "Jira"}] do
      assert has_element?(view, "#fact-conflict-from-#{side}", label)
      assert has_element?(view, "#fact-conflict-keep-#{side}[aria-label*='#{label}']")
    end
  end

  @tag spec: "ontic.ontology.req.timeline_pages"
  test "Work Timeline excludes Personal changes before choosing page boundaries", %{conn: conn} do
    n = System.unique_integer([:positive])
    {:ok, work} = Projects.create(:owner, %{name: "Office #{n}", domain: :work})
    {:ok, home} = Projects.create(:owner, %{name: "Home #{n}", domain: :personal})

    [older, hidden, newer, latest] =
      for {project, value} <- [
            {work, "Older"},
            {home, "Private"},
            {work, "Newer"},
            {home, "Secret"}
          ] do
        {:ok, %{fact: fact}} =
          Ontology.assert(:owner, %{
            subject_id: work.node_id,
            project_id: project.id,
            predicate: "note",
            value: value
          })

        fact.ref
      end

    first = Ontology.Timeline.page(work, limit: 1)
    assert first.before
    assert for(%{fact: f} <- first.entries, do: f.ref) == [newer]
    last = Ontology.Timeline.page(work, limit: 1, before: first.before)
    refute last.before
    assert for(%{fact: f} <- last.entries, do: f.ref) == [older]

    {:ok, view, _} = live(conn, "/projects/#{work.slug}?tab=timeline")
    render_async(view)
    for ref <- [older, newer], do: assert(has_element?(view, ~s(#timeline a[href$="#{ref}"])))
    for ref <- [hidden, latest], do: refute(has_element?(view, ~s(#timeline a[href$="#{ref}"])))
  end

  @tag spec: "ontic.web.project.req.stats_links"
  test "Work rows and source filters hide Personal citations", %{conn: conn} do
    n = System.unique_integer([:positive])
    {:ok, work} = Projects.create(:owner, %{name: "Work #{n}", domain: :work})
    {:ok, home} = Projects.create(:owner, %{name: "Personal #{n}", domain: :personal})
    title = "Personal journal #{n}"
    source = %{kind: :manual, locator: %{"note" => home.slug}, project_id: home.id, title: title}

    attrs = %{
      subject_id: work.node_id,
      project_id: work.id,
      predicate: "note",
      value: "Review this",
      sources: [source]
    }

    {:ok, %{fact: fact}} = Ontology.assert(:owner, attrs)
    {:ok, %{sources: [%{source: private}]}} = Ontology.explain(fact.ref, as: :owner)
    assert private.title == title
    base = "/projects/#{work.slug}"
    {:ok, view, _} = live(conn, base <> "?review=unreviewed")
    render_async(view)
    assert has_element?(view, "#review-rows #fact-row-#{fact.ref}")
    refute has_element?(view, "#review-rows", title)
    render_patch(view, base)
    render_async(view)
    refute has_element?(view, "#source-row-#{private.id}")
    refute has_element?(view, "#overview", title)
    render_patch(view, base <> "?source=#{private.id}")
    render_async(view)
    refute has_element?(view, "#review-title", title)
    refute has_element?(view, "#fact-row-#{fact.ref}")
  end

  @tag spec: [
         "ontic.web.project.req.history_names",
         "ontic.ontology.req.project_truth",
         "ontic.web.project.req.fact_panel"
       ]
  test "Work history describes a conflict without exposing the Personal assertion", %{conn: conn} do
    n = System.unique_integer([:positive])
    {:ok, work} = Projects.create(:owner, %{name: "Office #{n}", domain: :work})
    {:ok, home} = Projects.create(:owner, %{name: "Home #{n}", domain: :personal})

    attrs = %{
      subject_id: work.node_id,
      predicate: "status",
      project_id: work.id,
      value: "In pilot"
    }

    {:ok, %{fact: fact}} = Ontology.assert(:owner, attrs)
    private = "Private holiday #{n}"

    assert {:ok, %{outcome: :conflict}} =
             Ontology.assert(:owner, %{attrs | project_id: home.id, value: private})

    {:ok, view, _} = live(conn, "/projects/#{work.slug}?tab=truth&fact=#{fact.ref}")
    render_async(view)
    assert has_element?(view, "#fact-history li", "In pilot")
    refute has_element?(view, "#fact-history", private)
    assert has_element?(view, "#fact-history li", "Conflict opened")

    for %{change: change} <- Ontology.Timeline.list(work) do
      refute Map.has_key?(change, :reason)
    end
  end

  @tag spec: "ontic.ontology.req.project_truth"
  test "project truth opens neighbors, copies confirmed facts and compares recorded dates", %{
    conn: conn
  } do
    n = System.unique_integer([:positive])
    {:ok, p} = Projects.create(:owner, %{slug: "truth-#{n}", name: "Truth #{n}", domain: :work})

    {:ok, person} =
      Ontology.create_node(:owner, %{project_id: p.id, kind: :person, name: "Ari #{n}"})

    {:ok, %{fact: link}} =
      Ontology.assert(:owner, %{
        subject_id: person.id,
        predicate: "owns",
        object_id: p.node_id,
        project_id: p.id
      })

    {:ok, _} = Ontology.confirm(:owner, link.id)

    {:ok, %{fact: note}} =
      Ontology.assert(:owner, %{
        subject_id: p.node_id,
        predicate: "note",
        value: "unconfirmed",
        project_id: p.id
      })

    {:ok, home} = Projects.create(:owner, %{name: "Private #{n}", domain: :personal})

    {:ok, %{fact: private_link}} =
      Ontology.assert(:owner, %{
        subject_id: person.id,
        predicate: "owns",
        object_id: home.node_id,
        project_id: home.id
      })

    {:ok, %{fact: private_note}} =
      Ontology.assert(:owner, %{
        subject_id: p.node_id,
        predicate: "note",
        value: "Private note",
        project_id: home.id
      })

    assert %{"unreviewed" => 1, "total" => 2} = OnticWeb.ProjectLive.Facts.stats(p)
    {:ok, view, _} = live(conn, "/projects/#{p.slug}?tab=truth")
    render_async(view)
    refute has_element?(view, "#fact-row-#{private_note.ref}")
    assert has_element?(view, "#brief-engineer[data-copy*='Ari']")
    assert has_element?(view, "#brief-agent[data-copy*='#{link.ref}']")
    refute has_element?(view, "#brief-agent[data-copy*='#{note.ref}']")
    assert has_element?(view, "#project-truth a[href*='review=unreviewed']")
    view |> element("#one-hop-map a[data-map-node]") |> render_click()
    assert has_element?(view, "#fact-panel")
    render_async(view)
    refute has_element?(view, "#fact-panel", home.name)
    refute has_element?(view, "#fact-panel a[href*='#{private_link.ref}']")
    render_patch(view, "/projects/#{p.slug}?tab=truth&fact=#{private_link.ref}")
    refute has_element?(view, "#fact-panel")

    view
    |> form("#truth-date", truth: %{date: "2001-01-01"})
    |> render_submit(%{"view" => "past"})

    render_async(view)
    assert has_element?(view, "#decision-records[open]")

    assert has_element?(view, "#truth-empty")

    view
    |> form("#truth-date", truth: %{date: "2001-01-01"})
    |> render_submit(%{"view" => "changes"})

    render_async(view)
    assert has_element?(view, "#fact-row-#{note.ref}", "Added")
    assert has_element?(view, "#fact-row-#{link.ref}", "Added")
  end

  @tag spec: "ontic.ontology.req.runtime_impact"
  @tag :tmp_dir
  test "a changed decision offers a read-only review of the stale paragraph and open tickets", %{
    conn: conn,
    tmp_dir: root
  } do
    {:ok, project} = Projects.create(:owner, %{name: "Archive", domain: :work, workdir: root})
    old = agreement(project, "Archive format", "Publish archives as ZIP")
    {:ok, %{fact: current}} = Ontology.revise_agreement(:owner, old, "Publish archives as TAR")
    file = Path.join(root, "README.md")
    passage = "Publish archives as ZIP.\nInclude a manifest."
    doc = "Overview\n\n" <> passage <> "\n\nPublish archives as TAR.\n\nZIP"
    File.write!(file, doc)

    Ontic.Bw.Store.put_for_test(%{path: root, domain: :work}, [
      %{"status" => "open", "id" => "arch-1", "title" => old.value},
      %{"status" => "closed", "id" => "arch-2", "title" => old.value}
    ])

    {:ok, view, _} = live(conn, "/projects/#{project.slug}?tab=truth")
    render_async(view)
    refute has_element?(view, "#decision-impact blockquote")
    view |> element("#impact-#{current.ref}") |> render_click()
    render_async(view)
    assert has_element?(view, "#decision-impact", "README.md:3")
    assert has_element?(view, "#decision-impact", "Ticket arch-1")
    refute has_element?(view, "#decision-impact", "arch-2")
    assert has_element?(view, "#decision-impact", current.value)
    assert has_element?(view, "#decision-impact blockquote", "Include a manifest.")
    assert File.read!(file) == doc
    File.ln_s!(file, Path.join(root, "linked.md"))

    assert %{may: [{"README.md", 3, ^passage}, {"Ticket arch-1", 1, _}], missing: ["linked.md"]} =
             Ontic.Ontology.ImpactScan.run(project, current.ref)

    refute Ontic.Ontology.ImpactScan.run(project, old.ref)
  end

  @tag spec: "ontic.web.project.req.fact_authoring_and_autonomy"
  test "Decisions tab opens FactAuthorSheet to record a confirmed decision with Undo toast", %{
    conn: conn
  } do
    n = System.unique_integer([:positive])
    {:ok, project} = Projects.create(:owner, %{name: "Decide #{n}", domain: :work})
    title = "Ship daily builds #{n}"
    statement = "Cut a release build at 16:00 every weekday."

    {:ok, view, _html} = live(conn, "/projects/#{project.slug}?tab=truth")
    render_async(view)
    assert has_element?(view, "#truth-add-decision")

    view |> element("#truth-add-decision") |> render_click()
    assert has_element?(view, "#fact-author-sheet")
    assert has_element?(view, "#fact-author-title", "Add decision")

    view
    |> form("#fact-author-form", %{
      "author" => %{
        "project_id" => project.id,
        "subject_name" => title,
        "value" => statement
      }
    })
    |> render_submit()

    refute has_element?(view, "#fact-author-sheet")
    assert has_element?(view, "#fact-toast", "Added decision")
    assert has_element?(view, "#project-truth", statement)

    decision = Ontic.Repo.get_by!(Ontic.Ontology.Fact, value: statement, predicate: "agreement")
    assert decision.review == :confirmed
    assert %{empty?: false} = OnticWeb.ProjectLive.Truth.load(project, nil, false, %{})

    view |> element("#fact-toast-undo") |> render_click()
    reloaded = Ontic.Repo.get(Ontic.Ontology.Fact, decision.id)
    assert reloaded == nil or reloaded.retired_at != nil
  end
end
