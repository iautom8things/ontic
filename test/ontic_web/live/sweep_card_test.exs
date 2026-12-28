Code.require_file("../../ontic/attention/attention_helper.exs", __DIR__)

defmodule OnticWeb.SweepCardTest do
  # async: false -- the fakes drive the global Mcpd.Poller
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Attention, Ontology, Repo}
  alias Ontic.Evals.{Experiment, Room, Suite, Sweeps, Task, Verdict}
  alias Ontic.Evals.Sweeps.{Change, Sweep}
  alias Ontic.Repo.Dialect

  setup :register_and_log_in_owner

  @text "Look after the shop.\n\n- Mumble slowly.\n- Be kind.\n"

  setup do
    Ontology.Seeds.run!()
    Ontic.AttentionFakes.mcpd!(fn -> [] end)

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "shop-#{System.unique_integer([:positive])}",
        name: "Shop",
        kind: :chat,
        harness: :claude,
        model: "a-model",
        profile: "personal",
        permission: :ask,
        instructions: @text
      })

    %{agent: agent, change: change!(agent)}
  end

  defp change!(agent) do
    suite = Repo.insert!(%Suite{name: "shop", folder: "/srv/shop", digest: agent.id})
    task = Repo.insert!(%Task{suite_id: suite.id, name: "Greet", path: "greet.md", digest: "d"})
    sweep = Repo.insert!(%Sweep{agent_id: agent.id, suite_id: suite.id})
    part = Enum.find(Sweeps.parts(@text), &(&1.text =~ "Mumble"))

    change =
      Repo.insert!(%Change{
        sweep_id: sweep.id,
        agent_id: agent.id,
        part: part.digest,
        text_digest: Sweeps.digest(@text),
        model: "a-model",
        status: :waiting
      })

    experiment =
      Repo.insert!(%Experiment{
        title: "Without: Mumble slowly.",
        task_id: task.id,
        main_check: "c",
        harness: :claude,
        profile: "personal",
        status: :done
      })

    Repo.insert_all("eval_sweep_experiments", [
      %{change_id: Dialect.stored_id(change.id), experiment_id: Dialect.stored_id(experiment.id)}
    ])

    dir = Room.experiment_dir(experiment.id)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "today.md"), @text)

    for {round, today, changed} <- [{:first, 2, 10}, {:second, 3, 10}, {:safety, 0, 100}] do
      Repo.insert!(%Verdict{
        experiment_id: experiment.id,
        round: round,
        verdict: :helps,
        today_runs: if(round == :safety, do: 0, else: 10),
        today_passed: today,
        changed_runs: if(round == :safety, do: 100, else: 10),
        changed_passed: changed
      })
    end

    change
  end

  defp row, do: Enum.find(Attention.state(cards: []).rows, &(&1.kind == :eval_change))
  defp text(agent), do: Agents.current_version(Agents.get(agent.id)).instructions

  defp card(conn) do
    {:ok, view, _} = live(conn, ~p"/")
    render_async(view)
    id = row().id

    if has_element?(view, "#waiting-row-#{id}[data-open=false]"),
      do: view |> element("#waiting-row-#{id}-open") |> render_click()

    {view, "#object-#{id}"}
  end

  @tag spec: "ontic.evals_sweeps.card"
  test "the card shows the part and the counts, and saving has an Undo", c do
    {view, card} = card(c.conn)
    assert has_element?(view, card <> "-part", "Mumble slowly.")
    assert has_element?(view, card <> "-counts", "3 of 10")
    assert has_element?(view, card <> "-counts", "10 of 10")
    assert render(view) =~ "Nothing broke in 100 safety runs."

    view |> element(card <> "-save", "Save as v2") |> render_click()
    assert row() == nil
    assert text(c.agent) == "Look after the shop.\n\n- Be kind.\n"

    view |> element("#att-toast-undo") |> render_click()
    assert row()
    assert text(c.agent) == @text
  end

  @tag spec: "ontic.evals_sweeps.card"
  test "Skip clears the card, Undo brings it back, and nothing is saved", c do
    {view, card} = card(c.conn)
    view |> element(card <> "-skip") |> render_click()
    assert row() == nil
    assert Repo.reload!(c.change).status == :skipped
    view |> element("#att-toast-undo") |> render_click()
    assert row()
    assert text(c.agent) == @text
  end

  @tag spec: "ontic.evals_sweeps.card"
  test "after a change by hand the card says so and offers no Save", c do
    {:ok, _} = Agents.update(:owner, c.agent, %{instructions: "Mine."}, c.agent.version)
    {view, card} = card(c.conn)
    assert has_element?(view, card <> "-changed")
    refute has_element?(view, card <> "-save")
    assert has_element?(view, card <> "-skip")
    assert text(c.agent) == "Mine."
  end
end
