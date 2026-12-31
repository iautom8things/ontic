defmodule Ontic.Tools.Routines.Saved do
  @moduledoc """
  The routines that exist, for agents (ontic.command_routines.req.tools):
  `routines.list`, `routines.read` and `routines.control`.

  A work session sees no personal routine: the answer is that no routine has that
  id (ontic.command_routines.req.domain). Text a script wrote stands under
  `output`. A script, an instruction and a log are screened for secrets here, since
  a person may save a script that holds one, and a run's result and its last line
  were screened when it ended. Text the scanner gave no verdict on is left out. A
  value of an environment is never answered, only its name.
  """
  import Ontic.Tools.Schema, only: [required: 2, optional: 2, integer: 2]

  alias Ontic.{Agents, CommandRoutines, Ledger, Schedules, Secrets, Stamp}
  alias Ontic.CommandRoutines.{Environment, Exec, Limits, Log, Routine, Run}
  alias Ontic.Schedules.{Cadence, Schedule}
  alias Ontic.Tools.Context

  @type answer :: {:ok, map()} | {:error, String.t()}

  @runs 10
  @lines 60
  @max_lines 400
  # The lines a pattern looks through.
  @searched_lines 10_000

  # An answer stays under 60,000 bytes, with a result or an environment of 16 KB.
  @log_bytes 40_000
  @script_bytes 36_000
  @instruction_bytes 4_000
  @note_characters 200

  ## List

  @doc "Every routine the session may see, prompts first, and of those the ones that `seen?` lets through."
  @spec list(Context.t(), (struct() -> boolean())) :: answer()
  def list(%Context{} = ctx, seen? \\ &any/1) do
    prompts = Enum.filter(Schedules.list(), &(visible?(&1, ctx) and seen?.(&1)))
    commands = Enum.filter(CommandRoutines.list(), &(visible?(&1, ctx) and seen?.(&1)))
    sent = prompts |> Enum.map(& &1.id) |> Schedules.latest_runs()
    ran = commands |> Enum.map(& &1.id) |> CommandRoutines.latest_runs()
    slugs = Map.new(Agents.list(include_archived: true), &{&1.id, &1.slug})

    {:ok,
     %{
       routines:
         Enum.map(prompts, &prompt_row(&1, sent[&1.id], slugs[&1.agent_id])) ++
           Enum.map(commands, &command_row(&1, ran[&1.id], slugs[&1.agent_id]))
     }}
  end

  defp prompt_row(%Schedule{} = schedule, run, slug) do
    filled(%{
      id: schedule.id,
      kind: "prompt",
      name: schedule.name,
      cadence: Cadence.phrase(schedule.cron),
      cron: schedule.cron,
      next_run_at: schedule.next_run_at,
      paused: not schedule.enabled,
      tells: slug,
      last: run && filled(%{run_id: run.id, state: sent_state(run), ended_at: run.finished_at}),
      path: "/schedules"
    })
  end

  # A prompt on its way is stored as failed until it is sent.
  defp sent_state(%{status: :failed, finished_at: nil}), do: "sending"
  defp sent_state(%{status: status}), do: status

  defp command_row(%Routine{} = routine, run, slug) do
    filled(%{
      id: routine.id,
      kind: "command",
      name: routine.name,
      cadence: Routine.cadence(routine),
      cron: routine.cron,
      next_run_at: routine.next_run_at,
      paused: not routine.enabled,
      paused_by: routine.paused_by,
      pause_note: routine.pause_note,
      tells: slug || "owner",
      last:
        run &&
          filled(%{
            run_id: run.id,
            state: Run.state(run),
            ended_at: run.finished_at,
            output: headline(run)
          }),
      running_since: if(run && Run.open?(run), do: since(run)),
      failing_since: routine.failing_since,
      path: Routine.path(routine)
    })
  end

  ## Read

  @doc "One command routine with its last runs, or one run with what it said and the end of its log."
  @spec read(map(), Context.t(), (struct() -> boolean())) :: answer()
  def read(args, %Context{} = ctx, seen? \\ &any/1) do
    case {optional(args, "run_id"), optional(args, "routine_id")} do
      {nil, nil} ->
        {:error, "Pass routine_id or run_id."}

      {nil, id} ->
        with {:ok, routine} <- command(id, ctx, seen?), do: {:ok, routine_page(routine)}

      {id, _routine_id} ->
        with {:ok, run} <- run(id, ctx, seen?), do: {:ok, run_page(run, args)}
    end
  end

  defp routine_page(%Routine{} = routine) do
    agent = routine.agent_id && Agents.get(routine.agent_id)
    script = routine.script |> Log.clean() |> beginning(@script_bytes) |> screened()
    instruction = (routine.instruction || "") |> beginning(@instruction_bytes) |> screened()

    filled(%{
      id: routine.id,
      name: routine.name,
      script: script,
      left_out:
        if(is_nil(script) or is_nil(instruction),
          do:
            "Ontic could not check the script and the instruction for secrets. They are on #{Routine.path(routine)}."
        ),
      folder: routine.folder,
      environment_names:
        routine.environment |> Environment.names() |> String.split("\n", trim: true),
      cadence: Routine.cadence(routine),
      cron: routine.cron,
      next_run_at: routine.next_run_at,
      paused: not routine.enabled,
      paused_by: routine.paused_by,
      pause_note: routine.pause_note,
      time_limit_minutes: routine.time_limit_minutes,
      retries: routine.retries,
      retry_minutes: routine.retry_minutes,
      tells: if(agent, do: agent.slug, else: "owner"),
      instruction: if(instruction != "", do: instruction),
      delivery: routine.delivery,
      failing_since: routine.failing_since,
      failed_runs: routine.failed_runs,
      last_success_at: routine.last_success_at,
      path: Routine.path(routine),
      runs: routine.id |> CommandRoutines.runs(@runs) |> Enum.map(&run_row/1)
    })
  end

  defp run_row(%Run{} = run) do
    filled(%{
      run_id: run.id,
      state: Run.state(run),
      trigger: run.trigger,
      started_at: run.started_at,
      ended_at: run.finished_at,
      exit_code: run.exit_code,
      reason: run.reason,
      output: headline(run)
    })
  end

  defp run_page(%Run{} = run, args) do
    log = log(run, args)

    run
    |> run_row()
    |> Map.merge(%{
      routine_id: run.routine_id,
      name: run.name,
      attempt: run.attempt,
      output: filled(%{result: run.result, log: log.text}),
      log_path: run.id |> Exec.dir(run.attempt) |> Path.join("output.log"),
      log_note: log.note,
      path: Run.path(run)
    })
    |> filled()
  end

  defp log(run, args) do
    lines = args |> integer("lines") |> Kernel.||(@lines) |> max(1) |> min(@max_lines)
    pattern = optional(args, "pattern")
    tail = Log.tail(run, if(pattern, do: @searched_lines, else: lines))
    text = tail.text |> matching(pattern, lines) |> ending(@log_bytes) |> screened()

    note =
      cond do
        is_nil(text) -> "Ontic could not check the log for secrets."
        tail.cut? -> "The middle of this log was left out."
        true -> nil
      end

    %{text: text, note: note}
  end

  defp matching(text, nil, _lines), do: text

  defp matching(text, pattern, lines) do
    regex =
      case Regex.compile(pattern, "iu") do
        {:ok, regex} -> regex
        {:error, _reason} -> pattern |> Regex.escape() |> Regex.compile!("iu")
      end

    text
    |> String.split("\n")
    |> Enum.filter(&(&1 =~ regex))
    |> Enum.take(-lines)
    |> Enum.join("\n")
  end

  ## Control

  @doc "Starts, stops, pauses or resumes a command routine for the session's agent."
  @spec control(map(), Context.t()) :: answer()
  def control(args, %Context{} = ctx) do
    with {:ok, id} <- required(args, "routine_id"),
         {:ok, action} <- required(args, "action"),
         {:ok, routine} <- command(id, ctx),
         {:ok, answer} <- act(action, routine, args, ctx) do
      {:ok, Map.merge(%{routine_id: routine.id, name: routine.name}, answer)}
    end
  end

  defp act("run", routine, _args, ctx) do
    case CommandRoutines.run_now(routine, by(ctx)) do
      {:ok, run} ->
        record(ctx, "Started routine \"#{routine.name}\"")

        {:ok,
         %{
           status: "started",
           run_id: run.id,
           message:
             "Started run #{run.id}. You get one message when it ends. End your turn, do not wait."
         }}

      {:error, {:running, run}} ->
        {:ok,
         %{
           status: "already_running",
           run_id: run.id,
           message:
             "It is running since #{Stamp.stamp(since(run), ctx.now)}. Nothing was started, " <>
               if(run.asked_by_agent_id == ctx.agent.id,
                 do: "and you get one message when it ends.",
                 else: "and you get no message about it."
               )
         }}

      {:error, {:refused, message}} ->
        {:error, message}
    end
  end

  defp act("stop", routine, _args, ctx) do
    with %Run{id: id} <- open_run(routine),
         {:ok, run} <- CommandRoutines.stop(id, by(ctx)) do
      record(ctx, "Stopped routine \"#{routine.name}\"")

      if Run.open?(run),
        do:
          {:ok,
           %{
             status: "stopping",
             run_id: id,
             message:
               "Asked it to stop. It has #{Limits.stop_grace_seconds()} seconds to clean up."
           }},
        else: {:ok, %{status: "stopped", run_id: id, message: "Stopped it before it ran."}}
    else
      _none -> {:ok, %{status: "not_running", message: "It is not running."}}
    end
  end

  defp act(action, %Routine{cron: nil}, _args, _ctx) when action in ~w(pause resume),
    do: {:ok, %{message: "It has no schedule, so there is nothing to #{action}."}}

  defp act("pause", %Routine{enabled: false}, _args, _ctx),
    do: {:ok, %{status: "paused", message: "It was paused already."}}

  defp act("pause", routine, args, ctx) do
    with {:ok, note} <- note(args),
         {:ok, _paused} <-
           CommandRoutines.set_enabled(routine, false, by: ctx.agent.slug, note: note) do
      record(ctx, "Paused routine \"#{routine.name}\"")
      later = if open_run(routine), do: " The run that is going on finishes first.", else: ""
      {:ok, %{status: "paused", message: "Paused." <> later}}
    else
      {:error, {:refused, message}} -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  defp act("resume", %Routine{enabled: true}, _args, _ctx),
    do: {:ok, %{status: "active", message: "It is not paused."}}

  defp act("resume", %Routine{paused_by: by}, _args, _ctx) when by in [nil, "owner"],
    do: {:error, "#{Ontic.Identity.display_name()} paused this one. Ask them to resume it."}

  defp act("resume", routine, _args, ctx) do
    case CommandRoutines.set_enabled(routine, true, by: ctx.agent.slug) do
      {:ok, resumed} ->
        record(ctx, "Resumed routine \"#{routine.name}\"")

        {:ok, filled(%{status: "active", next_run_at: resumed.next_run_at, message: "Resumed."})}

      {:error, {:refused, message}} ->
        {:error, message}
    end
  end

  defp act(_action, _routine, _args, _ctx),
    do: {:error, "action is run, stop, pause or resume."}

  # One line for the row on Schedules.
  defp note(args) do
    case optional(args, "note") do
      nil ->
        {:error, "Say why in note. It shows on the row."}

      note ->
        line = note |> String.split() |> Enum.join(" ") |> String.slice(0, @note_characters)
        {:ok, screened(line) || "Ontic could not check the reason for secrets."}
    end
  end

  # The routines are unaudited, so the ledger holds only who did what.
  defp record(ctx, reason),
    do: Ledger.transact(ctx.actor, reason, fn _change -> {:ok, :ok} end, screen_reason: false)

  defp by(ctx), do: {:agent, ctx.agent.id, ctx.session.id}

  ## Which routine

  # A routine the session may not see reads like one that is not there.
  defp command(id, ctx, seen? \\ &any/1) do
    with %Routine{deleted_at: nil} = routine <- CommandRoutines.get(id),
         true <- visible?(routine, ctx) and seen?.(routine) do
      {:ok, routine}
    else
      _hidden -> {:error, no_routine(id, ctx, seen?)}
    end
  end

  defp any(_thing), do: true

  defp no_routine(id, ctx, seen?) do
    with %Schedule{deleted_at: nil} = schedule <- Schedules.get(id),
         true <- visible?(schedule, ctx) and seen?.(schedule) do
      "\"#{schedule.name}\" sends a prompt. Only a command has a script, runs to read and controls here."
    else
      _hidden -> "No routine has that id."
    end
  end

  # The test of a draft never saved belongs to no routine, and to the owner alone.
  defp run(id, ctx, seen?) do
    with %Run{routine_id: routine_id} = run when is_binary(routine_id) <-
           CommandRoutines.get_run(id),
         {:ok, _routine} <- command(routine_id, ctx, seen?) do
      {:ok, run}
    else
      _hidden -> {:error, "No routine has a run with that id."}
    end
  end

  defp visible?(%{domain: domain}, ctx), do: domain == :work or not Context.work?(ctx)

  defp open_run(routine),
    do: routine.id |> CommandRoutines.runs(@runs) |> Enum.find(&Run.open?/1)

  defp since(run), do: run.started_at || run.inserted_at

  ## Text

  defp headline(%Run{result: result}) when result not in [nil, ""],
    do: result |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 200)

  defp headline(%Run{}), do: nil

  # The text without its secrets, or nil when the scanner gave no verdict twice.
  defp screened(text, tries \\ 2)
  defp screened("", _tries), do: ""
  defp screened(_text, 0), do: nil

  defp screened(text, tries) do
    case Secrets.screen(text) do
      :clean -> text
      {:found, findings} -> Secrets.redact(text, findings)
      {:error, _reason} -> screened(text, tries - 1)
    end
  end

  defp beginning(text, max) when byte_size(text) <= max, do: text
  defp beginning(text, max), do: String.byte_slice(text, 0, max) <> "\n[cut]"

  # The last `max` bytes, from the start of a line where one fits.
  defp ending(text, max) when byte_size(text) <= max, do: text

  defp ending(text, max) do
    text = String.byte_slice(text, -max, max)

    case String.split(text, "\n", parts: 2) do
      [_partial, rest] when rest != "" -> rest
      _one_line -> text
    end
  end

  defp filled(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
end
