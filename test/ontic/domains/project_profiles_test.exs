defmodule Ontic.Domains.ProjectProfilesTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :domains
  alias Ontic.{Agents, Ontology, Projects, ToolsHelpers}
  alias Ontic.Tools.{Context, Conversations, Status}

  @tag spec: "ontic.domains.req.scoped_reads"
  test "a session on a work login reads its own personal project and no other" do
    %{project: own, agent: agent} = env_pm!()

    {:ok, other} =
      Projects.create(:owner, %{
        name: "Private books",
        domain: :personal
      })

    {:ok, %{agent: other_lead}} =
      Agents.create(:owner, %{
        slug: "books-pm",
        name: "Books PM",
        kind: :chat,
        project_id: other.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    {:ok, own} = Projects.update(:owner, own, %{lead_agent_id: agent.id})
    {:ok, other} = Projects.update(:owner, other, %{lead_agent_id: other_lead.id})

    {:ok, visible} =
      Ontic.Threads.create(own, %{title: "Shared chat", profile: "work"}, by: :owner)

    {:ok, hidden} = Ontic.Threads.create(other, %{title: "Hidden chat"}, by: :owner)

    {:ok, global} =
      Ontology.create_node(:owner, %{name: "Global private", kind: :person, domain: :personal})

    for {node, project, value} <- [
          {own.node_id, own.id, "CANARY-own"},
          {other.node_id, other.id, "CANARY-other"},
          {global.id, nil, "CANARY-global"}
        ] do
      {:ok, _} =
        Ontology.assert(:owner, %{
          subject_id: node,
          predicate: "note",
          project_id: project,
          value: value
        })
    end

    {:ok, %{fact: link}} =
      Ontology.assert(:owner, %{
        subject_id: own.node_id,
        predicate: "relates_to",
        object_id: other.node_id,
        project_id: own.id
      })

    caller = ToolsHelpers.session!(agent, profile: "work", domain: :work)

    private =
      ToolsHelpers.session!(agent,
        profile: "work",
        domain: :work,
        project_id: other.id,
        kind: :worker,
        ticket_ref: "private-42"
      )

    personal = ToolsHelpers.session!(agent, kind: :worker, ticket_ref: "own-personal")
    ctx = Context.for_session(caller)

    assert {:error, denial} =
             Conversations.call("conversations.read", %{"session" => private.id}, ctx)

    assert denial =~ "personal domain"

    # Its own project's sessions pass the scope on any login. These have no transcript.
    for own_session <- [caller, personal] do
      assert {:error, missing} =
               Conversations.call("conversations.read", %{"session" => own_session.id}, ctx)

      assert missing =~ "no transcript pointer"
    end

    assert {:ok, %{threads: threads}} = Status.call("status.threads", %{"status" => "all"}, ctx)
    assert Enum.any?(threads, &(&1[:thread_id] == visible.id))
    refute Enum.any?(threads, &(&1[:thread_id] == hidden.id))
    refute inspect(threads, limit: :infinity) =~ hidden.title

    scope = Context.read_scope(ctx)
    assert ["CANARY-own"] == Enum.map(Ontology.search("CANARY", as: scope).facts, & &1.value)
    assert {:error, :not_found} = Ontology.get(link.ref, as: scope)
    assert Projects.get(own.id, as: scope)
    refute Projects.get(other.id, as: scope)
    assert Projects.get_by_slug("triage", as: scope)
    {lines, _} = Ontic.Context.claims(own, :work, DateTime.utc_now())
    assert inspect(lines) =~ "CANARY-own"
    refute inspect(lines) =~ "CANARY-other"

    for name <- ~w(status.sessions status.threads status.workers) do
      assert {:ok, rows} = Status.call(name, %{}, ctx)
      refute inspect(rows, limit: :infinity) =~ "private-42"
      refute inspect(rows, limit: :infinity) =~ private.id
    end

    assert {:error, reason} =
             Conversations.call("conversations.read", %{"session" => private.id}, ctx)

    assert reason =~ "personal domain"
  end
end
