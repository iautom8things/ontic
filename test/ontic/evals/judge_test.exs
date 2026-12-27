defmodule Ontic.Evals.JudgeTest do
  # The judge on an invented model: the exam on the known pairs, what a judge
  # may see, and when it is silent.
  use Ontic.DataCase, async: true

  @moduletag :evals

  alias Ontic.Evals.Judge
  alias Ontic.Evals.Judge.{Exam, Prompt}
  alias Ontic.House.Runner

  @judge %{harness: :claude, model: "invented", profile: "work"}
  @question %{question: "Which day is the fair?", a: "Sunday", b: "Monday"}

  # An invented model. `choose` gets the decoded input and names "first",
  # "second" or "same", or gives the whole result of the run.
  defp model(choose, version \\ "invented-1") do
    test = self()

    Ontic.TestEnv.put(Judge,
      runner: fn pick, system, input ->
        send(test, {:asked, pick, system, input})

        case choose.(Jason.decode!(input)) do
          better when is_binary(better) ->
            text = Jason.encode!(%{better: better, why: "The #{better} one."})
            {:ok, %{text: text, usage: %{}, model: version}}

          result ->
            result
        end
      end
    )
  end

  # Knows the better answer of every pair but those in `wrong`.
  defp knows(wrong \\ []) do
    better = for pair <- Prompt.pairs(), pair.name not in wrong, do: pair.better
    fn input -> if input["first"] in better, do: "first", else: "second" end
  end

  # The first `n` pairs, which the model then gets wrong in one order.
  defp names(n), do: Prompt.pairs() |> Enum.take(n) |> Enum.map(& &1.name)

  defp passed!(judge) do
    model(knows())
    {:ok, exam} = Judge.examine(judge)
    exam
  end

  defp asked(found \\ []) do
    receive do
      {:asked, _pick, _system, input} -> asked([input | found])
    after
      0 -> found
    end
  end

  describe "the known pairs" do
    @tag spec: "ontic.evals_judge.exam"
    test "are 20, with the better answer longer in half of them" do
      pairs = Prompt.pairs()
      assert length(pairs) == 20
      assert length(Enum.uniq_by(pairs, & &1.name)) == 20

      assert Enum.count(pairs, &(String.length(&1.better) > String.length(&1.worse))) == 10
    end
  end

  describe "examine/1" do
    @tag spec: "ontic.evals_judge.exam"
    test "18 right pass and 17 do not, and the last exam counts" do
      model(knows(names(2)))
      assert {:ok, %{right: 18, version: "invented-1"} = exam} = Judge.examine(@judge)
      assert exam.missed == names(2)
      assert exam.prompt == Prompt.id()
      assert Judge.passed?(@judge)
      assert length(asked()) == 40

      model(knows(names(3)))
      assert {:ok, %{right: 17}} = Judge.examine(@judge)
      refute Judge.passed?(@judge)
    end

    @tag spec: "ontic.evals_judge.exam"
    test "a judge that always takes the first answer gets none right" do
      model(fn _input -> "first" end)
      assert {:ok, %{right: 0}} = Judge.examine(@judge)
    end

    @tag spec: "ontic.evals_judge.exam"
    test "a run without an answer, or a version that changes midway, keeps no exam" do
      model(fn _input -> {:error, "The quota is used up."} end)
      assert {:error, "The quota is used up."} = Judge.examine(@judge)

      count = :counters.new(1, [])

      model(fn _input ->
        :counters.add(count, 1, 1)
        version = if :counters.get(count, 1) > 20, do: "invented-2", else: "invented-1"
        {:ok, %{text: "{}", usage: %{}, model: version}}
      end)

      assert {:error, "The model changed its version" <> _} = Judge.examine(@judge)
      assert Exam.last(@judge) == nil
    end
  end

  describe "explain/2" do
    @tag spec: "ontic.evals_judge.explains_only"
    test "gives the side both orders name, with its reason, model, version and prompt" do
      passed!(@judge)
      model(fn input -> if input["first"] == "Sunday", do: "first", else: "second" end)

      assert [%{lean: :a, why: "The first one.", silent: nil} = opinion] =
               Judge.explain([@judge], @question)

      assert %{harness: :claude, model: "invented", version: "invented-1"} = opinion
      assert opinion.prompt == Prompt.id()
    end

    @tag spec: "ontic.evals_judge.blind"
    test "shows both answers in both orders, with tools off and nothing else" do
      passed!(@judge)
      asked()
      model(fn _input -> "same" end)

      assert [%{lean: :same}] =
               Judge.explain([@judge], Map.put(@question, :names, ["old", "new"]))

      assert_received {:asked, %{restricted: true}, _system, _input}
      assert_received {:asked, %{restricted: true}, _system, _input}
      refute_received {:asked, _pick, _system, _input}

      assert Enum.map([:ab, :ba], &Jason.decode!(Prompt.input(@question, &1))) == [
               %{"question" => @question.question, "first" => "Sunday", "second" => "Monday"},
               %{"question" => @question.question, "first" => "Monday", "second" => "Sunday"}
             ]
    end

    @tag spec: "ontic.evals_judge.explains_only"
    test "an answer that changes with the order, cannot be read or never came is no opinion" do
      passed!(@judge)

      model(fn _input -> "first" end)
      assert [%{lean: nil, silent: :order}] = Judge.explain([@judge], @question)

      model(fn _input -> {:ok, %{text: "Sunday, I think", usage: %{}, model: "invented-1"}} end)
      assert [%{lean: nil, silent: :unreadable}] = Judge.explain([@judge], @question)

      model(fn _input -> {:error, "It is signed out."} end)

      assert [%{lean: nil, silent: :failed, note: "It is signed out."}] =
               Judge.explain([@judge], @question)
    end

    @tag spec: "ontic.evals_judge.exam"
    test "a judge that has not passed is not asked, and a new version has to pass again" do
      model(knows())
      assert [%{silent: :not_passed}] = Judge.explain([@judge], @question)
      assert asked() == []

      passed!(@judge)
      model(fn _input -> "same" end, "invented-2")

      assert [%{silent: :not_passed, lean: nil, version: "invented-2"}] =
               Judge.explain([@judge], @question)
    end

    @tag spec: "ontic.evals_judge.apart"
    test "each judge keeps its own opinion, and split?/1 tells when they differ" do
      other = %{harness: :codex, model: "imagined", profile: "work"}
      for judge <- [@judge, other], do: passed!(judge)

      sunday = Jason.encode!(%{better: "first", why: "Sunday."})
      monday = Jason.encode!(%{better: "second", why: "Monday."})

      Ontic.TestEnv.put(Judge,
        runner: fn pick, _system, input ->
          likes = if pick.harness == :claude, do: "Sunday", else: "Monday"
          text = if Jason.decode!(input)["first"] == likes, do: sunday, else: monday
          {:ok, %{text: text, usage: %{}, model: "invented-1"}}
        end
      )

      assert [%{harness: :claude, lean: :a}, %{harness: :codex, lean: :b}] =
               opinions = Judge.explain([@judge, other], @question)

      assert Judge.split?(opinions)
      refute Judge.split?(Enum.take(opinions, 1))
      refute Judge.split?([])
    end
  end

  describe "Ontic.House.Runner" do
    setup do
      Ontic.FakeHarness.setup()
      %{exe: Path.join(Ontic.TestTmp.dir!("judge"), "claude")}
    end

    defp program!(exe, script) do
      File.write!(exe, "#!/bin/sh\n" <> script)
      File.chmod!(exe, 0o755)
      Ontic.TestEnv.put(Ontic.Runtime.Executables, claude: exe)
    end

    @tag spec: "ontic.house.req.lean_runner"
    test "names the exact model that wrote the answer", %{exe: exe} do
      used = %{"small-1" => %{"outputTokens" => 2}, "large-7" => %{"outputTokens" => 90}}
      reply = %{is_error: false, result: "Sunday", usage: %{}, modelUsage: used}
      program!(exe, "cat > /dev/null\nprintf '%s' '#{Jason.encode!(reply)}'\n")

      assert {:ok, %{text: "Sunday", model: "large-7"}} = Runner.run(@judge, "system", "input")
    end

    @tag spec: "ontic.house.req.lean_runner"
    test "stops after the time the pick names", %{exe: exe} do
      program!(exe, "exec sleep 30\n")

      assert {:error, "it gave no answer within 1 seconds"} =
               Runner.run(Map.put(@judge, :timeout, 1_000), "system", "input")
    end
  end
end
