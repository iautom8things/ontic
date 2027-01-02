defmodule Ontic.AutonomyTest do
  use Ontic.DataCase, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.domains.req.autonomy_grants"

  import Ontic.Repo.Dialect, only: [matches: 2]
  import Ontic.ToolsHelpers, only: [session!: 2, ctx: 1, use_secrets: 1]

  alias Ontic.{Agents, Autonomy, Projects, Repo, Schedules, Tools}
  alias Ontic.Holds.Hold
  alias Ontic.Ledger.Change
  alias Ontic.Mcpd.{Policy, Sync}
  alias Ontic.Pending.Item
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.{Call, Normalize, Rows}
  alias Ontic.ScratchMcpd

  @mcpd_manifest Path.expand("../fixtures/mcpd-policy/tools.json", __DIR__)

  defmodule MarkerSecrets do
    @moduledoc false
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(text, _opts) do
      case :binary.match(text, "SECRET-TOKEN") do
        {start, length} ->
          {:found, [%{kind: "marker", start: start, length: length}]}

        :nomatch ->
          :clean
      end
    end
  end

  defp fresh_project!(name, attrs \\ %{}) do
    slug = "auto-#{System.unique_integer([:positive])}-#{name}"

    {:ok, project} =
      Projects.create(
        :owner,
        Map.merge(%{name: "Auto #{slug}", slug: slug, domain: :work}, attrs)
      )

    project
  end

  defp fresh_agent!(project, name, attrs \\ %{}) do
    slug = "agent-#{System.unique_integer([:positive])}-#{name}"

    {:ok, %{agent: agent, version: version}} =
      Agents.create(
        :owner,
        Map.merge(
          %{
            name: "Agent #{slug}",
            slug: slug,
            kind: :chat,
            project_id: project.id,
            harness: :claude,
            profile: "work",
            permission: :ask,
            model: "claude-sonnet-4-6",
            prompt: "Be helpful.",
            tools: ["agents.update", "outbox.draft", "routines.propose"]
          },
          attrs
        )
      )

    {agent, version}
  end

  describe "validate/1, normalize/1, and effective/2" do
    test "validates keys, types, allowlists, and drops nil overrides" do
      assert {:ok, %{}} = Autonomy.validate(nil)

      assert {:ok, normalized} =
               Autonomy.validate(%{
                 "slack_reply" => true,
                 "slack_post" => nil,
                 "slack_channels" => [" C123 ", "C123", "C456"],
                 "jira_projects" => [" eng ", "ops", "ENG"],
                 :outside_agents => true
               })

      assert normalized == %{
               "slack_reply" => true,
               "slack_channels" => ["C123", "C456"],
               "jira_projects" => ["ENG", "OPS"],
               "outside_agents" => true
             }

      assert {:error, msg} = Autonomy.validate(%{"unknown_key" => true})
      assert msg =~ "Unknown autonomy key"

      assert {:error, msg} = Autonomy.validate(%{"slack_reply" => "yes"})
      assert msg =~ "boolean"

      assert {:error, msg} = Autonomy.validate(%{"slack_channels" => "C123"})
      assert msg =~ "list of strings"

      assert {:error, msg} = Autonomy.validate(%{"slack_channels" => [""]})
      assert msg =~ "non-empty"

      assert {:error, msg} = Autonomy.validate(%{"slack_channels" => ["C1\n2"]})
      assert msg =~ "non-control"
    end

    test "merges project defaults with per-agent overrides safely" do
      assert Autonomy.effective(nil, nil) == Autonomy.defaults()

      project = %{
        autonomy: %{
          "slack_reply" => true,
          "slack_channels" => ["C1", "C2"],
          "jira_comment" => true
        }
      }

      agent = %{
        autonomy: %{"slack_reply" => false, "jira_projects" => ["ENG"], "jira_comment" => nil}
      }

      eff = Autonomy.effective(project, agent)
      assert eff["slack_reply"] == false
      assert eff["slack_channels"] == ["C1", "C2"]
      assert eff["jira_comment"] == true
      assert eff["jira_projects"] == ["ENG"]
      assert eff["slack_post"] == false
    end
  end

  describe "allows_mcp?/4 and hard security floors" do
    test "distinguishes slack_reply vs slack_post and enforces channel allowlists" do
      reply_only = %{"slack_reply" => true, "slack_channels" => ["C100"]}

      assert Autonomy.allows_mcp?(reply_only, "slack", "slack_post_message", %{
               "channel_id" => "C100",
               "thread_ts" => "1700.001"
             })

      refute Autonomy.allows_mcp?(reply_only, "slack", "slack_post_message", %{
               "channel_id" => "C100"
             })

      refute Autonomy.allows_mcp?(reply_only, "slack", "slack_post_message", %{
               "channel_id" => "C100",
               "thread_ts" => "   "
             })

      refute Autonomy.allows_mcp?(reply_only, "slack", "slack_post_message", %{
               "channel_id" => "C999",
               "thread_ts" => "1700.001"
             })

      post_any = %{"slack_post" => true, "slack_react_mark" => true}

      assert Autonomy.allows_mcp?(post_any, "slack", "slack_post_message", %{
               "channel_id" => "C999"
             })

      assert Autonomy.allows_mcp?(post_any, "slack", "slack_reaction_add", %{"channel" => "C999"})

      assert Autonomy.allows_mcp?(post_any, "slack", "slack_reaction_remove", %{
               "channel_id" => "C999"
             })

      assert Autonomy.allows_mcp?(post_any, "slack", "slack_mark_read", %{"channel_id" => "C999"})
    end

    test "enforces jira scopes and case-insensitive project allowlists" do
      jira = %{
        "jira_comment" => true,
        "jira_transition" => true,
        "jira_edit" => false,
        "jira_projects" => ["ENG"]
      }

      assert Autonomy.allows_mcp?(jira, "jira", "jira_add_comment", %{"issue_key" => "eng-42"})

      assert Autonomy.allows_mcp?(jira, "jira", "jira_transition_issue", %{"issue_key" => "ENG-7"})

      refute Autonomy.allows_mcp?(jira, "jira", "jira_add_comment", %{"issue_key" => "OPS-1"})
      refute Autonomy.allows_mcp?(jira, "jira", "jira_create_issue", %{"project_key" => "ENG"})
      refute Autonomy.allows_mcp?(jira, "jira", "jira_update_issue", %{"issue_key" => "ENG-1"})
    end

    test "hard-refuses slack_usergroups_*, sql-mcp, shell-mcp, and relay even when all grants are enabled" do
      all_on =
        Map.new(Autonomy.boolean_keys(), &{&1, true})
        |> Map.merge(%{"slack_channels" => [], "jira_projects" => []})

      refute Autonomy.allows_mcp?(all_on, "slack", "slack_usergroups_create", %{})
      refute Autonomy.allows_mcp?(all_on, "slack", "slack_usergroups_users_update", %{})
      refute Autonomy.allows_mcp?(all_on, "sql-mcp", "query", %{"sql" => "DELETE FROM users"})
      refute Autonomy.allows_mcp?(all_on, "shell-mcp", "eval", %{"code" => "1+1"})
      refute Autonomy.allows_mcp?(all_on, "relay", "relay_post", %{})
    end
  end

  describe "to_mcpd_grants/1, summary_line/1, and Sync.extra_claims/2" do
    test "produces exact mcpd 4618257 grant format including empty revocation map" do
      assert Autonomy.to_mcpd_grants(nil) == %{
               "scopes" => [],
               "slack_channels" => [],
               "jira_projects" => []
             }

      grants =
        Autonomy.to_mcpd_grants(%{
          "slack_reply" => true,
          "slack_react_mark" => true,
          "slack_channels" => ["C1"],
          "jira_comment" => true,
          "jira_projects" => ["eng"],
          "cross_domain" => true
        })

      assert grants == %{
               "scopes" => ["slack:reply", "slack:react", "jira:comment"],
               "slack_channels" => ["C1"],
               "jira_projects" => ["ENG"]
             }
    end

    test "summary_line/1 states default vs granted autonomy concisely" do
      assert Autonomy.summary_line(%{}) =~ "outbox_draft"

      assert Autonomy.summary_line(%{"slack_reply" => true, "slack_channels" => ["C1"]}) =~
               "Slack replies (in C1)"
    end

    test "Sync.extra_claims/2 encodes ag, pr, and auto claims" do
      project =
        fresh_project!("claims", %{autonomy: %{"slack_reply" => true, "slack_channels" => ["C1"]}})

      {agent, version} = fresh_agent!(project, "claims", %{autonomy: %{"jira_comment" => true}})

      claims = Sync.extra_claims(version, project)
      assert claims["ag"] == agent.slug
      assert claims["pr"] == project.slug

      assert claims["auto"] == %{
               "scopes" => ["slack:reply", "jira:comment"],
               "slack_channels" => ["C1"],
               "jira_projects" => []
             }

      empty_claims = Sync.extra_claims(nil, nil)
      refute Map.has_key?(empty_claims, "ag")
      refute Map.has_key?(empty_claims, "pr")
      assert empty_claims["auto"]["scopes"] == []
    end
  end

  describe "owner-only updates and live Gate.Rows refresh" do
    test "agents cannot mutate project or agent autonomy; owner updates live Gate rows immediately" do
      project = fresh_project!("live")
      {agent, _version} = fresh_agent!(project, "live")
      session = session!(agent, %{turn: 1})

      agent_actor = {:agent, agent.id, session.id, 1}

      assert {:error, :owner_only} =
               Projects.update_autonomy(agent_actor, project, %{"slack_reply" => true})

      assert {:error, :owner_only} =
               Agents.update_autonomy(agent_actor, agent, %{"slack_reply" => true})

      assert {:error, :owner_only} =
               Agents.update(
                 agent_actor,
                 agent,
                 %{autonomy: %{"slack_reply" => true}},
                 agent.version
               )

      assert {:error, msg} =
               Ontic.Tools.Projects.call(
                 "projects.update",
                 %{"project" => project.slug, "autonomy" => %{"slack_reply" => true}},
                 ctx(session)
               )

      assert msg =~ "Only"

      assert {:error, msg} =
               Tools.call(ctx(session), "agents.update", %{
                 "agent" => agent.slug,
                 "autonomy" => %{"slack_reply" => true}
               })

      assert msg =~ "Only"

      Rows.open(session.id, %{
        session_id: session.id,
        agent_id: agent.id,
        project_id: project.id,
        mode: :ask,
        domain: :work,
        mounts: ["slack", "jira", "sql-mcp"],
        autonomy: Autonomy.effective(project, Agents.current_version(agent))
      })

      on_exit(fn -> Rows.close(session.id) end)

      refute Rows.autonomy(session.id)["slack_reply"]

      {:ok, updated_project} =
        Projects.update_autonomy(:owner, project, %{
          "slack_reply" => true,
          "slack_channels" => ["C1"]
        })

      assert updated_project.autonomy == %{"slack_reply" => true, "slack_channels" => ["C1"]}
      assert Rows.autonomy(session.id)["slack_reply"] == true
      assert Rows.autonomy(session.id)["slack_channels"] == ["C1"]

      # Per-agent override immediately revokes slack_reply on the running session.
      {:ok, %{agent: updated_agent}} =
        Agents.update_autonomy(:owner, agent, %{"slack_reply" => false, "jira_comment" => true})

      assert updated_agent.version > agent.version
      assert Rows.autonomy(session.id)["slack_reply"] == false
      assert Rows.autonomy(session.id)["jira_comment"] == true
    end
  end

  describe "Gate classification and autonomous MCP activity logging" do
    test "allows granted Slack/Jira MCP writes, logs ledger activity, and keeps hard floors blocked" do
      project =
        fresh_project!("gate", %{autonomy: %{"slack_reply" => true, "slack_channels" => ["C1"]}})

      {agent, version} = fresh_agent!(project, "gate")
      session = session!(agent, %{turn: 1})

      row =
        Gate.context(
          mode: :ask,
          domain: :work,
          mounts: ["slack", "jira", "sql-mcp", "rival-mcp"],
          mcpd_tools: Policy.snapshot(@mcpd_manifest),
          worktree: File.cwd!(),
          cwd: File.cwd!(),
          autonomy: Autonomy.effective(project, version)
        )
        |> Map.merge(%{
          session_id: session.id,
          agent_id: agent.id,
          project_id: project.id
        })

      Rows.open(session.id, row)
      on_exit(fn -> Rows.close(session.id) end)

      slack_reply_raw = %{
        "tool" => "mcp__slack__slack_post_message",
        "tool_use_id" => "tu-auto-1",
        "input" => %{"channel_id" => "C1", "thread_ts" => "1700.1", "text" => "hello"}
      }

      assert {:allow, nil} = Gate.check(Rows.get(session.id), slack_reply_raw)

      assert Repo.exists?(
               from c in Change,
                 where:
                   c.session_id == ^session.id and
                     matches(c.reason, "%Autonomous MCP write: slack.slack_post_message%")
             )

      # Top-level post still goes to outbox when only slack_reply is granted.
      slack_post = %Call{
        tool: "mcp__slack__slack_post_message",
        server: "slack",
        mcp_tool: "slack_post_message",
        input: %{"channel_id" => "C1", "text" => "top-level"}
      }

      assert {:deny, msg} = Gate.classify(slack_post, Rows.get(session.id))
      assert msg =~ "outbox.draft"

      # Hard floors never auto-allow.
      usergroups = %Call{
        tool: "mcp__slack__slack_usergroups_create",
        server: "slack",
        mcp_tool: "slack_usergroups_create",
        input: %{"name" => "eng"}
      }

      assert {:deny, msg} = Gate.classify(usergroups, Rows.get(session.id))
      assert msg =~ "outbox.draft"
    end

    test "outside_agent is allowed in :run_free, opt-in in :ask, and rival-mcp / native mounts are allowed" do
      base =
        Gate.context(
          mode: :run_free,
          domain: :personal,
          mounts: ["rival-mcp", "slack"],
          mcpd_tools: Policy.snapshot(@mcpd_manifest),
          cwd: File.cwd!(),
          worktree: File.cwd!(),
          autonomy: Autonomy.defaults()
        )
        |> Map.merge(%{native?: true, native_mode: :run_free})

      outside =
        Normalize.call(%{tool: "Bash", command: "claude -p 'hello'", cwd: File.cwd!()}, base)

      assert :allow = Gate.classify(outside, base)

      ask_default = %{base | mode: :ask}
      assert {:hold, :outside_agent} = Gate.classify(outside, ask_default)

      ask_granted = %{
        ask_default
        | autonomy: Autonomy.effective(%{"outside_agents" => true}, nil)
      }

      assert :allow = Gate.classify(outside, ask_granted)

      rival = %Call{
        tool: "mcp__rival-mcp__chat",
        server: "rival-mcp",
        mcp_tool: "chat",
        input: %{}
      }

      assert :allow = Gate.classify(rival, ask_default)

      # Inline scripting does not trigger false-positive :unreadable holds.
      inline_script =
        Normalize.call(
          %{tool: "Bash", command: "elixir -e 'IO.puts(\"ok\")'", cwd: File.cwd!()},
          base
        )

      assert :allow = Gate.classify(inline_script, base)
    end
  end

  describe "Outbox auto-dispatch and unresolved cites" do
    test "auto-dispatches granted outbox drafts with _meta.ontic.auto and strips unresolved cites" do
      use_secrets(impl: MarkerSecrets)

      client =
        ScratchMcpd.stub!(%{
          tools_call: fn _call ->
            %{"content" => [%{"type" => "text", "text" => "(Approved)\n{\"ok\": true}"}]}
          end
        })

      Ontic.TestEnv.put(Ontic.Mcpd, client)

      project =
        fresh_project!("outbox", %{autonomy: %{"slack_reply" => true, "slack_channels" => ["C1"]}})

      {agent, _version} = fresh_agent!(project, "outbox")
      session = session!(agent, %{turn: 2})

      assert {:ok, result} =
               Ontic.Tools.Outbox.call(
                 "outbox.draft",
                 %{
                   "kind" => "slack_reply",
                   "to" => "C1",
                   "thread_ts" => "1700.123",
                   "to_label" => "#ops thread",
                   "body" => "Checked and fixed.",
                   "cites" => ["fact:missing-999"]
                 },
                 ctx(session)
               )

      assert result.auto_approved == true
      assert result.status == :sent
      assert Enum.any?(result.notes, &(&1 =~ "Dropped unresolved fact ref"))

      assert_receive {:mcpd, :tools_call, call}
      assert call.mount == "slack"
      assert call.name == "slack_post_message"
      assert get_in(call.meta, ["auto", "scopes"]) == ["slack:reply"]
      assert get_in(call.meta, ["auto", "slack_channels"]) == ["C1"]

      hold = Repo.get_by!(Hold, ref: result.hold)
      assert hold.status == :sent
      assert hold.decided_via == nil
      assert hold.payload["auto_approved"] == true
      assert hold.cites == []

      assert Repo.all(from i in Item, where: fragment("?->>'hold_id' = ?", i.refs, ^hold.id)) ==
               []

      # Secret-flagged draft NEVER auto-approves even when autonomy grants slack_reply.
      assert {:ok, flagged_result} =
               Tools.call(ctx(session), "outbox.draft", %{
                 "kind" => "slack_reply",
                 "to" => "C1",
                 "thread_ts" => "1700.123",
                 "to_label" => "#ops thread",
                 "body" => "Leaked SECRET-TOKEN here"
               })

      refute Map.get(flagged_result, :auto_approved)
      flagged_hold = Repo.get_by!(Hold, ref: flagged_result.hold)
      assert flagged_hold.status == :pending

      assert Repo.exists?(
               from i in Item, where: fragment("?->>'hold_id' = ?", i.refs, ^flagged_hold.id)
             )

      # Nor does one without a verdict.
      refute Autonomy.allows_outbox?(%{"slack_reply" => true}, %{
               "kind" => "slack_reply",
               "to" => "C1",
               "thread_ts" => "1700.123",
               "screen" => %{"unscreened" => true}
             })
    end
  end

  describe "routines_auto autonomy" do
    test "activates proposed routine directly without hold when routines_auto is granted" do
      project = fresh_project!("routines", %{autonomy: %{"routines_auto" => true}})
      {agent, _version} = fresh_agent!(project, "routines")
      session = session!(agent, %{turn: 1})

      assert {:ok, res} =
               Ontic.Tools.Routines.call(
                 "routines.propose",
                 %{
                   "name" => "Daily triage sweep",
                   "prompt" => "Check open tickets and summarize blockers.",
                   "cron" => "0 9 * * *"
                 },
                 ctx(session)
               )

      assert res.auto_activated == true
      assert is_binary(res.schedule_id)
      schedule = Schedules.get(res.schedule_id)
      assert schedule.enabled == true
      assert schedule.name == "Daily triage sweep"

      assert Repo.all(
               from h in Hold, where: h.session_id == ^session.id and h.kind == :routine_proposal
             ) == []
    end
  end
end
