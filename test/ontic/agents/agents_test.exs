defmodule Ontic.Agents.AgentsTest do
  # Agent definitions: field values, append-only versions, the stale-save
  # refusal, restore as a new version, and an agent actor's save that acts
  # and reports with Restore.
  use Ontic.DataCase, async: true

  @moduletag :agents

  import Ontic.Repo.Dialect, only: [query_error: 0, stored_id: 1]

  alias Ontic.{Agents, Ledger, Ontology, Pending}
  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Holds.Hold

  setup do
    Ontology.Seeds.run!()
    :ok
  end

  @scout %{
    slug: "scout-agents",
    name: "Scout",
    kind: :chat,
    harness: :claude,
    model: "opus",
    profile: "personal",
    permission: :ask
  }

  @tag spec: "ontic.web.threads.req.one_socket"
  @tag spec: "ontic.web.threads.req.entity_links"
  test "the chat and its message link open for a 16-byte slug" do
    alias OnticWeb.Entities
    alias OnticWeb.ThreadLive.Thread

    slug = "scout-1234567890"
    assert byte_size(slug) == 16
    assert {:ok, %{agent: agent}} = Agents.create(:owner, %{@scout | slug: slug})
    assert Thread.load(slug).key == {:chat, agent.id}
    assert Thread.load(agent.id).key == {:chat, agent.id}
    assert {:ok, {:agent, id}} = Ontic.ThreadGroups.resolve(slug)
    assert id == agent.id

    links = Entities.resolve(Entities.none(), [{:chat, slug}])
    assert Entities.lookup(links, :chat, slug).href == "/chat/#{slug}"
  end

  @tag spec: "ontic.agents.runs_on_domain_rule"
  test "a local read the login lacks is left out, and a grant never keeps an agent off a login" do
    mount = %{
      transport: {:stdio, "/opt/bin/driver", []},
      reads: %{"inspect" => %{}, "list" => %{}}
    }

    Ontic.TestEnv.put(Ontic.Mcp.Mounts, %{{:personal, "driver"} => mount})
    pm = fresh_pm!()
    tools = ["local.driver_inspect", "local.driver_list"]
    attrs = Map.merge(@scout, %{project_id: pm.project_id, tools: tools, profile: "work"})
    new = %{attrs | slug: "scout-work", tools: ["recall" | tools]}
    assert {:ok, %{version: %{tools: ["recall"]}}} = Agents.create(:owner, new)

    assert {:ok, %{version: %{tools: ["recall"]}}} =
             Agents.update(:owner, pm, %{tools: ["recall" | tools]}, 1)

    assert {:ok, %{agent: agent}} = Agents.create(:owner, %{attrs | profile: "personal"})
    assert {:ok, _} = Agents.update(:owner, agent, %{profile: "work"}, 1)
    Ontic.TestEnv.put(Ontic.Mcp.Mounts, %{})
    assert {:ok, _} = Agents.update(:owner, agent, %{tools: tl(tools)}, 2)
    assert {:ok, _} = Agents.update(:owner, agent, %{tools: []}, 3)
  end

  defp count(table), do: Repo.one!(from(r in table, select: count()))
  defp chief, do: {:agent, Agents.get("chief-of-staff").id, Ecto.UUID.generate(), 4}

  defp fresh_pm! do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Agents #{u}", slug: "ag-#{u}", domain: :work})

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "ag-pm-#{u}",
        name: "Triage PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :run_free
      })

    pm
  end

  @tag spec: "ontic.agents.definition_fields"
  test "an unknown kind, permission or harness is a changeset error and writes nothing" do
    changes = count("changes")
    versions = count("agent_versions")

    for bad <- [%{kind: "bot"}, %{permission: "always"}, %{harness: "gemini"}] do
      assert {:error, %Ecto.Changeset{valid?: false} = changeset} =
               Agents.create(:owner, Map.merge(@scout, bad))

      assert [{_field, {"is invalid", _}}] = changeset.errors
    end

    changeset = Agent.changeset(%Agent{}, %{slug: "Scout Bot", name: "Scout", kind: :chat})
    refute changeset.valid?
    assert {:error, %Ecto.Changeset{}} = Agents.create(:owner, %{@scout | slug: "Scout Bot"})

    assert Agents.get("scout-agents") == nil
    assert count("agent_versions") == versions
    assert count("changes") == changes
  end

  @tag spec: "ontic.agents.versions_append_only"
  test "a save appends a version under its change and leaves the older ones as they were" do
    pm = fresh_pm!()
    {:ok, _} = Agents.update(:owner, pm, %{model: "sonnet"}, 1)
    {:ok, _} = Agents.update(:owner, pm, %{skills: ["implement"]}, 2)
    before = Agents.versions(pm)
    assert [3, 2, 1] = Enum.map(before, & &1.n)
    assert List.last(before).model == "opus"

    {:ok, %{agent: agent, version: v4}} =
      Agents.update(:owner, pm, %{instructions: "Cite facts."}, 3)

    assert %Agent{version: 4} = agent
    assert %Version{n: 4, instructions: "Cite facts."} = v4
    assert Repo.get!(Ledger.Change, v4.change_id).reason =~ "instructions"
    assert tl(Agents.versions(pm)) == before

    [v3, v2, v1] = before

    assert_raise query_error(), ~r/agent_versions is append-only/, fn ->
      Ledger.transact(:owner, "rewrite", fn _ ->
        {:ok,
         Repo.query!("UPDATE agent_versions SET model = 'haiku' WHERE id = $1", [
           stored_id(v1.id)
         ])}
      end)
    end

    assert_raise query_error(), ~r/agent_versions is append-only/, fn ->
      Repo.query!("DELETE FROM agent_versions WHERE id = $1", [stored_id(v2.id)], write: true)
    end

    assert Enum.map(tl(Agents.versions(pm)), &Version.definition/1) ==
             Enum.map([v3, v2, v1], &Version.definition/1)
  end

  @tag spec: "ontic.agents.stale_save_refused"
  test "a save from a stale version writes nothing and returns the current number" do
    pm = fresh_pm!()
    {:ok, %{version: %{n: 2}}} = Agents.update(chief(), pm, %{model: "sonnet"}, 1)
    changes = count("changes")

    assert {:error, {:stale, 2}} = Agents.update(:owner, pm, %{instructions: "mine"}, 1)
    assert {:error, {:stale, 2}} = Agents.restore_version(:owner, pm, 1, 1)
    assert count("changes") == changes
    assert Agents.get(pm.slug).version == 2

    assert {:ok, %{version: %{n: 3, model: "haiku"}}} =
             Agents.update(:owner, pm, %{model: "haiku"}, 2)
  end

  @tag spec: "ontic.agents.restore_copies_old_version"
  test "restoring v1 on an agent at v3 writes v4 equal to v1, and a second stale restore is refused" do
    {:ok, %{agent: scout}} = Agents.create(:owner, @scout)
    {:ok, _} = Agents.update(:owner, scout, %{model: "sonnet"}, 1)
    {:ok, _} = Agents.update(:owner, scout, %{permission: :run_free}, 2)
    [v3, v2, v1] = Agents.versions(scout)

    assert {:ok, %{version: v4}} = Agents.restore_version(:owner, scout, 1, 3)
    assert %Version{n: 4, model: "opus", permission: :ask} = v4
    assert Version.definition(v4) == Version.definition(v1)
    assert {:error, {:stale, 4}} = Agents.restore_version(:owner, scout, 2, 3)
    assert Agents.versions(scout) == [v4, v3, v2, v1]
  end

  describe "agent_actor_holds" do
    @tag spec: "ontic.agents.agent_actor_holds"
    test "the chief's permission change writes v3 at once, and Restore on its item writes v4" do
      pm = fresh_pm!()
      {:ok, _} = Agents.update(:owner, pm, %{model: "sonnet"}, 1)

      assert {:ok, %{version: %{n: 3, permission: :ask}, item: item}} =
               Agents.update(chief(), pm, %{permission: :ask}, 2)

      assert Repo.all(Hold) == []
      assert %{kind: :agent_changed, offers: ["restore"]} = item
      assert item.refs["agent_id"] == pm.id
      assert item.refs["fields"] == ["permission"]
      assert item.summary =~ "Triage PM"
      assert item.summary =~ "permission"

      assert {:ok, %{version: %{n: 4, permission: :run_free}}} = Pending.restore(:owner, item.id)
      assert Pending.get(item.id).status == :settled
    end
  end
end
