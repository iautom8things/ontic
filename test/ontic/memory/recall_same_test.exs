defmodule Ontic.Memory.RecallSameTest do
  # The answers of recall on made-up facts, recorded in the fixture before its words
  # were searched side by side. Some words stand in more facts than one search
  # returns, so what a search leaves out has to stay the same too.
  use Ontic.DataCase, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.ontology.req.recall"

  alias Ontic.{Memory, Projects}

  @fixture "test/fixtures/memory/recall_answers.json"
  @words ~w(importer queue release invoice branch bucket report ticket window lamp mooring harbor)
  @rare ~w(zebra turbine gutter roof tarball anchor beacon fender)

  # The same numbers on every run and every release of Erlang.
  defp dice(seed), do: Stream.iterate(seed, &rem(&1 * 48_271, 2_147_483_647))

  defp pick(list, number), do: Enum.at(list, rem(div(number, 7), length(list)))

  setup do
    {:ok, birch} = Projects.create(:owner, %{name: "Birch", domain: :work})
    {:ok, cedar} = Projects.create(:owner, %{name: "Cedar", domain: :work})
    {:ok, home} = Projects.create(:owner, %{name: "Home", domain: :personal})

    places =
      [{birch, :work}, {birch, :work}, {cedar, :work}, {home, :personal}] ++
        [{nil, :work}, {nil, :personal}]

    for {numbers, n} <-
          dice(11) |> Stream.chunk_every(9) |> Stream.with_index(1) |> Enum.take(240) do
      {project, domain} = pick(places, hd(numbers))
      text = numbers |> Enum.take(-6) |> Enum.map_join(" ", &pick(@words ++ @words ++ @rare, &1))

      {:ok, _} =
        Memory.remember(pick([:owner, {:system, :test}], Enum.at(numbers, 1)), %{
          text: "Step #{n} #{domain} of the Lantern #{text}.",
          type: pick(["note", "decision", "rule", "trap"], Enum.at(numbers, 2)),
          project: project,
          domain: domain
        })
    end

    {:ok, birch: birch}
  end

  defp questions do
    for [size | numbers] <- dice(5) |> Stream.chunk_every(9) |> Enum.take(30) do
      words = numbers |> Enum.take(pick([1, 2, 3, 5, 8], size))

      "Which #{Enum.map_join(words, " ", &pick(@words ++ @rare ++ ~w(lantern lamps gone h-71), &1))}?"
    end
  end

  test "the same facts come in the same order, and no personal one reaches work", %{birch: birch} do
    answers =
      for question <- questions(), scope <- [:work, :personal], project <- [birch, nil] do
        {fit, lines} = Memory.recall(question, as: {:agent, scope}, project: project)
        said = Enum.map(lines, & &1.sentence)
        if scope == :work, do: refute(Enum.any?(said, &(&1 =~ ~r/Step \d+ personal/)))

        steps =
          for text <- said,
              do: ~r/Step (\d+)/ |> Regex.run(text) |> List.last() |> String.to_integer()

        [question, "#{scope} #{project && project.slug}", "#{fit}", steps]
      end

    assert Enum.any?(answers, fn [_, _, fit, _] -> fit == "fits" end)
    assert answers == @fixture |> File.read!() |> Jason.decode!()
  end
end
