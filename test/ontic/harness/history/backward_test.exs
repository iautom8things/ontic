defmodule Ontic.Harness.History.BackwardTest do
  use ExUnit.Case, async: true

  @moduletag :harness

  alias Ontic.Harness.History.{Backward, Codex}

  @older String.duplicate("x", 10 * 1024 * 1024)
  @at "2026-12-01T00:00:00Z"

  @tag spec: "ontic.web.threads.req.earlier_history"
  test "the backward fold resumes before a byte cursor without a trailing newline" do
    home = Ontic.TestTmp.dir!("backward-offset")
    path = Path.join(home, "history.jsonl")
    first = String.duplicate("a", 64 * 1024)
    cursor = byte_size(first) + 1
    File.write!(path, [first, "\n", "second"])

    assert {:ok, [{^first, 0}], nil, ^cursor} =
             Backward.fold(path, cursor, [], fn
               "", _offset, _stop, acc -> {:cont, acc}
               line, offset, _stop, acc -> {:cont, [{line, offset} | acc]}
             end)
  end

  @tag spec: "ontic.web.threads.req.window_history"
  test "codex reads the latest page within 1.1 times the bytes with 10 MiB more history" do
    home = Ontic.TestTmp.dir!("history")
    path = codex_path(home)
    pointer = %{"id" => "session", "home" => home, "store" => path}
    File.mkdir_p!(Path.dirname(path))
    prelude = line(%{ignored: String.duplicate("x", 64 * 1024)})
    tail = [prelude | Enum.map(1..12, &codex_turn(&1, "reply #{&1}"))]
    File.write!(path, tail)

    assert {:ok, %{prompts: 10, cursor: cursor, bytes: baseline, messages: visible}} =
             Codex.window(pointer, nil, nil)

    assert is_integer(cursor)

    assert Enum.map(Enum.filter(visible, &(&1.role == :user)), & &1.text) ==
             Enum.map(3..12, &"prompt #{&1}")

    File.write!(path, [codex_turn(0, @older), tail])

    assert {:ok, %{prompts: 10, bytes: bytes, messages: messages}} =
             Codex.window(pointer, nil, nil)

    assert bytes * 10 <= baseline * 11
    assert Enum.map(messages, & &1.text) == Enum.map(visible, & &1.text)

    File.write!(path, tail)

    assert {:ok, %{prompts: 2, cursor: nil, messages: earlier}} =
             Codex.window(pointer, cursor, nil)

    assert Enum.map(earlier, & &1.text) == ["prompt 1", "reply 1", "prompt 2", "reply 2"]
  end

  @tag spec: "ontic.web.threads.req.stored_call_lookup"
  test "Codex matches the completed tool's own id before returning its output" do
    home = Ontic.TestTmp.dir!("codex-call")
    path = codex_path(home)
    pointer = %{"id" => "session", "home" => home, "store" => path}
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, [
      codex(%{type: "CommandExecution", id: "call", command: "pwd", aggregated_output: "/tmp"}),
      codex(%{
        type: "CommandExecution",
        id: "other",
        command: "echo call",
        aggregated_output: "call"
      })
    ])

    assert %{call_id: "call", input: %{"command" => "pwd"}, output: "/tmp"} =
             Codex.call(pointer, "call")
  end

  defp codex_path(home), do: Path.join(home, "sessions/rollout-test-session.jsonl")

  defp codex_turn(n, reply) do
    [
      codex(%{type: "UserMessage", id: "p#{n}", content: "prompt #{n}"}),
      codex(%{type: "AgentMessage", id: "a#{n}", content: reply})
    ]
  end

  defp codex(item),
    do: line(%{type: "event_msg", timestamp: @at, payload: %{type: "item_completed", item: item}})

  defp line(record), do: [Jason.encode!(record), "\n"]
end
