defmodule Ontic.Evals.SweepsTest do
  use Ontic.DataCase, async: true

  @moduletag :evals

  alias Ontic.{Agents, Repo}
  alias Ontic.Evals.{Suite, Sweeps, Verdict}
  alias Ontic.Evals.Sweeps.{Change, Sweep}

  @text """
  You look after the shop.

  Rules:
  - Answer in one line.
  - Greet every customer.
    By name, when you know it.

  - Never promise a refund.

  Say when you are done.
  """

  setup do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "swept-#{System.unique_integer([:positive])}",
        name: "Swept",
        kind: :chat,
        harness: :claude,
        model: "a-model",
        profile: "personal",
        permission: :ask,
        instructions: @text
      })

    suite = Repo.insert!(%Suite{name: "shop", folder: "/srv/shop", digest: "d-#{agent.id}"})
    %{agent: agent, suite: suite}
  end

  defp part(text), do: Enum.find(Sweeps.parts(@text), &(&1.text =~ text)).digest

  defp sweep!(ctx, parts),
    do: Repo.insert!(%Sweep{agent_id: ctx.agent.id, suite_id: ctx.suite.id, parts: parts})

  defp change!(sweep, part, attrs \\ %{}) do
    fields = %{
      sweep_id: sweep.id,
      agent_id: sweep.agent_id,
      part: part,
      text_digest: Sweeps.digest(now(sweep.agent_id)),
      model: "a-model",
      status: :waiting
    }

    Repo.insert!(struct!(Change, Map.merge(fields, attrs)))
  end

  defp now(agent_id), do: Agents.current_version(Agents.get(agent_id)).instructions

  @tag spec: "ontic.evals_sweeps.only_marked_parts"
  test "the parts are the text, and taking one out leaves every other byte" do
    parts = Sweeps.parts(@text)
    assert Enum.map_join(parts, & &1.text) == @text

    assert Enum.map(parts, &String.trim(&1.text)) == [
             "You look after the shop.",
             "Rules:",
             "- Answer in one line.",
             "- Greet every customer.\n  By name, when you know it.",
             "- Never promise a refund.",
             "Say when you are done."
           ]

    assert Sweeps.without(@text, part("Answer in")) ==
             String.replace(@text, "- Answer in one line.\n", "")

    assert Sweeps.without(@text, "no such part") == nil
    assert Sweeps.parts("") == []
  end

  @tag spec: "ontic.evals_sweeps.only_marked_parts"
  test "a sweep with no part marked tries nothing", ctx do
    assert Sweeps.next(sweep!(ctx, [])) == nil
  end

  @tag spec: "ontic.evals_sweeps.next_part"
  test "each marked part comes once, and one change is open at a time", ctx do
    [answer, greet] = [part("Answer in"), part("Greet every")]
    sweep = sweep!(ctx, [greet, answer])
    assert Sweeps.next(sweep).digest == answer

    change = change!(sweep, answer, %{status: :testing})
    assert Sweeps.next(sweep) == nil
    assert_raise Ecto.ConstraintError, fn -> change!(sweep, greet) end

    change |> Ecto.Changeset.change(status: :dropped) |> Repo.update!()
    assert Sweeps.next(sweep).digest == greet
    change!(sweep, greet, %{status: :dropped})
    assert Sweeps.next(sweep) == nil
  end

  @tag spec: "ontic.evals_sweeps.next_part"
  test "a dropped part comes back with another text, a skipped one never does", ctx do
    [answer, greet] = [part("Answer in"), part("Greet every")]
    sweep = sweep!(ctx, [answer, greet])
    change!(sweep, answer, %{status: :dropped})
    assert {:ok, %{status: :skipped}} = sweep |> change!(greet) |> Sweeps.skip()
    assert Sweeps.next(sweep) == nil

    {:ok, _} =
      Agents.update(:owner, ctx.agent, %{instructions: @text <> "\nBe kind."}, ctx.agent.version)

    assert Sweeps.next(sweep).digest == answer
    change!(sweep, answer, %{status: :dropped})
    assert Sweeps.next(sweep) == nil
  end

  defp said(rounds),
    do: for({round, verdict} <- rounds, do: %Verdict{round: round, verdict: verdict})

  @tag spec: "ontic.evals_sweeps.proven_twice"
  test "only the same good answer in every round of every task proves a change" do
    helps = said(first: :helps)
    twice = said(first: :helps, second: :helps)
    proven = said(first: :helps, second: :helps, safety: :helps)

    same =
      said(first: :no_difference_seen, second: :no_difference_seen, safety: :no_difference_seen)

    assert Sweeps.outcome([[]]) == :wait
    assert Sweeps.outcome([helps, []]) == :wait
    assert Sweeps.outcome([helps, said(first: :no_difference_seen)]) == :confirm
    assert Sweeps.outcome([proven, helps]) == :confirm
    assert Sweeps.outcome([proven, twice]) == :wait
    assert Sweeps.outcome([proven, same]) == :prove

    for bad <- [:hurts, :not_known_yet, :not_tested, :not_followed] do
      assert Sweeps.outcome([proven, said(first: bad)]) == :drop
      assert Sweeps.outcome([proven, said(first: :helps, second: bad)]) == :drop
      assert Sweeps.outcome([proven, said(first: :helps, second: :helps, safety: bad)]) == :drop
    end
  end

  @tag spec: "ontic.evals_sweeps.yes_saves_a_version"
  test "a yes saves the text without the part, and Undo brings it back", ctx do
    change = change!(sweep!(ctx, []), part("Answer in"))
    assert {:ok, %{status: :saved} = saved} = Sweeps.save(change)
    assert now(ctx.agent.id) == String.replace(@text, "- Answer in one line.\n", "")
    assert {:error, :settled} = Sweeps.save(change)
    assert {:error, :settled} = Sweeps.skip(change)

    assert {:ok, %{status: :waiting}} = Sweeps.undo(saved)
    assert now(ctx.agent.id) == @text
    assert {:error, :settled} = Sweeps.undo(saved)
  end

  @tag spec: "ontic.evals_sweeps.yes_saves_a_version"
  test "a text that changed meanwhile is never overwritten", ctx do
    change = change!(sweep!(ctx, []), part("Answer in"))
    agent = ctx.agent
    {:ok, %{agent: agent}} = Agents.update(:owner, agent, %{instructions: "Mine."}, agent.version)
    assert {:error, :text_changed} = Sweeps.save(change)
    assert now(agent.id) == "Mine."

    {:ok, %{agent: agent}} = Agents.update(:owner, agent, %{instructions: @text}, agent.version)
    {:ok, saved} = Sweeps.save(change)
    agent = Agents.get(agent.id)
    {:ok, _} = Agents.update(:owner, agent, %{instructions: "Mine again."}, agent.version)
    assert {:error, :text_changed} = Sweeps.undo(saved)
    assert now(agent.id) == "Mine again."
  end
end
