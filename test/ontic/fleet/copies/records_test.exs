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
  alias Ontic.Holds.Hold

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

  test "a thread that nothing gives a domain is personal where the machine has both", ctx do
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

    for change <- [%{kind: :cross_domain}, %{kind: :ask, session_id: nil}] do
      Hold |> Repo.get!(hold.id) |> change!(change)
      refute is_map_key(waiting("hold", :work), hold.id)
      assert is_map_key(waiting("hold", :personal), hold.id)
    end

    # Where there is one domain, nothing is left out for want of a name.
    TestEnv.put(Instances.Config, domains: [:work], lifetime: :temporary)
    assert is_map_key(waiting("hold", :work), hold.id)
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
