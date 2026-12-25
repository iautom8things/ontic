defmodule Ontic.Ontology.SourceCompatibilityTest do
  use Ontic.DataCase, async: true
  @moduletag :ontology

  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias Ontic.{Attention, Ledger, Ontology, Projects, Sources}
  alias Ontic.Backfill.Candidate
  alias Ontic.Ontology.{Conflict, Fact, Source}
  alias Ontic.Tools.Ontology, as: Tool
  alias OnticWeb.ProjectLive.Facts

  @future [
    git_commit: "Git commit",
    git_blob: "Git file",
    github_review: "GitHub review",
    github_pull_request: "GitHub pull request",
    truth_snapshot: "Truth snapshot"
  ]

  setup do
    {:ok, project} =
      Projects.create(:owner, %{
        name: "Reader #{System.unique_integer([:positive])}",
        domain: :work
      })

    ctx =
      Ontic.Agents.get("triage-pm") |> Ontic.ToolsHelpers.session!() |> Ontic.ToolsHelpers.ctx()

    %{project: project, ctx: ctx}
  end

  defp note(project, value, sources) do
    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        project_id: project.id,
        subject_id: project.node_id,
        predicate: "note",
        value: value,
        sources: sources
      })

    Repo.preload(fact, :subject)
  end

  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    # The rows change in the test's own file, past the check on kind, which then holds again.
    defp read_future_kinds! do
      {:ok, _} =
        Ledger.transact({:system, :fixture}, "future kinds", fn _ ->
          for {{kind, _label}, n} <- Enum.with_index(@future, 1) do
            Repo.query!("PRAGMA ignore_check_constraints = ON")

            Repo.query!("UPDATE sources SET kind = $1 WHERE locator ->> 'fixture' = $2", [
              Atom.to_string(kind),
              n
            ])

            Repo.query!("PRAGMA ignore_check_constraints = OFF")
          end

          {:ok, nil}
        end)
    end
  else
    # Project future enum values on reads only. The real table and its constraint stay intact.
    defp read_future_kinds! do
      Repo.query!("""
      CREATE TEMP VIEW sources AS
      SELECT (jsonb_populate_record(s, jsonb_build_object('kind',
        COALESCE((ARRAY['git_commit','git_blob','github_review','github_pull_request','truth_snapshot'])
          [(s.locator->>'fixture')::integer], s.kind)))).*
      FROM public.sources s
      """)

      Repo.query!("SET LOCAL search_path TO pg_temp, public")
    end
  end

  @tag spec: "ontic.ontology.req.source_read_compatibility"
  @tag spec: "ontic.web.project.req.source_names"
  @tag spec: "ontic.attention.conflict_object"
  @tag spec: "ontic.ontology.req.confirmed_fact_change_needs_evidence"
  test "future rows load across the graph, project, conflict card and MCP without granting replacement",
       %{project: p, ctx: ctx} do
    protected = note(p, "Original", [])
    {:ok, _} = Ontology.confirm(:owner, protected.id)
    protected = Repo.reload!(protected) |> Repo.preload(:subject)

    fixtures =
      for {{kind, label}, n} <- Enum.with_index(@future, 1) do
        locator = %{"project" => p.id, "fixture" => n}

        fact =
          note(p, "Note #{n}", [%{kind: :artifact, locator: locator, excerpt: "Original line"}])

        {kind, label, fact}
      end

    read_future_kinds!()
    rows = Facts.sources_page(p, nil)

    for {kind, label, fact} <- fixtures do
      wire = Atom.to_string(kind)
      assert %Candidate{source_kind: ^kind} = Repo.load(Candidate, %{source_kind: wire})

      assert {:ok, %{sources: [%{source: %Source{kind: ^kind} = source}]}} =
               Ontology.explain(fact.ref, as: :owner)

      assert Enum.any?(rows, &(&1.source.id == source.id and &1.count == 1))
      assert Facts.source_label(source) == label
      assert Facts.source_label(%{source | title: "Named evidence"}) == "Named evidence"
      assert Facts.dated_label(source) =~ label
      noun = if kind == :truth_snapshot, do: "truth snapshot", else: label
      assert String.starts_with?(Facts.sentence_label(source), "from a #{noun}, ")

      html =
        render_component(&OnticWeb.ProjectComponents.source_row/1,
          source: source,
          label: "Evidence",
          href: "/",
          count: 1
        )

      assert html |> LazyHTML.from_fragment() |> LazyHTML.text() =~ label

      conflict = %Conflict{
        id: Ecto.UUID.generate(),
        status: :open,
        fact_a_id: fact.id,
        fact_b_id: protected.id
      }

      assert %{sides: [%{source: ^label}, _]} =
               Attention.conflict(conflict, {fact, protected, %{}})

      assert {:ok, %{sources: [%{kind: ^kind, excerpt: "Original line"}]}} =
               Tool.call("ontology.explain", %{"ref" => fact.ref}, ctx)

      assert {:error, message} = Sources.read(%{"source" => source.id}, scope: ctx.scope)
      assert message =~ wire
      refute Ontology.evidence_ok?(ctx.actor, [protected], %{source_id: source.id})
    end
  end

  @tag spec: "ontic.ontology.req.source_read_compatibility"
  test "the release cannot write future kinds, even through the core API", %{project: p, ctx: ctx} do
    for kind <- Keyword.keys(@future) ++ [:unknown_source] do
      wire = Atom.to_string(kind)
      locator = %{"id" => "external"}

      for input <- [kind, wire] do
        assert {:error, :unsupported_source_kind} =
                 Ontology.assert(:owner, %{
                   subject_id: p.node_id,
                   predicate: "note",
                   value: "Refused",
                   sources: [%{kind: input, locator: locator}]
                 })
      end

      assert {:error, message} =
               Tool.call(
                 "ontology.assert",
                 %{
                   "subject_id" => p.node_id,
                   "predicate" => "note",
                   "value" => "Refused",
                   "sources" => [%{"kind" => wire, "locator" => locator}]
                 },
                 ctx
               )

      assert message =~ "kind must be one of"
      refute message =~ wire
    end

    refute Repo.get_by(Fact, subject_id: p.node_id, predicate: "note")

    for {schema, field} <- [{Source, :kind}, {Candidate, :source_kind}] do
      assert :error = Ecto.Type.load(schema.__schema__(:type, field), "unknown_source")
    end
  end
end
