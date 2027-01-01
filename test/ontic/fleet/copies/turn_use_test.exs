defmodule Ontic.Fleet.Copies.TurnUseTest do
  # What is copied of a turn: its numbers, its session and how it went.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_runs"

  import Ontic.ToolsHelpers, only: [session!: 2]

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Projects, Repo}
  alias Ontic.Fleet.Copies.Receipts
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Turn

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Birch #{u}",
        domain: :work,
        repo_key: "northwind/birch-#{u}"
      })

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "birch-pm-#{u}",
        name: "Birch #{u}",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    {:ok, project: project, session: session!(agent, %{domain: :work, turn: 0})}
  end

  defp end_turn!(session, seq, usage) do
    now = DateTime.utc_now()
    Records.apply!(session, {:turn_started, %{seq: seq, by: :owner, started_at: now}})

    Records.apply!(
      session,
      {:turn_ended,
       %{
         seq: seq,
         ended_at: now,
         stop_reason: "turn_error",
         stop_detail: "The crane is stuck.",
         plan: [%{content: "Look at the crane", status: :pending}],
         usage: usage
       }}
    )
  end

  defp mine(session, domain \\ :work) do
    for row <- Receipts.waiting("annex", [domain], ["turn_use"]),
        body = Jason.decode!(row.body),
        body["session_id"] == session.id,
        do: {row, body}
  end

  test "a finished turn is copied with its numbers, its session and its project", ctx do
    now = DateTime.utc_now()
    open = %{seq: 1, by: :owner, started_at: now}
    Records.apply!(ctx.session, {:turn_started, open})
    assert mine(ctx.session) == []

    :ok = Records.end_open_turn!(ctx.session, "restarted", now)
    end_turn!(ctx.session, 2, %{"input_tokens" => 12, "model" => "claude-opus"})

    assert [{_, %{"seq" => 1}}, {row, body}] = mine(ctx.session)
    assert row.domain == :work
    assert mine(ctx.session, :personal) == []

    assert %{
             "seq" => 2,
             "usage" => %{"input_tokens" => 12, "model" => "claude-opus"},
             "harness" => "claude",
             "kind" => "chat",
             "project" => %{"slug" => slug, "repo_key" => repo}
           } = body

    assert {slug, repo} == {ctx.project.slug, ctx.project.repo_key}
    assert %{"by" => "owner", "stop_detail" => "The crane is stuck.", "plan" => [_step]} = body
  end

  @tag spec: "ontic.platform.copy_more_records"
  test "a turn names the facts it cited, each in the version it was given", ctx do
    end_turn!(ctx.session, 1, %{"input_tokens" => 12})

    given = [
      %{ref: "f-blue1", digest: "d1", decision: true},
      %{ref: "f-other", digest: "d2", decision: false}
    ]

    Ontic.Turns.Evidence.record(ctx.session.id, 1, :brief, given)

    Repo.update_all(from(t in Turn, where: t.session_id == ^ctx.session.id),
      set: [cited_refs: ["f-blue1", "f-gone1"]]
    )

    assert [{_row, %{"cited" => cited}}] = mine(ctx.session)

    assert cited == [
             %{"ref" => "f-blue1", "digest" => "d1", "decision" => true},
             %{"ref" => "f-gone1"}
           ]
  end

  test "a turn that changes after its receipt waits again", ctx do
    end_turn!(ctx.session, 1, %{"input_tokens" => 12})
    [{row, _body}] = mine(ctx.session)
    receipt = Map.take(row, [:kind, :key, :version, :sha256])
    assert Receipts.confirm("annex", [:work], [receipt]) == 1
    assert mine(ctx.session) == []

    Ontic.Turns.check(ctx.session, 1, [])
    assert [{again, _body}] = mine(ctx.session)
    assert again.key == row.key and again.version != row.version
  end
end
