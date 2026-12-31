defmodule OnticWeb.LinkedProjectTruthTest do
  # The map, the changes and an earlier day on Decisions of a project that only annex has, and one
  # fact of it. Annex answers with what this machine says of a project of its own.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_truth"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Ontology, Projects}
  alias OnticWeb.{LinkedMemory, LinkedTruth}

  @page "/instances/annex/projects/harbour"
  @at "/peer/v1/operator/projects/harbour/"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    {:ok, project} = Projects.create(:owner, %{name: "Harbour", domain: :work})

    {:ok, %{fact: gate}} =
      Ontology.capture_agreement(:owner, project, "Gate", "Opens at six", %{"message" => "m1"})

    {:ok, ana} =
      Ontology.create_node(:owner, %{kind: :person, name: "Ana Diaz", project_id: project.id})

    {:ok, %{fact: link}} =
      Ontology.assert(:owner, %{
        subject_id: ana.id,
        predicate: "works_on",
        object_id: project.node_id,
        project_id: project.id
      })

    {:ok, _} = Ontology.confirm(:owner, link.id)
    %{project: project, gate: gate, link: link}
  end

  # What this machine answers for its project, with other ids so that annex alone has the facts.
  defp said(project, "truth", params) do
    {:ok, json} = LinkedTruth.answer(project.slug, params, [:work])
    json |> Jason.encode!() |> Jason.decode!() |> elsewhere()
  end

  defp said(project, "list", params) do
    {:ok, json} = LinkedMemory.answer_list(params, [:work], project)
    json |> Jason.encode!() |> Jason.decode!() |> elsewhere()
  end

  defp said(project, "impact", params) do
    case LinkedTruth.answer_impact(project.slug, params["ref"], [:work]) do
      {:ok, json} -> json |> Jason.encode!() |> Jason.decode!()
      {:error, why} -> {422, %{"error" => why}}
    end
  end

  defp said(project, "decisions", params) do
    case LinkedTruth.add(project.slug, params, [:work]) do
      {:ok, json} -> elsewhere(json)
      {:error, why} -> {422, %{"error" => why}}
    end
  end

  defp said(_project, "memory", %{"id" => "f" <> id} = params) do
    case LinkedMemory.run(%{params | "id" => "0" <> id}, [:work]) do
      {:ok, %{change: change}} -> %{"change" => change}
      {:error, why} -> {422, %{"error" => why}}
    end
  end

  defp said(project, "fact", params) do
    case LinkedTruth.answer_fact(project.slug, params["ref"], [:work]) do
      {:ok, json} -> json |> Jason.encode!() |> Jason.decode!() |> elsewhere()
      {:error, why} -> {422, %{"error" => why}}
    end
  end

  # Another id, from which the test finds the fact again when a tap comes in.
  defp elsewhere(%{"id" => "0" <> id} = json), do: %{json | "id" => "f" <> id}

  defp elsewhere(%{"rows" => rows, "links" => links} = json) do
    %{json | "rows" => Enum.map(rows, &elsewhere/1), "links" => Enum.map(links, &elsewhere/1)}
  end

  defp elsewhere(%{"rows" => rows} = json), do: %{json | "rows" => Enum.map(rows, &elsewhere/1)}

  defp elsewhere(json), do: json

  defp annex!(answer, opts \\ []) do
    test = self()
    project = %{"slug" => "harbour", "name" => "Harbour", "domain" => "work", "lead" => nil}
    project = Map.merge(project, opts[:project] || %{})

    caps =
      opts[:caps] ||
        ~w(memory project_facts project_truth project_fact project_list project_impact)

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "leads" => [project],
        "capabilities" => Map.new(caps, &{&1, true})
      })

    FleetStub.online!("annex", snapshot, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      case conn.request_path do
        "/peer/v1/projects/harbour" ->
          Req.Test.json(conn, Map.merge(project, %{"workers" => [], "boards" => []}))

        @at <> "facts" ->
          Req.Test.json(conn, %{"rows" => [], "next" => nil})

        @at <> part when part in ~w(truth fact list impact) ->
          send(test, {:asked, part, conn.query_params})
          reply(conn, answer.(part, conn.query_params))

        "/peer/v1/operator/" <> path when path in ["memory", "projects/harbour/decisions"] ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          params = Jason.decode!(body)
          part = Path.basename(path)
          send(test, {:asked, part, params})
          reply(conn, answer.(part, params))

        _other ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "not found"})
      end
    end)
  end

  defp reply(conn, {status, body}),
    do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

  defp reply(conn, body), do: Req.Test.json(conn, body)

  defp settle(view), do: for(_read <- 1..4, do: render_async(view))

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    settle(view)
    view
  end

  # What the parts say, without where they lead.
  defp words(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.split()
  end

  test "the map, an earlier day and the changes read as on the project's own page", c do
    annex!(&said(c.project, &1, &2))
    day = Date.to_iso8601(Date.utc_today())
    before = Date.to_iso8601(Date.add(Date.utc_today(), -2))
    own = open!(c.conn, "/projects/#{c.project.slug}?tab=truth")
    view = open!(c.conn, @page)
    refute_received {:asked, "truth", _params}

    view |> element("#tab-truth") |> render_click()
    settle(view)
    assert words(view, "#one-hop-map") == words(own, "#one-hop-map")
    assert "Ana" in words(view, "#one-hop-map")
    # The list of today's decisions stands below, as before.
    assert has_element?(view, "#linked-facts")
    refute has_element?(view, "#truth-rows")

    for {page, base} <- [{own, "/projects/#{c.project.slug}"}, {view, @page}] do
      page
      |> form("#truth-date", truth: %{date: day})
      |> put_submitter("#truth-as-of")
      |> render_submit()

      settle(page)
      assert_patch(page) =~ base
    end

    assert words(view, "#truth-rows") == words(own, "#truth-rows")
    assert has_element?(view, "#truth-rows a[href*='date=#{day}&fact=#{c.gate.ref}']", "Gate")
    refute has_element?(view, "#linked-facts")

    changes = "?tab=truth&date=#{before}&view=changes"
    own = open!(c.conn, "/projects/#{c.project.slug}#{changes}")
    render_patch(view, @page <> changes)
    settle(view)
    assert_received {:asked, "truth", %{"date" => ^before, "view" => "changes"}}
    assert words(view, "#truth-rows") == words(own, "#truth-rows")
    assert has_element?(view, "#fact-row-#{c.gate.ref}", "Added")

    view |> element("#truth-now") |> render_click()
    settle(view)
    assert has_element?(view, "#linked-facts")
  end

  @tag spec: "ontic.web.project.req.linked_truth_lists"
  test "Truth Health counts as on the project's own page, and each count opens its facts", c do
    note = fn name ->
      {:ok, node} =
        Ontology.create_node(:owner, %{kind: :note, name: name, project_id: c.project.id})

      about = %{subject_id: node.id, predicate: "note", value: "high", project_id: c.project.id}
      {:ok, %{fact: fact}} = Ontology.assert(:owner, about)
      fact
    end

    for name <- ["Tide", "Crane"], do: note.(name)
    annex!(&said(c.project, &1, &2))
    own = open!(c.conn, "/projects/#{c.project.slug}?tab=truth")
    view = open!(c.conn, @page <> "?tab=truth")
    assert words(view, "#truth-health") == words(own, "#truth-health")

    view |> element("#truth-health a", "Review facts") |> render_click()
    settle(view)
    assert_patch(view, @page <> "?review=unreviewed")
    assert has_element?(view, "#linked-facts-h", "Unreviewed facts")
    assert has_element?(view, "#linked-memory-rows", "Tide")
    assert has_element?(view, "#linked-memory-rows", "Crane")
    refute has_element?(view, "#linked-memory-rows", "Gate")
    refute has_element?(view, "#project-threads")

    view |> element("#linked-facts-all") |> render_click()
    settle(view)
    assert has_element?(view, "#linked-facts-h", ~r/^\s*Facts\s*$/)
  end

  @tag spec: "ontic.web.project.req.linked_truth_lists"
  test "Needs attention and the history list what they list on the project's own page", c do
    {:ok, _} = Ontology.revise_agreement(:owner, Ontic.Repo.reload!(c.gate), "Opens at seven")

    decision = fn name, text, premises ->
      {:ok, node} =
        Ontology.create_node(:owner, %{kind: :decision, name: name, project_id: c.project.id})

      {:ok, %{fact: fact}} =
        Ontology.assert(:owner, %{
          subject_id: node.id,
          predicate: "note",
          value: text,
          project_id: c.project.id,
          derived_from: premises
        })

      fact
    end

    premise = decision.("Schedule", "Start Monday", [])
    decision.("Rollout", "Enable the lamps", [premise.ref])
    {:ok, _} = Ontology.retract(:owner, premise.id)

    annex!(&said(c.project, &1, &2))
    view = open!(c.conn, @page <> "?tab=truth")

    for {list, listed} <- [{"attention", ["Rollout"]}, {"history", ["Opens at six", "Schedule"]}] do
      own = open!(c.conn, "/projects/#{c.project.slug}?tab=truth&view=#{list}")
      view |> element("#decision-filter-#{list}") |> render_click()
      settle(view)
      assert_patch(view, @page <> "?tab=truth&view=#{list}")
      assert_received {:asked, "list", %{"list" => ^list}}

      for text <- listed do
        assert has_element?(own, "#truth-rows", text)
        assert has_element?(view, "#linked-memory-rows", text)
      end

      refute has_element?(view, "#linked-memory-rows", "Opens at seven")
    end

    # A search stays in the list.
    view |> element("#linked-facts-search") |> render_change(%{"q" => "monday"})
    settle(view)
    assert_received {:asked, "list", %{"list" => "history", "q" => "monday"}}
    refute has_element?(view, "#linked-memory-rows", "Opens at six")
  end

  test "a fact that only that machine has opens with its words, and closes where it was", c do
    annex!(&said(c.project, &1, &2))
    day = Date.to_iso8601(Date.utc_today())
    view = open!(c.conn, @page <> "?tab=truth&date=#{day}")
    view |> element("#fact-row-#{c.gate.ref}") |> render_click()
    settle(view)
    assert has_element?(view, "#fact-panel", "Opens at six")
    refute has_element?(view, "#fact-open-memory")
    view |> element("#fact-panel [aria-label=Close]") |> render_click()
    assert_patch(view, @page <> "?tab=truth&date=#{day}")
    refute has_element?(view, "#fact-panel")

    # One it does not show.
    render_patch(view, @page <> "?tab=timeline&fact=f-none")
    settle(view)
    assert has_element?(view, "#fact-gone", "annex does not show this fact here.")
  end

  @tag spec: "ontic.web.project.req.linked_decide"
  test "Confirm and Correct in the panel act there once, and typed text stays", c do
    {:ok, node} =
      Ontology.create_node(:owner, %{kind: :note, name: "Tide", project_id: c.project.id})

    about = %{subject_id: node.id, predicate: "note", value: "high", project_id: c.project.id}
    {:ok, %{fact: tide}} = Ontology.assert(:owner, about)
    deaf = :atomics.new(1, [])

    annex!(fn part, params ->
      if part == "memory" and :atomics.get(deaf, 1) == 1,
        do: {422, %{"error" => "Not now."}},
        else: said(c.project, part, params)
    end)

    view = open!(c.conn, @page <> "?tab=timeline&fact=#{tide.ref}")
    view |> element("#fact-confirm") |> render_click()
    settle(view)
    assert_received {:asked, "memory", %{"ask" => "confirm"}}
    assert has_element?(view, "#fact-said", "Confirmed on annex.")
    refute has_element?(view, "#fact-confirm")
    assert Ontic.Repo.reload!(tide).review == :confirmed

    :atomics.put(deaf, 1, 1)
    view |> element("#fact-correct") |> render_click()
    view |> form("#correct-form", correction: %{value: "low"}) |> render_submit()
    settle(view)
    assert has_element?(view, "#fact-said", "Not now.")
    assert has_element?(view, "#correct-value[value=low]")

    :atomics.put(deaf, 1, 0)
    view |> form("#correct-form", correction: %{value: "low"}) |> render_submit()
    settle(view)
    assert has_element?(view, "#fact-said", "Corrected on annex.")
    assert has_element?(view, "#fact-now", "low")
    refute has_element?(view, "#fact-actions")

    view |> element("#fact-undo") |> render_click()
    settle(view)
    assert has_element?(view, "#fact-said", "Undone on annex.")
    refute has_element?(view, "#fact-now")
    assert Ontic.Repo.reload!(tide).retired_at == nil
  end

  @tag spec: "ontic.web.project.req.linked_decide"
  test "Add decision saves there once, keeps what was typed when refused, and has Undo", c do
    annex!(&said(c.project, &1, &2))
    view = open!(c.conn, @page <> "?tab=truth")
    refute has_element?(view, "#linked-decisions-there")
    view |> element("#linked-add-decision") |> render_click()
    typed = %{title: "Lamps", text: "   "}
    view |> form("#linked-decision-form", decision: typed) |> render_submit()
    settle(view)
    assert has_element?(view, "#linked-decision-error", "Write what was decided.")
    assert has_element?(view, "#linked-decision-topic[value=Lamps]")

    typed = %{title: "Lamps", text: "Lit at dusk"}
    view |> form("#linked-decision-form", decision: typed) |> render_submit()
    settle(view)
    refute has_element?(view, "#linked-decision")
    assert has_element?(view, "#linked-memory-said", "Added on annex.")
    current = fn -> for(f <- Ontology.Resolver.agreements(c.project).current, do: f.value) end
    assert "Lit at dusk" in current.()

    view |> element("#linked-memory-undo") |> render_click()
    settle(view)
    refute "Lit at dusk" in current.()
  end

  @tag :capture_log
  @tag spec: "ontic.web.project.req.linked_decide"
  test "a save that breaks off may have been done, so it says where to look first", c do
    annex!(fn part, params ->
      answer = said(c.project, part, params)
      if part in ["decisions", "memory"], do: raise("cut off"), else: answer
    end)

    view = open!(c.conn, @page <> "?tab=truth")
    view |> element("#linked-add-decision") |> render_click()
    typed = %{title: "Lamps", text: "Lit at dusk"}
    view |> form("#linked-decision-form", decision: typed) |> render_submit()
    settle(view)
    assert has_element?(view, "#linked-decision-error", "Look at the list before you try again.")
    assert has_element?(view, "#linked-decision-topic[value=Lamps]")

    render_patch(view, @page <> "?tab=truth&fact=#{c.gate.ref}")
    settle(view)
    view |> element("#fact-retract") |> render_click()
    settle(view)
    assert has_element?(view, "#fact-said", "Look at the fact before you try again.")
  end

  @tag spec: "ontic.web.project.req.linked_decide"
  test "the check of a change reads as on the project's own page", c do
    {:ok, _} = Ontology.revise_agreement(:owner, Ontic.Repo.reload!(c.gate), "Opens at seven")
    annex!(&said(c.project, &1, &2))
    own = open!(c.conn, "/projects/#{c.project.slug}?tab=truth")
    view = open!(c.conn, @page <> "?tab=truth")

    for page <- [own, view] do
      page |> element("#decision-impact button", "Check impact of Gate") |> render_click()
      settle(page)
    end

    assert_received {:asked, "impact", _params}
    assert has_element?(view, "#decision-impact", "Will change")
    assert words(view, "#decision-impact") == words(own, "#decision-impact")
  end

  test "an Ontic that takes no decision from here says where they are", c do
    annex!(fn part, params -> c.project |> said(part, params) |> Map.delete("revisions") end)
    view = open!(c.conn, @page <> "?tab=truth")
    refute has_element?(view, "#linked-add-decision")
    refute has_element?(view, "#decision-impact")
    assert has_element?(view, "#linked-decisions-there", "are on annex")
  end

  test "a refusal clears the page, and silence does not", c do
    now = :atomics.new(1, [])

    annex!(fn part, params ->
      case :atomics.get(now, 1) do
        0 -> said(c.project, part, params)
        1 -> {500, %{"error" => "broken"}}
        2 -> {404, %{"error" => "no project harbour"}}
      end
    end)

    view = open!(c.conn, @page <> "?tab=truth&date=#{Date.utc_today()}")
    assert has_element?(view, "#fact-row-#{c.gate.ref}")

    :atomics.put(now, 1, 1)
    send(view.pid, :read_linked_project)
    settle(view)
    assert has_element?(view, "#fact-row-#{c.gate.ref}")
    assert has_element?(view, "#linked-truth-silent")

    :atomics.put(now, 1, 2)
    send(view.pid, :read_linked_project)
    settle(view)
    refute has_element?(view, "#fact-row-#{c.gate.ref}")
    refute render(view) =~ "Ana Diaz"
    assert has_element?(view, "#linked-truth-silent", "no project harbour")
  end

  test "an older Ontic is named once and not asked", c do
    annex!(&said(c.project, &1, &2), caps: ["project_facts"])
    view = open!(c.conn, @page <> "?tab=truth&view=attention")
    assert has_element?(view, "#linked-memory-away", "annex runs an older Ontic")
    view = open!(c.conn, @page <> "?tab=truth")
    assert has_element?(view, "#linked-truth-silent", "annex runs an older Ontic")
    assert has_element?(view, "#linked-facts")

    render_patch(view, @page <> "?tab=timeline&fact=f-1")
    settle(view)
    assert has_element?(view, "#fact-unread", "annex runs an older Ontic")
    refute_received {:asked, _part, _params}
  end

  test "one that cannot list the decisions either is named by that list alone", c do
    annex!(&said(c.project, &1, &2), caps: ["memory"])
    view = open!(c.conn, @page <> "?tab=truth")
    refute has_element?(view, "#linked-truth-silent")
    assert has_element?(view, "#linked-memory-away", "annex runs an older Ontic")
    refute_received {:asked, _part, _params}
  end

  test "a project that is only shared asks nothing of this", c do
    annex!(&said(c.project, &1, &2), project: %{"shared" => true})
    view = open!(c.conn, @page <> "?tab=truth&fact=#{c.gate.ref}")
    refute has_element?(view, "#linked-truth")
    refute has_element?(view, "#fact-panel")
    refute_received {:asked, _part, _params}
  end
end
