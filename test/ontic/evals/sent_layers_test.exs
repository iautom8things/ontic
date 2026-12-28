defmodule Ontic.Evals.SentLayersTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :evals

  alias Ontic.{Agents, FakeHarness, Repo, Runtime}
  alias Ontic.Evals.Layers
  alias Ontic.Evals.Layers.{Sent, Text}

  setup do
    Ontic.TestEnv.put(:save_sent_layers, true)
  end

  @tag spec: "ontic.evals.layers_saved"
  test "two sessions with the same texts save them in one order" do
    test = self()
    layers = for text <- ~w(one two three four five), do: Layers.layer(:agent, text)
    digests = Enum.map(layers, & &1.digest)

    :ok =
      :telemetry.attach(
        "sent-layers-order",
        [:ontic, :repo, :query],
        fn _event, _measurements, %{source: source, params: params}, _config ->
          if self() == test and source == "layer_texts",
            do: send(test, {:saved, Enum.filter(params, &(&1 in digests))})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach("sent-layers-order") end)

    # No such sessions, so the rows are refused after the texts. That is logged and ends nothing.
    ExUnit.CaptureLog.capture_log(fn ->
      for order <- [layers, Enum.reverse(layers)], do: Sent.save(Ecto.UUID.generate(), 1, order)
    end)

    sorted = Enum.sort(digests)
    assert_received {:saved, ^sorted}
    assert_received {:saved, ^sorted}
  end

  defp agent!(harness) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "layered-#{System.unique_integer([:positive])}",
        name: "Layered",
        kind: :chat,
        harness: harness,
        model: "a-model",
        profile: "personal",
        permission: :run_free,
        instructions: "Speak plainly, #{System.unique_integer([:positive])}.",
        tools: ["status.*"]
      })

    agent
  end

  defp talk!(agent, turns \\ 1) do
    id = start!(agent.id)
    await_event(id, {:session_started, _})

    for _turn <- 1..turns do
      say!(id, "m-#{System.unique_integer([:positive])}", "hello")
      await_status(id, :running)
      await_status(id, :idle)
    end

    :ok = Runtime.end_session(id, :idle)
    await_status(id, :ended)
    id
  end

  defp names(id), do: Enum.map(Sent.list(id), & &1.name)

  @tag spec: "ontic.evals.layers_saved"
  test "a session keeps what it was sent once, and its context without the words", %{log: log} do
    agent = agent!(:claude)
    id = talk!(agent, 2)

    assert [own, rule, house | contexts] = Sent.list(id)
    assert {own.name, rule.name, house.name} == {:agent, :writing_rule, :house_lines}
    assert own.text == Agents.current_version(agent).instructions <> "\n\n"
    assert {own.turn, own.bytes} == {1, byte_size(own.text)}

    assert [%{name: :context, turn: 1, text: nil} = context | _] = contexts
    # The fake writes a prompt down whole, the context block first.
    [%{"text" => prompt} | _] = FakeHarness.prompts(log)
    [block, _said] = String.split(prompt, "</ontic-context>", parts: 2)
    assert context.digest == Layers.layer(:context, block <> "</ontic-context>").digest
    refute Repo.get(Text, context.digest)

    # A second session with the same agent adds rows and no text.
    before = Repo.aggregate(Text, :count)
    again = talk!(agent)
    assert hd(Sent.list(again)).digest == own.digest
    assert Repo.aggregate(Text, :count) == before
  end

  @tag spec: "ontic.evals.layers_saved"
  test "a resumed conversation on Codex got no instructions, and none are claimed" do
    agent = agent!(:codex)
    assert :agent in names(talk!(agent))
    refute :agent in names(talk!(agent))
  end

  @tag spec: "ontic.evals.layers_saved"
  test "a repeat changes nothing, and a failure stops nobody" do
    id = talk!(agent!(:claude))
    before = Sent.list(id)
    tools = Sent.tools([%{"name" => "recall"}])

    assert :ok = Sent.save(id, 1, tools)
    assert :ok = Sent.save(id, 1, tools)
    assert length(Sent.list(id)) == length(before) + 1

    ExUnit.CaptureLog.capture_log(fn ->
      assert :ok = Sent.save("not an id", 1, tools)
    end)
  end
end
