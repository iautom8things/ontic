defmodule Ontic.Domains.ProfileGrantsTest do
  use Ontic.DataCase, async: true

  @moduletag :domains

  alias Ontic.{Agents, CompatibilityFixtures, Domains, Projects, Threads, ToolsHelpers}

  @tag spec: "ontic.domains.req.grant_parity"
  test "every marked profile holds the grants of its mark" do
    for {fixture, expected} <- [
          {CompatibilityFixtures.home_fixture(), CompatibilityFixtures.expected_home_snapshot()},
          {CompatibilityFixtures.work_only_fixture(),
           CompatibilityFixtures.expected_work_only_snapshot()}
        ] do
      CompatibilityFixtures.apply_env!(fixture)
      assert Ontic.Instances.work_default?() == expected.domains.work_default?

      for {h, name, _domain} <- expected.domains.table do
        assert grants(h, name) ==
                 if(Domains.domain_of({h, name}) == :work,
                   do: ["work"],
                   else: ["personal", "work"]
                 )
      end

      assert grants(:claude, "default") == []
    end
  end

  @tag spec: "ontic.domains.req.grant_parity"
  @tag spec: "ontic.domains.req.scoped_reads"
  test "marking a profile work narrows its new sessions, and its personal chat stays personal" do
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

    assert {:ok, _} = Domains.set_profile_domain(:owner, profile, :work)
    assert grants(:claude, "parity") == ["work"]

    assert [{%{"active" => true}, false}] =
             Repo.all(
               from g in "profile_grants",
                 join: m in "profile_domains",
                 on: m.id == g.profile_domain_id,
                 join: grant_change in "change_rows",
                 on:
                   grant_change.row_id == type(g.id, :string) and
                     grant_change.table_name == "profile_grants" and grant_change.op == "UPDATE",
                 join: mapping_change in "change_rows",
                 on:
                   mapping_change.change_id == grant_change.change_id and
                     mapping_change.table_name == "profile_domains" and
                     mapping_change.row_id == type(m.id, :string),
                 where: m.profile == "parity" and m.harness == "claude",
                 select: {type(grant_change.old, :map), type(g.active, :boolean)}
             )

    # What was said in it is personal (ontic.domains.req.thread_domain_now).
    assert Threads.domain(chat) == :personal
    plain = ToolsHelpers.session!(Agents.get("plain"), harness: :claude, profile: "parity")
    refute Projects.get(private.id, as: ToolsHelpers.ctx(plain).scope)

    assert {:error, :not_found} =
             Ontic.Ontology.get(private.node_id, as: ToolsHelpers.ctx(plain).scope)

    assert Projects.get(private.id, as: ToolsHelpers.ctx(session).scope)

    assert {:ok, _} = Domains.set_profile_domain(:owner, profile, :personal)
    assert grants(:claude, "parity") == ["personal", "work"]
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
