defmodule Ontic.Agents.SessionRecordsTest do
  # The sessions, turns and mcp_tokens tables at the schema level: the
  # columns a session record keeps, none that holds conversation text, and a
  # bearer kept only as its hash. C1 adds the behaviour tests under the same
  # ids.
  use Ontic.DataCase, async: true

  @moduletag :agents

  import Ontic.Repo.Dialect, only: [query_error: 0, stored_id: 1]

  alias Ontic.{Agents, Ontology}
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.{McpToken, Session, Turn}

  setup do
    Ontology.Seeds.run!()
    :ok
  end

  defp columns(table) do
    Enum.sort(Repo.query!("SELECT * FROM #{table} LIMIT 0").columns)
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
    # "context"; `turns.tools` holds counts by a tool's name, never what a call was given or
    # answered; `sessions.plan_tool` is a yes or no, whether Claude listed its plan tool;
    # ordinary chat and worker turns never persist conversation text.
    for table <- ["sessions", "turns"],
        column <- columns(table),
        {table, column} not in [
          {"sessions", "council_answer_text"},
          {"sessions", "context_primed_at"},
          {"turns", "tools"},
          {"sessions", "plan_tool"}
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
      Records.apply!(
        session,
        {:turn_ended,
         %{
           seq: second.seq,
           ended_at: DateTime.utc_now(),
           stop_reason: "end_turn",
           usage: %{"in" => 5, "out" => 2, "cost_usd" => 0.25, "model" => "opus"},
           tools: %{"Bash" => %{"calls" => 3, "ms" => 40}}
         }}
      )

    assert Repo.get!(Turn, second.id).tools == %{"Bash" => %{"calls" => 3, "ms" => 40}}

    assert Repo.get!(Session, session.id).usage ==
             %{"in" => 15, "out" => 2, "cost_usd" => 0.25}

    assert_raise query_error(), ~r/sessions_end_reason/, fn ->
      Repo.query!(
        "UPDATE sessions SET end_reason = 'vanished' WHERE id = $1",
        [stored_id(session.id)],
        write: true
      )
    end

    bearer = "ontic-bearer-#{System.unique_integer([:positive])}"
    token = Repo.insert!(%McpToken{session_id: session.id, token_hash: McpToken.hash(bearer)})
    assert byte_size(token.token_hash) == 32

    assert_raise Ecto.ConstraintError, ~r/mcp_tokens_sha256/, fn ->
      Repo.insert!(%McpToken{session_id: session.id, token_hash: bearer})
    end
  end

  @tag spec: "ontic.runtime.session.req.failed_turn_words"
  test "the words of a failed turn are screened, then cut, and no secret reaches the row" do
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Builtin)
    session = session!()
    secret = String.duplicate("x", 20)

    kept = fn seq, words ->
      now = DateTime.utc_now()
      Repo.insert!(%Turn{session_id: session.id, seq: seq, by: :owner, started_at: now})
      ended = %{seq: seq, ended_at: now, usage: %{}, stop_reason: "turn_error"}
      :ok = Records.apply!(session, {:turn_ended, Map.put(ended, :stop_detail, words)})
      Repo.get_by!(Turn, session_id: session.id, seq: seq).stop_detail
    end

    said = "Codex ended the turn with an error: "
    assert kept.(1, said <> "no such model.") == said <> "no such model."
    assert kept.(2, nil) == nil

    row = kept.(3, said <> "token=" <> secret <> " was refused.")
    assert row =~ "was refused."
    refute row =~ "xxxx"

    # The cut falls inside the secret, where what is left of it alone looks like none.
    row = kept.(4, String.duplicate("a ", 245) <> "token=" <> secret)
    assert String.length(row) <= 500
    refute row =~ "xxxx"
  end
end
