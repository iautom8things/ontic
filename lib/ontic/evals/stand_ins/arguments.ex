defmodule Ontic.Evals.StandIns.Arguments do
  @moduledoc """
  What a stand-in says to arguments the real tool would refuse, in the real tool's words
  (ontic.evals.stand_ins). It reads the arguments and nothing else, so it can't know whether a
  named project, agent or ticket exists. A scenario says that.
  """

  import Ontic.Tools.Schema, only: [integer: 2, optional: 2, required: 2, time: 2]

  alias Ontic.Ontology.DecisionAsk

  @promise %{
    "wake_trigger" => ~w(worker_done pr_event decision_answered watch manual),
    "status" => ~w(open blocked)
  }
  @resolve %{"status" => ~w(done cancelled blocked open)}

  @doc ":ok, or the error an agent gets for `args` to `tool`, whose input is `schema`."
  @spec check(String.t(), map(), map()) :: :ok | {:error, String.t()}
  def check(tool, schema, args) do
    with :ok <- own(tool, args), do: all(schema["required"] || [], &given(args, schema, &1))
  end

  defp given(args, schema, key) do
    case get_in(schema, ["properties", key, "type"]) do
      type when type in ["string", nil] -> with {:ok, _} <- required(args, key), do: :ok
      "integer" -> if integer(args, key), do: :ok, else: {:error, "#{key} is required."}
      _other -> if args[key] in [nil, []], do: {:error, "#{key} is required."}, else: :ok
    end
  end

  # What a tool looks at besides what its schema requires, or in another order.
  defp own("messages.send", args), do: all(~w(text to), &text(args, &1))
  defp own("messages.reply", args), do: text(args, "text")

  defp own("workers.start", args) do
    case {optional(args, "ticket_ref"), optional(args, "prompt")} do
      {nil, nil} ->
        {:error, "Pass ticket_ref for a bw ticket, or prompt for an ad-hoc brief."}

      {ref, prompt} when nil not in [ref, prompt] ->
        {:error, "Pass ticket_ref or prompt, not both."}

      _one ->
        :ok
    end
  end

  defp own("thread.open", args) do
    if optional(args, "project"),
      do: :ok,
      else:
        {:error,
         "project is required: a thread runs on a project's PM. For a one-off check with no project, use helpers.ask."}
  end

  defp own("helpers.ask", args) do
    with :ok <- text(args, "brief"),
         :ok <-
           if(is_binary(args["topic"] || ""), do: :ok, else: {:error, "topic must be a string."}),
         do: harness(args["harness"])
  end

  defp own("helpers.council", args) do
    with :ok <- all(~w(topic brief), &text(args, &1)), do: members(args["members"])
  end

  defp own("decisions.ask", args) do
    with :ok <- all(~w(topic question), &text(args, &1)),
         {:ok, _options} <- DecisionAsk.normalize_options(args["options"]),
         do: :ok
  end

  defp own("commitments.track", args) do
    with {:ok, _summary} <- required(args, "summary"),
         {:ok, _due_at} <- time(args, "due_at"),
         do: all(~w(wake_trigger status), &one_of(args, &1, @promise[&1]))
  end

  defp own("commitments.resolve", args) do
    with {:ok, _id} <- required(args, "id"), do: one_of(args, "status", @resolve["status"])
  end

  defp own("remember", args) do
    with :ok <- all(~w(sentence kind why), &text(args, &1)),
         do: sentence(squish(args["sentence"]), squish(args["why"]), String.trim(args["kind"]))
  end

  defp own("watches.create", args) do
    with :ok <- text(args, "label"), do: timing(watch_kind(args), args)
  end

  defp own("watches.check_in", %{"result" => result}) when result in ["changed", "quiet"], do: :ok
  defp own("watches.check_in", _args), do: {:error, "Report changed or quiet."}
  defp own(_tool, _args), do: :ok

  defp harness(nil), do: {:error, "harness is required: claude, codex, antigravity or grok."}

  defp harness(name) when is_binary(name) do
    if String.downcase(String.trim(name)) in Enum.map(
         Ontic.Harness.Models.harnesses(),
         &to_string/1
       ),
       do: :ok,
       else: {:error, "harness must be claude, codex, antigravity or grok."}
  end

  defp harness(_name), do: harness(nil)

  defp members(members) do
    most = Ontic.Helpers.council_max()

    if is_list(members) and length(members) in 2..most//1 do
      members
      |> Enum.with_index(1)
      |> all(fn {member, n} ->
        with {:error, why} <- harness(is_map(member) && (member["harness"] || nil)),
             do: {:error, "Member #{n}: #{why}"}
      end)
    else
      {:error, "members must name 2 to #{most} agents."}
    end
  end

  defp sentence(text, why, kind) do
    cond do
      String.length(text) > 1_000 ->
        {:error, "Keep it to one sentence of at most 1000 characters."}

      String.length(why) > 200 ->
        {:error, "Keep why to at most 200 characters."}

      kind not in ["note" | Ontic.Memory.types()] ->
        {:error, "It is one of decision, rule or trap."}

      true ->
        :ok
    end
  end

  defp watch_kind(args),
    do:
      optional(args, "kind") ||
        if(integer(args, "interval_seconds"), do: "interval", else: "timer")

  defp timing("timer", args) do
    if (integer(args, "delay_seconds") || 0) >= 1,
      do: :ok,
      else: {:error, "A timer needs delay_seconds, a positive number of seconds."}
  end

  defp timing("interval", args) do
    least = Ontic.Watches.Governance.min_interval()

    if (integer(args, "interval_seconds") || 0) >= least,
      do: :ok,
      else: {:error, "An interval watch needs interval_seconds of #{least} or more."}
  end

  defp timing(_kind, _args), do: {:error, "kind must be timer or interval."}

  defp one_of(args, key, words) do
    if args[key] in [nil | words],
      do: :ok,
      else: {:error, "#{key} must be one of #{words |> Enum.sort() |> Enum.join(", ")}."}
  end

  # These tools say the same for a missing text and for one of another type.
  defp text(args, key),
    do: if(optional(args, key), do: :ok, else: {:error, "#{key} is required."})

  defp squish(text), do: text |> String.split() |> Enum.join(" ")

  defp all(items, check) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case check.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
