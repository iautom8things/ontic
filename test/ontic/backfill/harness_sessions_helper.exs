defmodule Ontic.HarnessSessionsHelper do
  @moduledoc """
  Session stores of the four harnesses, written under a tmp home the way
  each harness keeps them, for the repo backfill's discovery, import and
  reading tests: Codex rollouts and its `state_*.sqlite` thread index,
  Antigravity's `conversation_summaries.db` and `transcript_full.jsonl`,
  and Grok's `updates.jsonl` with its `summary.json`. Indexes are written
  with the `sqlite3` command line tool.
  """
  alias Ontic.Domains

  @doc "Registers profile `name` of `harness` at `home` in the registry `root`, with its domain."
  def profile!(root, harness, name, home, domain) do
    dir = Path.join(root, "#{harness}-profiles")
    File.mkdir_p!(dir)
    file = Path.join(dir, "config.json")

    profiles =
      case File.read(file) do
        {:ok, json} -> Jason.decode!(json)["profiles"]
        _ -> %{}
      end

    File.write!(
      file,
      Jason.encode!(%{"profiles" => Map.put(profiles, name, %{"config_dir" => home})})
    )

    {:ok, _} = Domains.set_profile_domain(:owner, {harness, name}, domain)
    home
  end

  ## Codex

  @doc """
  A Codex rollout that started in `cwd`, under `<home>/sessions/2026/12/01`
  (or `:dir`, relative to the home). Options: `:id`, `:source` (a
  subagent's is `%{"subagent" => ...}`) and `:lines` after session_meta.
  Returns `{id, path}`.
  """
  def codex_rollout!(home, cwd, opts \\ []) do
    id = Keyword.get(opts, :id, Ecto.UUID.generate())
    dir = Path.join(home, Keyword.get(opts, :dir, "sessions/2026/12/01"))
    File.mkdir_p!(dir)
    path = Path.join(dir, "rollout-2026-12-01T09-00-00-#{id}.jsonl")

    meta = %{
      "timestamp" => "2026-12-01T09:00:00.000Z",
      "type" => "session_meta",
      "payload" => %{
        "id" => id,
        "timestamp" => "2026-12-01T09:00:00.000Z",
        "cwd" => cwd,
        "originator" => "codex_cli_rs",
        "source" => Keyword.get(opts, :source, "cli")
      }
    }

    lines = [meta | Keyword.get(opts, :lines, codex_turn("Where does the poller retry?"))]
    File.write!(path, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
    File.touch!(path, DateTime.to_unix(~U[2026-12-05 10:00:00Z]))
    {id, path}
  end

  @doc "A user prompt and an assistant answer as Codex writes them, at 09:01 and 09:02."
  def codex_turn(prompt, answer \\ "It retries in backoff.ex.") do
    [
      item("2026-12-01T09:01:00.000Z", %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_text", "text" => prompt}]
      }),
      item("2026-12-01T09:02:00.000Z", %{
        "type" => "message",
        "role" => "assistant",
        "content" => [%{"type" => "output_text", "text" => answer}]
      })
    ]
  end

  @doc "A Codex `response_item` line."
  def item(at, payload), do: %{"timestamp" => at, "type" => "response_item", "payload" => payload}

  @doc """
  `<home>/state_<n>.sqlite` with a `threads` row per map (`id`, `cwd`,
  `rollout_path`, `source`), in WAL mode when `wal: true`.
  """
  def codex_index!(home, rows, opts \\ []) do
    File.mkdir_p!(home)
    db = Path.join(home, "state_#{Keyword.get(opts, :n, 5)}.sqlite")

    inserts =
      Enum.map_join(rows, "\n", fn row ->
        "INSERT INTO threads VALUES (#{q(row.id)}, #{q(row.cwd)}, #{q(row.rollout_path)}, 1796468400000, #{q(Map.get(row, :source, "cli"))}, 0, 'codex_cli_rs');"
      end)

    sql!(db, """
    CREATE TABLE threads (id TEXT PRIMARY KEY, cwd TEXT, rollout_path TEXT, updated_at_ms INTEGER, source TEXT, archived INTEGER, originator TEXT);
    #{inserts}
    """)

    db
  end

  ## Antigravity

  @doc """
  `<home>/antigravity-cli/conversation_summaries.db` with one row per map
  (`id`, `uris`, `parent`), and each listed conversation's
  `transcript_full.jsonl` holding `lines` (default one prompt and reply)
  unless `transcript: false`.
  """
  def agy!(home, rows) do
    dir = Path.join(home, "antigravity-cli")
    File.mkdir_p!(dir)
    db = Path.join(dir, "conversation_summaries.db")

    inserts =
      Enum.map_join(rows, "\n", fn row ->
        "INSERT INTO conversation_summaries VALUES (#{q(row.id)}, #{q(Jason.encode!(row.uris))}, 1796468400000, #{q(Map.get(row, :parent, ""))});"
      end)

    sql!(db, """
    CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uris TEXT, last_modified_time INTEGER, parent_conversation_id TEXT);
    #{inserts}
    """)

    for row <- rows, Map.get(row, :transcript, true) do
      agy_transcript!(home, row.id, Map.get(row, :lines, agy_turn()))
    end

    db
  end

  @doc "Writes conversation `id`'s `transcript_full.jsonl` under `home`."
  def agy_transcript!(home, id, lines) do
    logs = Path.join([home, "antigravity-cli", "brain", id, ".system_generated", "logs"])
    File.mkdir_p!(logs)
    path = Path.join(logs, "transcript_full.jsonl")
    File.write!(path, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
    File.touch!(path, DateTime.to_unix(~U[2026-12-05 10:00:00Z]))
    path
  end

  @doc "A prompt, a planned reply with a tool call, and its result, as agy writes them."
  def agy_turn do
    [
      %{
        "step_index" => 0,
        "type" => "USER_INPUT",
        "source" => "USER_EXPLICIT",
        "created_at" => "2026-12-02T09:00:00Z",
        "content" =>
          "Why does the poller back off?\n<ADDITIONAL_METADATA>cursor at line 4</ADDITIONAL_METADATA>"
      },
      %{
        "step_index" => 1,
        "type" => "PLANNER_RESPONSE",
        "source" => "MODEL",
        "created_at" => "2026-12-02T09:00:05Z",
        "content" => "Reading the backoff module.",
        "thinking" => "private chain of thought",
        "tool_calls" => [%{"name" => "view_file", "args" => %{"path" => "lib/backoff.ex"}}]
      },
      %{
        "step_index" => 2,
        "type" => "GENERIC",
        "source" => "MODEL",
        "created_at" => "2026-12-02T09:00:06Z",
        "content" => "defmodule Backoff do"
      },
      %{
        "step_index" => 3,
        "type" => "CHECKPOINT",
        "source" => "SYSTEM",
        "created_at" => "2026-12-02T09:00:07Z",
        "content" => "checkpoint"
      }
    ]
  end

  ## Grok

  @doc """
  A Grok session that started in `cwd`:
  `<home>/sessions/<URL-encoded cwd>/<id>/updates.jsonl`, with a
  `summary.json` naming `:summary_cwd` when given. Returns `{id, path}`.
  """
  def grok!(home, cwd, opts \\ []) do
    id = Keyword.get(opts, :id, Ecto.UUID.generate())
    dir = Path.join([home, "sessions", URI.encode(cwd, &URI.char_unreserved?/1), id])
    File.mkdir_p!(dir)
    path = Path.join(dir, "updates.jsonl")
    File.write!(path, Enum.map_join(Keyword.get(opts, :lines, grok_turn(id)), "", &(&1 <> "\n")))
    File.touch!(path, DateTime.to_unix(~U[2026-12-05 10:00:00Z]))

    if summary_cwd = opts[:summary_cwd] do
      File.write!(
        Path.join(dir, "summary.json"),
        Jason.encode!(%{
          "info" => %{
            "cwd" => summary_cwd,
            "created_at" => "2026-12-03T09:00:00Z",
            "updated_at" => "2026-12-03T09:05:00Z"
          }
        })
      )
    end

    {id, path}
  end

  @doc "A Grok turn: a prompt, a thought, a reply streamed in two chunks, a tool call and its end."
  def grok_turn(id) do
    meta = fn ms, extra -> Map.merge(%{"agentTimestampMs" => ms}, extra) end
    stream = %{"promptId" => "p1", "streamStartMs" => 1_796_590_000_000}

    [
      update(
        id,
        "user_message_chunk",
        %{
          "content" => %{"type" => "text", "text" => "Find the retry loop."},
          "_meta" => %{"promptIndex" => 0}
        },
        meta.(1_796_590_000_000, %{})
      ),
      update(
        id,
        "agent_thought_chunk",
        %{"content" => %{"type" => "text", "text" => "secret thought"}},
        meta.(1_796_590_001_000, stream)
      ),
      update(
        id,
        "agent_message_chunk",
        %{"content" => %{"type" => "text", "text" => "The retry loop "}},
        meta.(1_796_590_002_000, stream)
      ),
      update(
        id,
        "agent_message_chunk",
        %{"content" => %{"type" => "text", "text" => "lives in poller.ex."}},
        meta.(1_796_590_003_000, stream)
      ),
      update(
        id,
        "tool_call",
        %{
          "toolCallId" => "call-1",
          "title" => "grep",
          "rawInput" => %{"pattern" => "retry"},
          "_meta" => %{"x.ai/tool" => %{"name" => "grep"}}
        },
        meta.(1_796_590_004_000, stream)
      ),
      update(
        id,
        "tool_call_update",
        %{
          "toolCallId" => "call-1",
          "status" => "completed",
          "rawOutput" => %{"output" => "poller.ex:12: retry"}
        },
        meta.(1_796_590_005_000, stream)
      ),
      Jason.encode!(%{
        "timestamp" => 1_796_590_006,
        "method" => "_x.ai/session/update",
        "params" => %{"sessionId" => id, "update" => %{"sessionUpdate" => "turn_completed"}}
      })
    ]
  end

  defp update(id, variant, fields, meta) do
    Jason.encode!(%{
      "timestamp" => div(meta["agentTimestampMs"], 1000),
      "method" => "session/update",
      "params" => %{
        "sessionId" => id,
        "update" => Map.put(fields, "sessionUpdate", variant),
        "_meta" => meta
      }
    })
  end

  ## SQLite

  defp sql!(db, sql) do
    script = db <> ".sql"
    File.write!(script, sql)
    {_out, 0} = System.cmd("sqlite3", [db, ".read '#{script}'"], stderr_to_stdout: true)
    File.rm!(script)
    db
  end

  defp q(nil), do: "NULL"
  defp q(text), do: "'" <> String.replace(text, "'", "''") <> "'"
end
