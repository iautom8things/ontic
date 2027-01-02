defmodule Ontic.Fleet.Copies.RecordsTest do
  # The records of threads, sessions, holds and artifacts that a temporary machine gives to the
  # one that keeps its copies.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_records"

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, Instances, Ledger, Ontology, Projects, Repo, TestEnv, Threads}
  alias Ontic.Artifacts.Membership
  alias Ontic.Fleet.Copies.Receipts
  alias Ontic.Context.Checkpoint
  alias Ontic.Holds.{Delivery, DraftRevision, Hold}
  alias Ontic.Swarms.{Member, Post, Swarm}
  alias Ontic.Workers.Worker

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    TestEnv.put(Instances.Config, domains: [:work, :personal], lifetime: :temporary)
    u = System.unique_integer([:positive])

    [work, home] =
      for domain <- [:work, :personal] do
        {:ok, project} =
          Projects.create(:owner, %{name: "Birch #{domain} #{u}", domain: domain})

        project
      end

    {:ok, work: work, home: home, agent: Agents.get("triage-pm")}
  end

  defp thread!(project, title) do
    {:ok, thread} = Threads.create(project, %{title: title, harness: "claude"}, by: :owner)
    thread
  end

  # What waits for annex of `kind`, by key: the row and its body.
  defp waiting(kind, domain) do
    for row <- Receipts.waiting("annex", [domain], [kind]), into: %{} do
      {row.key, {row, Jason.decode!(row.body)}}
    end
  end

  defp confirm!({row, _body}) do
    receipt = Map.take(row, [:kind, :key, :version, :sha256])
    assert Receipts.confirm("annex", [:work, :personal], [receipt]) == 1
  end

  defp write!(fun) do
    {:ok, {_change, row}} =
      Ledger.transact({:system, :test}, "A hold", fn _change -> {:ok, fun.()} end)

    row
  end

  defp change!(row, attrs),
    do: write!(fn -> row |> Ecto.Changeset.change(attrs) |> Repo.update!() end)

  test "a thread goes with its title, project and pin, and again when one of them changes", ctx do
    thread = thread!(ctx.work, "Order the paint")
    {:ok, _pinned} = Threads.pin(thread)
    assert {_row, body} = one = waiting("thread", :work)[thread.id]
    assert %{"title" => "Order the paint", "pinned_at" => "2" <> _, "harness" => "claude"} = body
    assert body["project"]["slug"] == ctx.work.slug
    assert is_binary(body["agent"]["slug"])
    refute is_map_key(waiting("thread", :personal), thread.id)

    confirm!(one)
    refute is_map_key(waiting("thread", :work), thread.id)
    {:ok, _renamed} = Threads.update(Threads.get(thread.id), %{title: "Order more paint"})
    assert {_row, %{"title" => "Order more paint"}} = waiting("thread", :work)[thread.id]
  end

  test "a thread is personal when one of its sessions was, and then goes again", ctx do
    thread = thread!(ctx.work, "Count the lists")
    confirm!(waiting("thread", :work)[thread.id])
    session!(ctx.agent, %{domain: :personal, thread_id: thread.id, turn: 0})
    refute is_map_key(waiting("thread", :work), thread.id)
    assert is_map_key(waiting("thread", :personal), thread.id)
  end

  test "a thread that nothing gives a domain is personal where the machine has both" do
    attrs = %{title: "Order the paint", harness: "claude"}
    {:ok, thread} = Threads.create_standalone(attrs, by: :owner)
    unsaid = [domain: nil, profile: "nobody-marked-this", project_id: nil]
    personal? = fn -> is_map_key(waiting("thread", :personal), thread.id) end
    work? = fn -> is_map_key(waiting("thread", :work), thread.id) end

    set = fn changes ->
      Repo.update_all(from(t in Threads.Thread, where: t.id == ^thread.id), set: changes)
    end

    set.(unsaid)
    assert personal?.() and not work?.()
    set.(domain: :work)
    assert work?.() and not personal?.()
    TestEnv.put(Instances.Config, domains: [:work], lifetime: :temporary)
    set.(unsaid)
    assert work?.()
  end

  test "a session says which conversation is its own, and nothing that was said", ctx do
    thread = thread!(ctx.work, "Order the paint")

    attrs = %{
      domain: :work,
      thread_id: thread.id,
      turn: 0,
      harness: :claude,
      harness_session_id: "c0ffee",
      council_answer_text: "The crane is stuck.",
      stderr_tail: "The crane broke."
    }

    session = session!(ctx.agent, attrs)
    assert {row, body} = waiting("session", :work)[session.id]
    assert %{"harness_session_id" => "c0ffee", "harness" => "claude"} = body
    assert body["thread_id"] == thread.id
    refute row.body =~ "crane"

    # A work login in a personal project.
    at_home = session!(ctx.agent, %{domain: :work, project_id: ctx.home.id, turn: 0})
    refute is_map_key(waiting("session", :work), at_home.id)
    assert is_map_key(waiting("session", :personal), at_home.id)
  end

  test "a hold goes once it is decided, with what was asked and the answer", ctx do
    session = session!(ctx.agent, %{domain: :work, turn: 0})

    hold =
      write!(fn ->
        Repo.insert!(%Hold{
          n: System.unique_integer([:positive]),
          ref: "h-#{System.unique_integer([:positive])}",
          kind: :decision_ask,
          agent_id: ctx.agent.id,
          session_id: session.id,
          payload: %{"question" => "Blue or green?"},
          status: :pending
        })
      end)

    refute is_map_key(waiting("hold", :work), hold.id)
    change!(hold, %{status: :approved, result: "Blue"})
    assert {_row, body} = waiting("hold", :work)[hold.id]
    assert %{"payload" => %{"question" => "Blue or green?"}, "result" => "Blue"} = body

    # Of a proposed command's environment only the names go.
    Hold |> Repo.get!(hold.id) |> change!(%{payload: %{"environment" => "CI=1\nCOLOR=teal"}})
    assert {_row, body} = waiting("hold", :work)[hold.id]
    assert body["payload"] == %{"environment" => "CI\nCOLOR"}

    for change <- [%{kind: :cross_domain}, %{kind: :ask, session_id: nil}] do
      Hold |> Repo.get!(hold.id) |> change!(change)
      refute is_map_key(waiting("hold", :work), hold.id)
      assert is_map_key(waiting("hold", :personal), hold.id)
    end

    # Where there is one domain, nothing is left out for want of a name.
    TestEnv.put(Instances.Config, domains: [:work], lifetime: :temporary)
    assert is_map_key(waiting("hold", :work), hold.id)
  end

  @tag spec: "ontic.platform.copy_more_records"
  test "a draft goes with each text it had and the receipt of who delivered it", ctx do
    hold =
      write!(fn ->
        Repo.insert!(%Hold{
          n: System.unique_integer([:positive]),
          ref: "h-#{System.unique_integer([:positive])}",
          kind: :draft,
          backend: "mcpd",
          agent_id: ctx.agent.id,
          project_id: ctx.work.id,
          payload: %{"text" => "Green"},
          status: :sent
        })
      end)

    assert {_row, %{"versions" => [], "sent" => nil}} = one = waiting("hold", :work)[hold.id]
    confirm!(one)

    write!(fn ->
      Repo.insert!(%DraftRevision{
        hold_id: hold.id,
        n: 0,
        by: :agent,
        fields: %{"text" => "Blue"}
      })
    end)

    assert {_row, %{"versions" => [version]}} = two = waiting("hold", :work)[hold.id]
    assert %{"n" => 0, "by" => "agent", "fields" => %{"text" => "Blue"}} = version
    confirm!(two)
    write!(fn -> Repo.insert!(%Delivery{hold_id: hold.id, receipt: "taken"}) end)
    assert {_row, %{"sent" => %{"receipt" => "taken"}}} = waiting("hold", :work)[hold.id]
  end

  @tag spec: "ontic.platform.copy_more_records"
  test "the summary of a session goes, and is personal as its session is", ctx do
    session = session!(ctx.agent, %{domain: :work, turn: 0})
    {:ok, one} = Checkpoint.record(session, trigger: :ended, summary: "Blue it is.")
    assert {_row, %{"summary" => "Blue it is."}} = waiting("checkpoint", :work)[one.id]

    at_home = session!(ctx.agent, %{domain: :personal, turn: 0})
    {:ok, other} = Checkpoint.record(at_home, trigger: :ended, summary: "Green.", domain: :work)
    refute is_map_key(waiting("checkpoint", :work), other.id)
    assert is_map_key(waiting("checkpoint", :personal), other.id)
  end

  @tag spec: "ontic.platform.copy_more_records"
  test "a worker goes with its ticket and pull request, without the log of its setup", ctx do
    attrs = %{
      ticket_ref: "birch-#{System.unique_integer([:positive])}",
      title: "Paint it",
      repo: "northwind/birch",
      harness: :claude,
      permission: :ask,
      status: :started,
      pr_number: 12,
      setup_log: "crane",
      project_id: ctx.work.id
    }

    worker = write!(fn -> Repo.insert!(struct!(Worker, attrs)) end)
    assert {row, %{"pr_number" => 12} = body} = waiting("worker", :work)[worker.id]
    assert body["ticket_ref"] == worker.ticket_ref
    assert body["project"]["slug"] == ctx.work.slug
    refute row.body =~ "crane"
  end

  @tag spec: "ontic.platform.copy_more_records"
  test "a swarm goes with its members, and each post by itself" do
    swarm = Repo.insert!(%Swarm{goal: "Ship the importer", domain: :personal})
    assert {_row, %{"members" => []}} = one = waiting("swarm", :personal)[swarm.id]
    confirm!(one)

    member =
      Repo.insert!(%Member{
        swarm_id: swarm.id,
        handle: "author",
        role: :author,
        target_type: :worker
      })

    assert {_row, %{"goal" => "Ship the importer", "members" => [%{"handle" => "author"}]}} =
             waiting("swarm", :personal)[swarm.id]

    post =
      Repo.insert!(%Post{
        swarm_id: swarm.id,
        n: 1,
        by: :member,
        member_id: member.id,
        text: "Done."
      })

    assert {_row, %{"text" => "Done.", "n" => 1}} = waiting("swarm_post", :personal)[post.id]
    refute is_map_key(waiting("swarm_post", :work), post.id)
  end

  @tag spec: "ontic.platform.copy_more_records"
  test "a fact of no project goes with what it is about and its source, and again when it ends",
       ctx do
    fact! = fn name, domain, attrs ->
      {:ok, node} = Ontology.create_node(:owner, %{kind: :decision, name: name, domain: domain})
      said = %{subject_id: node.id, predicate: "status", value: "green"}
      {:ok, %{fact: fact}} = Ontology.assert(:owner, Map.merge(said, attrs))
      fact
    end

    url = "https://example.com/fence"
    source = %{kind: :manual, locator: %{"url" => url}, url: url, excerpt: "Green it is."}
    fence = fact!.("Fence", :work, %{sources: [source]})
    door = fact!.("Door", :personal, %{})
    gate = fact!.("Gate", :work, %{project_id: ctx.work.id})

    assert {_row, body} = one = waiting("fact", :work)[fence.id]
    assert %{"value" => "green", "ref" => ref, "subject" => %{"name" => "Fence"}} = body
    assert ref == fence.ref

    assert [%{"url" => "https://example.com/fence", "excerpt" => "Green it is."}] =
             body["sources"]

    refute is_map_key(waiting("fact", :work), door.id)
    assert is_map_key(waiting("fact", :personal), door.id)
    refute is_map_key(waiting("fact", :work), gate.id)

    confirm!(one)
    refute is_map_key(waiting("fact", :work), fence.id)
    {:ok, _} = Ontology.retract(:owner, fence.id, "It is blue.")
    assert {_row, %{"end_reason" => "retracted"}} = waiting("fact", :work)[fence.id]
  end

  @tag spec: "ontic.platform.copy_more_records"
  test "who made an artifact is in the artifact's own record, not in a fact", ctx do
    {:ok, page} = Ontology.create_node(:owner, %{kind: :artifact, name: "Plan", domain: :work})
    {:ok, maker} = Ontology.create_node(:owner, %{kind: :agent, name: "Painter", domain: :work})
    made = %{subject_id: page.id, predicate: "made_by", object_id: maker.id}
    {:ok, %{fact: fact}} = Ontology.assert(:owner, made)
    refute is_map_key(waiting("fact", :work), fact.id)
    assert ctx.agent
  end

  test "an artifact goes with its name and the sessions that made it", ctx do
    session = session!(ctx.agent, %{domain: :work, turn: 0})

    {:ok, node} =
      Ontology.create_node({:system, :fixture}, %{
        kind: "artifact",
        name: "Paint plan",
        props: %{"url" => "https://example.com/plan"},
        domain: :work
      })

    assert {_row, %{"name" => "Paint plan", "made" => []}} =
             one = waiting("artifact_record", :work)[node.id]

    confirm!(one)
    Membership.record(node, session, 3)
    assert {_row, body} = waiting("artifact_record", :work)[node.id]
    assert body["made"] == [%{"session_id" => session.id, "turn" => 3}]
    assert body["props"]["url"] == "https://example.com/plan"
  end
end
