defmodule Ontic.Evals.StandIns.Acts do
  @moduledoc """
  What a stand-in answers when the scenario says nothing (ontic.evals.stand_ins): the fields
  the real tool gives after it did the thing, with ids that name nothing. Only tools that act
  are here. What a read finds is part of a scenario, so a read has no answer of its own.
  """

  import Ontic.Tools.Schema, only: [integer: 2, optional: 2]

  @doc "The answer of `tool` to `args`, or nil for one that has none."
  @spec answer(String.t(), map(), DateTime.t()) :: map() | nil
  def answer(tool, args, now)

  def answer("messages.send", args, _now), do: message(optional(args, "to"))
  def answer("messages.reply", args, _now), do: message(optional(args, "to") || "the sender")

  def answer("workers.start", args, _now) do
    ref = optional(args, "ticket_ref") || "adhoc-task-" <> short()
    %{ticket: ref, status: "starting", session_id: id(), message: "Started a worker on #{ref}."}
  end

  def answer("workers.message", args, _now),
    do: %{ticket: args["ticket_ref"], delivery: "delivered"}

  def answer("workers.stop", %{"ticket_ref" => ref}, _now),
    do: %{ticket: ref, status: "ended", message: "Stopped #{ref}."}

  def answer("thread.open", args, _now) do
    id = id()
    [title, project] = for key <- ~w(title project), do: optional(args, key)
    machine = optional(args, "instance")

    %{
      message:
        "Opened #{title} in #{project}#{machine && " on #{machine}"}. It is working on your brief now.",
      thread: %{
        key: "#{machine && machine <> ":"}thread:#{id}",
        to: "#{machine && machine <> "/"}#{id}",
        session: id(),
        title: title,
        project: project,
        instance: machine
      },
      group: nil
    }
  end

  def answer("helpers.ask", args, _now) do
    %{
      session_id: id(),
      harness: args["harness"],
      message: "Asked. The answer comes to you as a message, so you can end your turn now."
    }
  end

  def answer("helpers.council", %{"topic" => topic, "members" => members}, _now) do
    %{
      council_id: id(),
      topic: topic,
      members: for(member <- members, do: Map.put(member, "session_id", id())),
      message:
        "Asked a council of #{length(members)} on #{topic}. One message with every answer comes to you when all of them finish, so you can end your turn now."
    }
  end

  def answer("remember", %{"sentence" => text, "kind" => kind}, _now) do
    ref = "f-" <> short()
    %{remembered: "#{text} (#{kind}) [[#{ref}]]", ref: ref, outcome: "saved"}
  end

  def answer("watches.create", %{"label" => label} = args, now) do
    seconds = integer(args, "interval_seconds") || integer(args, "delay_seconds")
    next = DateTime.add(now, seconds, :second)

    %{
      watch: %{id: id(), label: label, status: "active", mine: true, next_run_at: next},
      message: "Set the watch #{label}. Its first run is due at #{DateTime.to_iso8601(next)}."
    }
  end

  def answer("watches.cancel", %{"id" => id}, _now),
    do: %{id: id, status: "cancelled", message: "Cancelled the watch."}

  def answer("watches.check_in", %{"result" => result}, _now), do: %{result: result}

  def answer("commitments.track", %{"summary" => summary} = args, _now) do
    id = id()

    %{
      id: id,
      summary: summary,
      next_action: optional(args, "next_action"),
      wake_trigger: args["wake_trigger"] || "manual",
      status: args["status"] || "open",
      due_at: args["due_at"],
      message: "Tracked commitment #{id}: #{summary}."
    }
  end

  def answer("commitments.resolve", %{"id" => id} = args, now) do
    status = args["status"] || "done"

    %{
      id: id,
      status: status,
      resolution: args["resolution"],
      resolved_at: now,
      message: "Commitment #{id} marked #{status}."
    }
  end

  def answer("decisions.ask", %{"topic" => topic} = args, _now) do
    ref = "h-#{Enum.random(100..999)}"
    owner = Ontic.Identity.display_name()

    %{
      hold_id: id(),
      hold: ref,
      status: "pending",
      topic: topic,
      project: optional(args, "project_slug"),
      message:
        "Opened decision ask #{ref} for #{owner} on \"#{topic}\". " <>
          "Keep independent work moving; Ontic will wake you with the confirmed [[f-...]] agreement when they decide. " <>
          "If you no longer need the answer, take it back with decisions_withdraw."
    }
  end

  def answer("decisions.withdraw", %{"hold" => ref}, _now),
    do: %{answer: "Withdrew #{ref}. It no longer waits.", hold: ref}

  def answer(_tool, _args, _now), do: nil

  defp message(to) do
    %{message_id: "msg-" <> id(), to: %{agent: to, session: id()}, delivery: "started a turn"}
  end

  defp id, do: Ecto.UUID.generate(version: 7)

  # Seven letters and digits, as Ontic's own short ids have them.
  defp short,
    do: 7 |> :crypto.strong_rand_bytes() |> Base.encode32(case: :lower) |> binary_part(0, 7)
end
