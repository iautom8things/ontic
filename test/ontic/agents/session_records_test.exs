defmodule Ontic.Agents.SessionRecordsTest do
  # The sessions, turns and mcp_tokens tables at the schema level: the
  # columns a session record keeps, none that holds conversation text, and a
  # bearer kept only as its hash. C1 adds the behaviour tests under the same
  # ids.
  use Ontic.DataCase, async: true

  @moduletag :agents

  alias Ontic.{Agents, Ontology}
  alias Ontic.Sessions.{McpToken, Session, Turn}

  setup do
    Ontology.Seeds.run!()
    :ok
  end

  defp columns(table) do
    Repo.query!(
      "SELECT column_name FROM information_schema.columns WHERE table_name = $1 ORDER BY column_name",
      [table]
    ).rows
    |> List.flatten()
  end

  defp session! do
    pm = Agents.get("triage-pm")
    version = Agents.current_version(pm)

    Repo.insert!(%Session{
      agent_id: pm.id,
      agent_version_id: version.id,
      kind: :chat,
      harness: :claude,
      model: "opus",
      profile: "work",
      domain: :work,
      project_id: pm.project_id,
      status: :starting
    })
  end

  @tag spec: "ontic.runtime.session.req.session_records"
  @tag spec: "ontic.runtime.session.req.records_hold_no_text"
  @tag spec: "ontic.runtime.session.req.token_never_exposed"
  test "sessions, turns, and mcp_tokens keep lifecycle and usage without conversation text or raw tokens" do
    # `sessions.council_answer_text` is the one intentional secret-screened
    # settlement column for council/flow helpers (ontic.helpers / ontic.workers);
    # `sessions.context_primed_at` is a timestamp whose name contains "text" inside
    # "context"; ordinary chat and worker turns never persist conversation text.
    for table <- ["sessions", "turns"],
        column <- columns(table),
        {table, column} not in [
          {"sessions", "council_answer_text"},
          {"sessions", "context_primed_at"}
        ] do
      refute column =~ ~r/prompt|reply|thinking|tool|text|body|message|content/,
             "#{table}.#{column} looks like conversation text"
    end

    assert columns("mcp_tokens") ==
             ~w(expires_at id inserted_at revoked_at session_id token_hash updated_at)

    session = session!()

    Repo.insert!(%Turn{
      session_id: session.id,
      seq: 1,
      by: :owner,
      started_at: DateTime.utc_now(),
      usage: %{"in" => 10}
    })

    second =
      Repo.insert!(%Turn{
        session_id: session.id,
        seq: 2,
        by: :agent,
        started_at: DateTime.utc_now(),
        usage: %{"in" => 5, "out" => 2}
      })

    :ok =
      Ontic.Runtime.Records.apply!(
        session,
        {:turn_ended,
         %{
           seq: second.seq,
           ended_at: DateTime.utc_now(),
           stop_reason: "end_turn",
           usage: %{"in" => 5, "out" => 2, "cost_usd" => 0.25, "model" => "opus"}
         }}
      )

    assert Repo.get!(Session, session.id).usage ==
             %{"in" => 15, "out" => 2, "cost_usd" => 0.25}

    assert_raise Postgrex.Error, ~r/sessions_end_reason/, fn ->
      Repo.query!("UPDATE sessions SET end_reason = 'vanished' WHERE id = $1", [
        Ecto.UUID.dump!(session.id)
      ])
    end

    bearer = "ontic-bearer-#{System.unique_integer([:positive])}"
    token = Repo.insert!(%McpToken{session_id: session.id, token_hash: McpToken.hash(bearer)})
    assert byte_size(token.token_hash) == 32

    assert_raise Ecto.ConstraintError, ~r/mcp_tokens_sha256/, fn ->
      Repo.insert!(%McpToken{session_id: session.id, token_hash: bearer})
    end
  end
end
