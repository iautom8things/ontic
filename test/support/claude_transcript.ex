defmodule Ontic.ClaudeTranscript do
  @moduledoc """
  Claude session files for tests that read transcripts from disk: a JSONL
  under a temporary profile home, and the records it holds.
  """
  alias Ontic.Harness.History.Claude, as: History

  @doc "Writes `records` as a Claude session file; returns {harness session id, pointer}."
  def write!(records, label \\ "claude-transcript") do
    home = Ontic.TestTmp.dir!(label)
    id = Ecto.UUID.generate()
    path = Path.join([home, "projects", History.project_dir("/tmp/ontic-work"), id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")))
    {id, %{"harness" => "claude", "home" => home, "id" => id, "store" => path}}
  end

  @doc "A prompt record."
  def prompt(text, at, uuid \\ Ecto.UUID.generate()),
    do: %{
      "type" => "user",
      "uuid" => uuid,
      "timestamp" => at,
      "message" => %{"role" => "user", "content" => text}
    }

  @doc "An assistant text record of message `id`."
  def said(id, text, at),
    do: %{
      "type" => "assistant",
      "uuid" => Ecto.UUID.generate(),
      "timestamp" => at,
      "message" => %{
        "id" => id,
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => text}]
      }
    }

  @doc "An assistant record of message `id` that thinks, then calls `name`."
  def thinks_and_calls(id, thinking, call_id, name, input, at),
    do: %{
      "type" => "assistant",
      "uuid" => Ecto.UUID.generate(),
      "timestamp" => at,
      "message" => %{
        "id" => id,
        "role" => "assistant",
        "content" => [
          %{"type" => "thinking", "thinking" => thinking},
          %{"type" => "tool_use", "id" => call_id, "name" => name, "input" => input}
        ]
      }
    }

  @doc "The result record of tool call `call_id`."
  def result(call_id, output, at),
    do: %{
      "type" => "user",
      "uuid" => Ecto.UUID.generate(),
      "timestamp" => at,
      "message" => %{
        "role" => "user",
        "content" => [%{"type" => "tool_result", "tool_use_id" => call_id, "content" => output}]
      }
    }
end
