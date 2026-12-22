Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Ontology.KineticTest do
  use Ontic.DataCase, async: true

  @moduletag :ontology
  @moduletag :capture_log

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, ctx: 1]
  import Ontic.WorkersHelpers, only: [insert_worker!: 1]

  alias Ontic.{Ontology, Projects, Tools, Workers}
  alias Ontic.Holds.{Draft, Hold}
  alias Ontic.Ontology.Node

  @slug "acme/cedar"
  setup do
    seeded = seed!()
    u = System.unique_integer([:positive])
    {:ok, project} = Projects.create(:owner, %{name: "Cedar #{u}", domain: :work})

    {:ok, repo} =
      Ontology.create_node(:owner, %{
        kind: :repo,
        name: "cedar-#{u}",
        props: %{"repo_key" => "Acme/Cedar"},
        project_id: project.id
      })

    {:ok, project} = Projects.update(:owner, project, %{repo_node_id: repo.id})
    %{seeded: seeded, project: project, repo: repo, u: u}
  end

  defp worker!(project, attrs) do
    insert_worker!(
      Map.merge(
        %{
          ticket_ref: "ont-k#{System.unique_integer([:positive])}",
          project_id: project && project.id,
          repo: "/tmp/cedar",
          status: :started,
          stage: :working
        },
        attrs
      )
    )
  end

  describe "a worker's pull request" do
    @tag spec: "ontic.ontology.req.kinetic_projection"
    @tag spec: "ontic.ontology.scn.kinetic_pr_once"
    test "tracking a PR creates no graph nodes", %{seeded: s, project: project, u: u} do
      worker = worker!(project, %{started_by_agent_id: s.pm.id})
      n = 4000 + rem(u, 1000)

      :ok =
        Workers.apply_moves(
          worker.ticket_ref,
          [{:stage, :pr_open}, {:pr, n}, {:pr_repo, @slug}],
          DateTime.utc_now()
        )

      refute Ontology.node_named("pull_request", "#{@slug}##{n}", domain: :work)
      refute Ontology.node_named("ticket", worker.ticket_ref, domain: :work)
    end
  end

  describe "a sent draft" do
    setup %{seeded: s} do
      %{session: session!(s.pm, %{turn: 2})}
    end

    defp draft!(session, attrs) do
      args =
        Map.merge(
          %{
            "kind" => "slack_reply",
            "to" => "C0CASETRIAGE",
            "thread_ts" => "1764838800.000100",
            "to_label" => "the #support-triage thread",
            "body" => "The poller is back to 15 minutes."
          },
          attrs
        )

      {:ok, %{hold: ref}} = Tools.call(ctx(session), "outbox.draft", args)
      Repo.get_by!(Hold, ref: ref)
    end

    defp sent!(hold), do: Draft.sent!(hold, %{via: :ontic, at: ~U[2026-12-10 09:00:00Z]})

    @tag spec: "ontic.ontology.req.kinetic_projection"
    @tag spec: "ontic.ontology.scn.kinetic_sent_draft"

    test "a sent draft creates no artifact", %{session: session} do
      hold = draft!(session, %{})
      before = Repo.aggregate(Node, :count)
      assert {:ok, _} = sent!(hold)
      assert :decided = sent!(hold)
      assert Repo.aggregate(Node, :count) == before
    end
  end
end
