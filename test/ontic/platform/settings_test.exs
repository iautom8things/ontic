defmodule Ontic.Platform.SettingsTest do
  use Ontic.DataCase, async: true
  @moduletag :ops

  alias Ontic.{Agents, Settings}
  alias Ontic.Settings.{Import, Resolve, Revision, Schema, SessionRef}

  @tag spec: "ontic.platform.versioned_settings"
  test "a limit saved on the page wins over the config file, which wins over the default" do
    alias Ontic.Runtime.Session.Core
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    assert Ontic.House.cap() == 50
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :home)

    for {key, read, default} <- [
          {:helper_cap, &Ontic.Helpers.cap/0, 20},
          {:helper_max, &Ontic.Helpers.max_helpers/0, 200},
          {:council_max, &Ontic.Helpers.council_max/0, 20},
          {:worker_cap, &Ontic.Workers.cap/0, 8},
          {:thread_open_cap, &Ontic.ThreadGroups.Open.cap/0, 25},
          {:watch_per_target_cap, fn -> Ontic.Watches.caps().per_target end, 100},
          {:watch_daily_cap, &Ontic.Watches.Governance.daily_cap/0, nil},
          {:house_daily_cap, &Ontic.House.cap/0, 500},
          {:session_idle_minutes, fn -> div(Core.defaults().idle_ms, 60_000) end, 60},
          {:session_hang_minutes, fn -> div(Core.defaults().hang_ms, 60_000) end, 20},
          {:outbox_max_queued, &Ontic.Fleet.Outbox.max_queued/0, 100}
        ] do
      assert read.() == default
      Ontic.TestEnv.put(key, 9)
      assert read.() == 9
      head = Settings.current(:workspace)
      version = if head, do: head.version, else: 0
      assert {:ok, _} = Settings.put(:owner, :workspace, Atom.to_string(key), 7, version)
      assert read.() == 7
    end

    Ontic.TestEnv.put(Ontic.Workers, cap: 3)
    assert Ontic.Workers.cap() == 7

    # The attachment limit is gone. A revision saved with one still reads.
    assert {:error, :invalid_settings} =
             Settings.put(:owner, :workspace, "max_attachment_mb", 16, 9)

    saved = %{"private" => %{"limits" => %{"max_attachment_mb" => 50, "worker_cap" => 7}}}
    assert %{"worker_cap" => 7} = decoded = Schema.decode(saved)
    refute Map.has_key?(decoded, "max_attachment_mb")
  end

  @tag spec: "ontic.platform.versioned_settings"
  test "the switches of the Safety page are on until they are saved, and lie where an older release carries them" do
    for {name, key} <- [
          ask_first: "ask_first_starts_free",
          new_links: "new_links_allowed",
          setup_pages: "setup_pages_here",
          linked_facts: "linked_facts_confirmed"
        ] do
      assert Ontic.Safety.Switches.on?(name)
      assert %{source: "default", value: true} = Resolve.explain()[key]
      refute Schema.valid?("workspace", key, "off")
      refute Schema.valid?("project", key, false)

      assert %{"private" => %{"limits" => %{^key => false}}} =
               saved = Schema.encode(%{key => false})

      assert Schema.decode(saved)[key] == false
    end
  end

  @tag spec: "ontic.platform.versioned_settings"
  test "how the owner set the machine up has no value until they picked, and is saved beside another" do
    assert %{source: "default", value: nil} = Resolve.explain()["safety_preset"]
    refute Schema.valid?("workspace", "safety_preset", "closed")
    refute Schema.valid?("project", "safety_preset", "open")

    picked = %{"safety_preset" => "by_hand", "permission" => "run_free"}
    assert :ok = Settings.put_now(:owner, picked)
    assert %{version: 1, values: %{"permission" => "run_free"}} = Settings.current(:workspace)
    assert Map.take(Resolve.export(), Map.keys(picked)) == picked

    assert %{"private" => %{"limits" => %{"safety_preset" => "by_hand"}}} = Schema.encode(picked)

    assert {:error, :invalid_settings} =
             Settings.put_now(:owner, %{picked | "permission" => "on"})

    assert Settings.current(:workspace).version == 1
  end

  @tag spec: "ontic.platform.versioned_settings"
  test "presets initialize once and restore appends history" do
    assert Resolve.export() == Schema.defaults()
    assert Resolve.export()["sandbox"]
    assert Resolve.export()["permission"] == "ask"
    assert {:error, :unknown_revision} = Settings.restore(:owner, :workspace, 0, 0)
    assert {:ok, {_, first}} = Import.initialize(:owner, :dual_domain)
    assert first.values["domains"] == ~w(personal work)
    assert {:error, {:stale, 1}} = Import.initialize(:owner, :solo_builder)
    assert {:ok, {edit, _}} = Settings.put(:owner, :workspace, "sandbox", false, 1)
    assert {:error, {:stale, 2}} = Settings.undo(:owner, :workspace, 1)
    assert {:ok, {undo_change, undo}} = Settings.undo(:owner, :workspace, 2)
    assert undo_change.undoes_change_id == edit.id
    assert undo.values == first.values
    assert undo.version == 3
    assert {:ok, {_, restored}} = Settings.restore(:owner, :workspace, 2, 3)
    assert restored.version == 4
    assert Settings.current(:workspace).id == restored.id
    refute Resolve.export()["sandbox"]
    assert Repo.aggregate(Revision, :count) == 4
  end

  @tag spec: "ontic.platform.versioned_settings"
  test "project overrides explain a change and session refs stay pinned" do
    agent = Agents.get("triage-pm")
    version = Agents.current_version(agent)
    id = agent.project_id
    assert {:ok, _} = Import.initialize(:owner, :solo_builder)
    assert {:ok, {_, workspace}} = Settings.put(:owner, :workspace, "permission", "ask", 1)

    assert {:error, :invalid_settings} =
             Settings.put(:owner, {:project, id}, "tailnet_opt_in", true, 99)

    assert Settings.current({:project, id}) == nil
    assert Repo.aggregate(Revision, :count) == 2
    before = Resolve.explain(id)

    assert {:ok, {_, project}} =
             Settings.put(:owner, {:project, id}, "permission", "run_free", 0)

    assert %{
             "permission" => %{
               before: %{value: "ask"},
               after: %{source: "project", value: "run_free"}
             }
           } =
             Resolve.diff(before, Resolve.explain(id))

    assert Resolve.export()["permission"] == "ask"
    assert Ontic.Settings.Head.current("workspace") == workspace
    assert Ontic.Settings.Head.current(id) == project

    session =
      Ontic.Runtime.Records.create!(%{
        agent_id: agent.id,
        agent_version_id: version.id,
        kind: :chat,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        domain: :work,
        project_id: id,
        started_at: DateTime.utc_now()
      })

    assert {:ok, _} = Settings.undo(:owner, {:project, id}, 1)

    refs = SessionRef.for_session(session.id)
    assert Enum.all?(refs, &(&1.project_id == id))
    assert Enum.sort(Enum.map(refs, & &1.revision_id)) == Enum.sort([workspace.id, project.id])
    assert %{source: "workspace", version: 2, value: "ask"} = Resolve.explain(id)["permission"]
  end

  @tag spec: "ontic.platform.versioned_settings"
  test "custom rejects unknown keys, wrong types and secrets before ledger writes" do
    initial = Repo.aggregate(Ontic.Ledger.Change, :count)

    for values <- [
          %{"sandbox" => "false"},
          %{"private" => "ghp_bad"},
          %{"permission" => "ghp_bad"}
        ] do
      assert {:error, :invalid_settings} = Import.initialize(:owner, {:custom, values})
    end

    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.UnfinishedSecrets)
    assert {:error, :unsafe_text} = Settings.put(:owner, :workspace, "permission", "run_free", 0)
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.FoundSecrets)
    Ontic.TestEnv.put(Ontic.Instances.Config, name: "ghp_bad")
    assert {:error, :unsafe_text} = Import.keep_this_setup(:owner)
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == initial
    assert Repo.aggregate(Revision, :count) == 0
    assert {:ok, _} = Import.initialize(:owner, {:custom, %{"sandbox" => true}})
  end
end
