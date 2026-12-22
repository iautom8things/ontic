defmodule Ontic.Mcpd.PolicyTest do
  use ExUnit.Case, async: true

  @moduletag :mcpd

  alias Ontic.Mcpd.Policy

  @manifest Path.expand("../../fixtures/mcpd-policy/tools.json", __DIR__)

  describe "route/5" do
    test "allows personal read cursor slack_mark_read and read-only slack_usergroups_me(list)" do
      tools = Policy.snapshot(@manifest)

      assert Policy.route("slack", "slack_mark_read", :work, tools) == :allow
      assert Policy.route("slack", "slack_mark_read", :work, %{}) == :allow

      assert Policy.route("slack", "slack_usergroups_me", :work, tools,
               input: %{"action" => "list"}
             ) == :allow

      assert Policy.route("slack", "slack_usergroups_me", :work, tools, input: %{action: "LIST"}) ==
               :allow

      assert Policy.route("slack", "slack_usergroups_me", :work, tools,
               input: %{"action" => "join"}
             ) == :outbox

      assert Policy.route("slack", "slack_usergroups_me", :work, tools, input: %{}) == :outbox
    end

    test "routes slack reactions directly to mcpd instead of dead-ending in outbox" do
      tools = Policy.snapshot(@manifest)

      assert Policy.route("slack", "slack_reaction_add", :work, tools) == :allow
      assert Policy.route("slack", "slack_reaction_remove", :work, tools) == :allow
    end

    test "keeps coworker-facing writes gated by outbox unless autonomy grants them" do
      tools = Policy.snapshot(@manifest)

      assert Policy.route("slack", "slack_post_message", :work, tools) == :outbox
      assert Policy.route("slack", "slack_usergroups_create", :work, tools) == :outbox
      assert Policy.route("jira", "jira_create_issue", :work, tools) == :outbox
      assert Policy.route("mcpd-questions", "ask", :work, tools) == :outbox
    end
  end

  describe "snapshot/1 resilience" do
    test "retains last-known-good snapshot across missing, corrupt, or empty tools.json" do
      dir = Ontic.TestTmp.dir!("policy-snapshot")
      path = Path.join(dir, "tools.json")
      File.cp!(@manifest, path)

      loaded = Policy.snapshot(path)
      assert %{"slack" => %{"slack_search_messages" => _}, "datadog" => _} = loaded

      # Missing file during deploy keeps last-known-good snapshot.
      File.rm!(path)
      assert Policy.snapshot(path) == loaded

      # Truncated / mid-write JSON keeps last-known-good snapshot.
      File.write!(path, "{truncated")
      assert Policy.snapshot(path) == loaded

      # Empty JSON object does not clobber a previously loaded manifest.
      File.write!(path, "{}")
      assert Policy.snapshot(path) == loaded

      # Valid updated manifest replaces the cache.
      updated = %{
        "slack" => %{
          "slack_search_messages" => %{
            "annotations" => %{"readOnlyHint" => true, "destructiveHint" => false}
          }
        }
      }

      File.write!(path, Jason.encode!(updated))
      assert Policy.snapshot(path) == updated
    end
  end
end
