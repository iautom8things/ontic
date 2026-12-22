defmodule Ontic.Domains.ParityTest do
  use Ontic.DataCase, async: true

  @moduletag :domains

  alias Ontic.{Agents, CompatibilityFixtures, Domains, Ledger, Projects, Threads, ToolsHelpers}
  alias Ontic.Domains.Parity
  alias Ontic.Tools.Visible

  @tag spec: "ontic.domains.req.grant_parity"
  test "homebox and annex match for every profile and launch target" do
    for {fixture, expected} <- [
          {CompatibilityFixtures.home_fixture(), CompatibilityFixtures.expected_home_snapshot()},
          {CompatibilityFixtures.work_only_fixture(),
           CompatibilityFixtures.expected_work_only_snapshot()}
        ] do
      CompatibilityFixtures.apply_env!(fixture)
      assert Ontic.Instances.work_default?() == expected.domains.work_default?

      for {h, name, domain} <- expected.domains.table ++ [{:claude, "default", nil}] do
        grants = grants(h, name)

        assert grants ==
                 (case domain do
                    nil -> []
                    :work -> ["work"]
                    :personal -> ["personal", "work"]
                  end)

        personal? = "personal" in grants
        work? = "work" in grants or grants == []
        no_project? = if expected.domains.work_default?, do: work?, else: personal?

        for {target, allowed} <-
              [work: work?, personal: personal?, plain: grants != [] or no_project?] ++
                [{nil, no_project?}] do
          assert Domains.allowed?(target, {h, name}) == allowed
        end
      end

      profiles = expected.domains.table ++ [{:claude, "default", :work}]

      allowed =
        for {h, name, domain} <- profiles,
            target <- [:work, :personal, :plain, nil],
            Domains.allowed?(target, {h, name}),
            not (expected.domains.work_default? and (domain == :personal or target == :personal)),
            do: target

      assert Parity.comparisons()["launches"] == %{
               checked: length(profiles) * 4,
               allowed: length(allowed),
               mismatches: 0
             }

      assert Parity.mismatches() == %{}
    end
  end

  @tag spec: "ontic.domains.req.grant_parity"
  test "remapping a live profile cuts off personal reads and changes its standalone chat immediately" do
    profile = {:claude, "parity"}
    assert {:ok, _} = Domains.set_profile_domain(:owner, profile, :personal)
    {:ok, private} = Projects.create(:owner, %{name: "Private", domain: :personal})

    session =
      ToolsHelpers.session!(Agents.get("chief-of-staff"),
        harness: :claude,
        profile: "parity",
        domain: :personal
      )

    {:ok, chat} = Threads.create_standalone(%{harness: :claude, profile: "parity"}, by: :owner)
    assert Threads.domain(chat) == :personal
    assert Projects.get(private.id, as: ToolsHelpers.ctx(session).scope)
    assert {:ok, _} = Ontic.Ontology.get(private.node_id, as: ToolsHelpers.ctx(session).scope)
    assert grants(:claude, "parity") == ["personal", "work"]
    assert Parity.mismatches() == %{}

    assert {:ok, _} = Domains.set_profile_domain(:owner, profile, :work)
    assert grants(:claude, "parity") == ["work"]

    assert [[true, false]] =
             Repo.query!("""
             SELECT (grant_change.old->>'active')::boolean, g.active
             FROM profile_grants g JOIN profile_domains m ON m.id = g.profile_domain_id
             JOIN change_rows grant_change ON grant_change.row_id = g.id::text
               AND grant_change.table_name = 'profile_grants' AND grant_change.op = 'UPDATE'
             JOIN change_rows mapping_change ON mapping_change.change_id = grant_change.change_id
               AND mapping_change.table_name = 'profile_domains' AND mapping_change.row_id = m.id::text
             WHERE m.profile = 'parity' AND m.harness = 'claude'
             """).rows

    refute Domains.allowed?(private, profile)
    assert Threads.domain(chat) == :work
    refute Projects.get(private.id, as: ToolsHelpers.ctx(session).scope)

    assert {:error, :not_found} =
             Ontic.Ontology.get(private.node_id, as: ToolsHelpers.ctx(session).scope)

    assert Parity.mismatches() == %{}

    assert {:ok, _} = Domains.set_profile_domain(:owner, profile, :personal)
    assert grants(:claude, "parity") == ["personal", "work"]
    assert Parity.mismatches() == %{}
  end

  @tag spec: "ontic.domains.req.grant_parity"
  test "an extra grant flags each affected decision without widening access or naming the data" do
    profile = {:claude, "limited"}
    {:ok, mapping} = Domains.set_profile_domain(:owner, profile, :personal)
    work = Projects.get_by_slug("triage")
    {:ok, private} = Projects.create(:owner, %{name: "Private appointment", domain: :personal})

    {:ok, %{fact: link}} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: work.node_id,
        object_id: private.node_id,
        predicate: "relates_to"
      })

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        name: "Private agent",
        slug: "private-agent",
        kind: :chat,
        project_id: private.id,
        harness: :claude,
        profile: "limited",
        model: "opus",
        permission: :ask
      })

    {:ok, _} =
      Ontic.Schedules.create(%{
        "name" => "Daily",
        "prompt" => "Check",
        "agent_id" => agent.id,
        "cron" => "0 9 * * *",
        "delivery" => "main_chat"
      })

    {:ok, _} = Threads.create_standalone(%{harness: :claude, profile: "personal"}, by: :owner)
    session = ToolsHelpers.session!(agent)
    assert Map.has_key?(Visible.facts(ToolsHelpers.ctx(session), [link.id]), link.id)
    assert Parity.mismatches() == %{}

    {:ok, _} = Domains.set_profile_domain(:owner, profile, :work)
    ctx = ToolsHelpers.ctx(session)
    assert Visible.facts(ctx, [link.id]) == %{}
    assert Visible.nodes(ctx, [private.node_id]) == %{}
    assert {:error, {:refused, _}} = Ontic.Schedules.place(agent.id)
    assert Parity.mismatches() == %{}

    {:ok, _} =
      Ledger.transact(:owner, "Simulate a mismatched grant", fn _ ->
        {:ok,
         Repo.query!(
           "UPDATE profile_grants SET active = true WHERE profile_domain_id = $1 AND NOT active",
           [Ecto.UUID.dump!(mapping.id)]
         )}
      end)

    assert Parity.mismatches() == %{
             "profile_grants" => 1,
             "launches" => 2,
             "tool_scope" => 1,
             "nodes_visible" => 1,
             "facts_visible" => 1,
             "threads_visible" => 1,
             "projects_visible" => 1,
             "schedule_launches" => 1,
             "schedules_visible" => 1
           }

    assert ExUnit.CaptureLog.capture_log(fn ->
             refute Domains.allowed?(:personal, profile)
           end) =~ "Profile grants disagree"
  end

  defp grants(harness, name) do
    Repo.query!(
      """
      SELECT d.slug FROM profile_domains m JOIN profile_grants g ON g.profile_domain_id = m.id AND g.active
      JOIN domains d ON d.id = g.domain_id WHERE m.harness = $1 AND m.profile = $2 ORDER BY d.slug
      """,
      [to_string(harness), name]
    ).rows
    |> List.flatten()
  end
end
