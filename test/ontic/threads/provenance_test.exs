defmodule Ontic.Threads.ProvenanceTest do
  use ExUnit.Case, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.turn_provenance"

  alias Ontic.Threads.Provenance

  @start ~U[2026-12-18 10:00:00.000000Z]

  defp session(id, harness, model),
    do: %{
      id: id,
      harness: harness,
      model: model,
      profile: "work",
      effort: :high,
      service_tier: nil
    }

  # One turn for each usage, a minute apart.
  defp turns(id, usages) do
    for {usage, n} <- Enum.with_index(usages, 1),
        do: %{session_id: id, seq: n, at: DateTime.add(@start, n, :minute), usage: usage}
  end

  defp said(model, more \\ %{}),
    do: Map.merge(%{"model" => model, "model_confirmed" => true}, more)

  defp answers(harness, asked, usages),
    do: Provenance.for_thread(turns("a", usages), [session("a", harness, asked)])

  test "a turn has the model its usage names, and its own session's harness" do
    turns = turns("a", [said("gpt-6.3-astra")]) ++ turns("b", [said("claude-opus-5-6")])
    sessions = [session("a", :codex, "gpt-6.3-astra"), session("b", :claude, "opus")]

    assert [
             %{harness: :codex, model: "gpt-6.3-astra", confirmed?: true},
             %{harness: :claude, model: "claude-opus-5-6", asked: "opus", confirmed?: true}
           ] = answers = Provenance.for_thread(turns, sessions)

    # The switch between two sessions is their own, and no reroute.
    assert Provenance.reroutes(answers) == []
  end

  test "a turn with no model on record keeps the last one of its session, unconfirmed" do
    assert [%{model: "opus", confirmed?: false}, %{confirmed?: true}, last] =
             answers(:claude, "opus", [%{"input" => 3}, said("claude-opus-5-6"), nil])

    assert %{model: "claude-opus-5-6", confirmed?: false, rerouted?: false} = last

    asked = said("gemini-4-neon", %{"model_confirmed" => false})
    assert [%{model: "gemini-4-neon", confirmed?: false}] = answers(:antigravity, nil, [asked])
  end

  test "a helper's turn from before a pick keeps what it ran on, and the pick is no reroute" do
    ran = %{"model" => "opus", "effort" => nil, "access_program" => nil}
    [first, second, third] = turns("a", [said("claude-opus-5-6"), said("claude-sonnet-5-6"), nil])
    helper = "a" |> session(:claude, "sonnet") |> Map.put(:kind, :helper)

    assert [
             %{asked: "opus", effort: nil, switched?: false},
             %{asked: "sonnet", effort: :high, switched?: true, rerouted?: false},
             %{model: "claude-sonnet-5-6", switched?: false}
           ] =
             answers =
             Provenance.for_thread([Map.put(first, :ran, ran), second, third], [helper])

    assert [%{model: "claude-sonnet-5-6", reroute?: false}] = Provenance.reroutes(answers)
  end

  test "another model inside a session is a switch, there and back" do
    usages = Enum.map(~w(gpt-6.3-astra gpt-6.2-sol gpt-6.2-sol gpt-6.3-astra), &said/1)
    answers = answers(:codex, "gpt-6.3-astra", usages)
    assert Enum.map(answers, & &1.rerouted?) == [false, true, false, true]

    assert [%{model: "gpt-6.2-sol", effort: :high, reroute?: true, at: at, id: id}, %{}] =
             Provenance.reroutes(answers)

    assert at == DateTime.add(@start, 2, :minute)
    assert id == "turn-a-2"
  end

  test "Codex can move a session's first turn" do
    moved = said("gpt-6.2-sol", %{"models" => ["gpt-6.3-astra", "gpt-6.2-sol"]})
    assert [%{model: "gpt-6.2-sol", rerouted?: true}] = answers(:codex, "gpt-6.3-astra", [moved])
  end

  test "names of one model, and a subagent's model, are no switch" do
    usages = [
      said("claude-opus-5-6"),
      said("claude-opus-5-6[1m]"),
      said("claude-opus-5-6-20261101"),
      # A subagent wrote more than the agent did.
      said("claude-haiku-5-5", %{"models" => ["claude-haiku-5-5", "claude-opus-5-6"]}),
      said("claude-opus-5-6")
    ]

    answers = answers(:claude, "opus", usages)
    refute Enum.any?(answers, & &1.rerouted?)
    refute Enum.any?(answers, &(&1.model =~ "haiku"))

    # Another version is another model.
    assert [_, %{rerouted?: true}] =
             answers(:claude, "opus", [said("claude-opus-5-5"), said("claude-opus-5-6")])
  end

  test "an answer is from an earlier model by what the thread runs on now" do
    answers = answers(:claude, "opus", [said("claude-opus-5-5"), said("claude-opus-5-6")])
    now = Provenance.current(answers, %{harness: :claude, model: "opus"})
    assert now == %{harness: :claude, model: "claude-opus-5-6"}
    assert Enum.map(answers, &Provenance.earlier?(&1, now)) == [true, false]

    # A pick that no session runs on yet counts already.
    picked = Provenance.current(answers, %{harness: :codex, model: "gpt-6.3-astra"})
    assert Enum.all?(answers, &Provenance.earlier?(&1, picked))
    refute Enum.any?(answers, &Provenance.earlier?(&1, Provenance.current(answers, nil)))
  end
end
