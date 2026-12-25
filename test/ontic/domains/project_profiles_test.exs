defmodule Ontic.Domains.ProjectProfilesTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :domains
  alias Ontic.{Agents, Domains, Ontology, Projects, ToolsHelpers}
  alias Ontic.Tools.{Context, Conversations, Status}

  @tag spec: "ontic.domains.req.allowed"
  test "only an owner can grant and revoke access, even through stale project structs" do
    %{project: project, agent: agent} = env_pm!()
    profile = {:codex, "work"}
    actor = {:agent, agent.id, Ecto.UUID.generate(), 1}
    refute project.allow_work_profiles
    refute Domains.allowed?(project, profile)
    assert {:error, _} = Projects.update(actor, project, %{"allow_work_profiles" => true})
    assert {:error, _} = Projects.update({:system, :house}, project, %{allow_work_profiles: true})
    assert {:ok, shared} = Projects.update(:owner, project, %{allow_work_profiles: true})
    assert shared.domain == :personal
    assert Domains.allowed?(project, profile)
    assert Domains.snapshot_allowed?(Domains.snapshot(project), profile)
    assert {:error, _} = Projects.update(actor, shared, %{allow_work_profiles: false})
    assert {:ok, _} = Projects.update(:owner, shared, %{allow_work_profiles: false})
    refute Domains.allowed?(shared, profile)
    assert Domains.snapshot_refusal(Domains.snapshot(shared), profile) == Domains.rule()
    {:ok, work} = Projects.create(:owner, %{name: "Office", domain: :work})

    assert {:ok, %{allow_work_profiles: false}} =
             Projects.update(:owner, work, %{allow_work_profiles: true})
  end

  @tag skip: awaits(:search)
  @tag spec: "ontic.domains.req.scoped_reads"
  test "two shared projects never share a work session's personal reads" do
    %{project: own, agent: agent} = env_pm!()
    {:ok, own} = Projects.update(:owner, own, %{allow_work_profiles: true})

    {:ok, other} =
      Projects.create(:owner, %{
        name: "Private books",
        domain: :personal,
        allow_work_profiles: true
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
             Conversations.call("conversations.read", %{"session" => personal.id}, ctx)

    assert denial =~ "personal domain"

    assert {:error, missing} =
             Conversations.call("conversations.read", %{"session" => caller.id}, ctx)

    assert missing =~ "no transcript pointer"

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
    {:ok, _} = Projects.update(:owner, own, %{allow_work_profiles: false})
    assert Context.read_scope(Context.for_session(caller)) == {:agent, :work}
  end

  defp shared_session do
    %{project: project, agent: agent} = env_pm!()
    {:ok, shared} = Projects.update(:owner, project, %{allow_work_profiles: true})
    caller = ToolsHelpers.session!(agent, profile: "work", domain: :work)
    {shared, Context.for_session(caller)}
  end

  @tag spec: "ontic.domains.req.scoped_reads"
  test "revocation stops archive, source and account reads even with a cached context" do
    {shared, ctx} = shared_session()
    assert {:ok, %{accounts: []}} = Ontic.Tools.Ontology.call("ontology.accounts", %{}, ctx)
    {:ok, _} = Projects.update(:owner, shared, %{allow_work_profiles: false})

    for caller <- [ctx, Context.for_session(ctx.session)],
        {mod, tool, attrs} <- [
          {Ontic.Tools.Archive, "archive.search", %{"q" => "private"}},
          {Ontic.Tools.Archive, "archive.read_chunk", %{"chunk" => 1}},
          {Ontic.Tools.Sources, "sources.search", %{"q" => "private"}},
          {Ontic.Tools.Sources, "sources.refresh", %{}},
          {Ontic.Tools.Sources, "sources.propose_list", %{"sources" => []}},
          {Ontic.Tools.Ontology, "ontology.accounts", %{}}
        ] do
      assert {:error, "This session cannot access that project."} = mod.call(tool, attrs, caller)
    end
  end
end
