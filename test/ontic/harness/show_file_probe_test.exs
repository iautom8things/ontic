defmodule Ontic.Harness.ShowFileProbeTest do
  # The SF probe, recorded through Ontic's own launch path:
  # a dev Ontic ran the real Claude through a tap wrapper around the agent
  # shim, and the owner asked the Triage PM to "show the first 20 lines of
  # three files in this repo". Replayed through Ontic.Harness.Claude, the
  # agent calls thread.show_file once for three files and pastes none of
  # their text, and Ontic's answer names the files and counts their lines,
  # never their text.
  use ExUnit.Case, async: true

  @moduletag :harness

  alias Ontic.Activity
  alias Ontic.Harness.Claude
  alias Ontic.Runtime.Launch

  @fixture Path.expand("../../fixtures/claude/probe_sf_show_file.jsonl", __DIR__)
  @repo Path.expand("../../..", __DIR__)

  defp lines do
    for line <- @fixture |> File.read!() |> String.split("\n", trim: true),
        %{"dir" => "in", "msg" => msg} <- [Jason.decode!(line)],
        do: Jason.encode!(msg)
  end

  defp state do
    %Launch{
      session_id: "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d",
      harness: :claude,
      executable: "/shims/claude",
      argv: [],
      env: [],
      cwd: "/tmp/ontic-work",
      profile: "personal",
      profile_home: "/tmp/claude-personal",
      permission: :run_free,
      mcpd_mounts: []
    }
    |> Claude.handshake()
    |> elem(1)
  end

  defp events do
    {events, _state} =
      Enum.reduce(lines(), {[], state()}, fn line, {events, state} ->
        {new, _replies, state} = Claude.handle_line(line, state)
        {events ++ new, state}
      end)

    events
  end

  @tag spec: "ontic.tools.show_file"
  test "asked to show three files, Claude calls thread.show_file and pastes none of their text" do
    events = events()

    assert [{id, name, input}] =
             for(
               {:tool_started, %{call_id: id, name: name} = info} <- events,
               do: {id, name, info[:input]}
             )

    call = Activity.call(name, input)
    assert call.tool == "thread.show_file"
    assert Enum.map(input["files"], & &1["lines"]) == ["1-20", "1-20", "1-20"]

    assert [%{status: :completed, output: output}] =
             for({:tool_updated, %{call_id: ^id} = info} <- events, do: info)

    result = Activity.result(call, input, output, :completed)
    assert result.hint == "60 lines"
    assert length(result.shown) == 3
    assert Jason.decode!(output)["shown"] =~ "Shown to Owner: 3 files, 60 lines."

    # Neither the reply nor Ontic's answer holds a line of the files: their
    # first 20 lines as this repo has them now.
    said = for {:text_delta, %{text: text}} <- events, into: "", do: text
    assert said =~ "first 20 lines"

    for file <- result.shown,
        line <-
          @repo |> Path.join(file.name) |> File.read!() |> String.split("\n") |> Enum.take(20),
        String.length(String.trim(line)) >= 16 do
      refute String.contains?(said, String.trim(line)), "the reply pastes #{inspect(line)}"
      refute String.contains?(output, String.trim(line)), "the answer holds #{inspect(line)}"
    end

    assert Enum.any?(events, &match?({:turn_done, _}, &1))
  end
end
