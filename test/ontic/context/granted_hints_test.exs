defmodule Ontic.Context.GrantedHintsTest do
  # The context block names conversations_read and projects.list only for
  # a session whose version grants them (MSG_REF_HANDOFF1).
  use Ontic.DataCase, async: true

  @moduletag :context

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, put_env: 2]

  alias Ontic.Context
  alias Ontic.Sessions.Session

  setup :clean_secrets

  setup do
    put_env(Context.Handoff, budget_ms: 2_000, tokens: 200)
    %{s: seed!(), now: DateTime.utc_now()}
  end

  @tag spec: "ontic.runtime.session.req.granted_hints"
  test "the previous-session line and the projectless brief name a tool only when it is granted",
       %{s: s, now: now} do
    previous = session!(s.chief, %{end_reason: :idle})

    held =
      Context.block(s.chief, nil, now,
        previous: previous,
        tools: ["conversations.read", "projects.*"]
      )

    assert held =~ "started 06:41; read it with conversations_read if you need it."
    assert held =~ "# No project\nYou serve every project; read them with projects.list."

    bare = Context.block(s.chief, nil, now, previous: previous, tools: ["thread.*"])
    assert bare =~ "Your previous session is the Claude session started 06:41."
    refute bare =~ "conversations_read"
    refute bare =~ "projects.list"
    assert bare =~ "# No project"
  end

  defp session!(agent, attrs) do
    version = Ontic.Agents.current_version(agent)

    Repo.insert!(
      struct!(
        Session,
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: version.id,
            kind: :chat,
            harness: :claude,
            model: version.model,
            profile: version.profile,
            domain: :work,
            project_id: agent.project_id,
            status: :ended,
            end_reason: :harness_switched,
            started_at: ~U[2026-12-09 06:41:00.000000Z]
          },
          attrs
        )
      )
    )
  end
end
