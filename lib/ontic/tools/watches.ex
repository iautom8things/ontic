defmodule Ontic.Tools.Watches do
  @moduledoc """
  The watches family (ontic.tools.watches): `watches.create`,
  `watches.list` and `watches.cancel`, served over /mcp to a session
  whose version grants them. A watch wakes the calling session's own chat,
  thread or worker later, through `Ontic.Watches`. Unlike a harness
  schedule, it outlives the session (ontic.runtime.floor.own_schedules_run).
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Agents, Messages, Operator, Watches}
  alias Ontic.Tools.Context
  alias Ontic.Tools.Status.Elsewhere
  alias Ontic.Watches.Watch

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "watches.create",
        "Ask Ontic to wake this session later, instead of a shell loop or your own scheduler (CronCreate, ScheduleWakeup, schedule, scheduler_create), which ends with the session. A timer runs once after delay_seconds. An interval runs every interval_seconds (15 or more), until cancelled or an optional max_runs or expires_in_seconds limit. Quiet backoff is opt-in (set backoff to true, 1.5x or 2x; default watches stay steady with no watches_check_in needed). Quota and daily limits can delay it. Each run arrives as a message that starts with Watch and names the label, even after this session ended: the newest session of your chat, thread or worker takes it, woken or resumed. A dedupe_key replaces your active watch with the same key. The label, stop condition and dedupe key are screened for secrets.",
        %{
          "kind" =>
            enum(
              ~w(timer interval),
              "Default: interval when interval_seconds is given, else timer."
            ),
          "label" => str("What the watch checks on. Each run names it."),
          "prompt" =>
            str(
              "Optional wake instruction delivered back to you verbatim when the watch fires so you resume with exact context."
            ),
          "reason" => str("Alias for prompt: why you are waking and what to check."),
          "delay_seconds" => int("For a timer: positive seconds until it runs."),
          "interval_seconds" =>
            int("For an interval: seconds before run 1 and between runs, 15 or more."),
          "max_runs" => int("For an interval: optional positive run limit."),
          "expires_in_seconds" =>
            int("For an interval: optional lifetime in seconds, longer than the interval."),
          "backoff" =>
            enum(
              ~w(none 1.5x 2x true false),
              "For an interval: opt-in backoff (none, 1.5x, 2x, or true/false; true enables 1.5x and quiet backoff), capped at max_interval_seconds. Default: none."
            ),
          "max_interval_seconds" =>
            int("The longest wait backoff reaches, 15 or more seconds. Default: 3600."),
          "stop_condition" =>
            str("When to stop, such as \"the PR merged\". Each run repeats it."),
          "dedupe_key" =>
            str("A key, up to 120 characters, that replaces your active watch with the same key.")
        },
        ["label"]
      ),
      tool(
        "watches.list",
        "The active watches, soonest first: label, kind, runs so far, the next run, when each expires, and whether it is yours. A read: it changes nothing. Name instance for those on another of #{Ontic.Identity.display_name()}'s machines.",
        %{"instance" => Elsewhere.instance()}
      ),
      tool(
        "watches.check_in",
        "For watches with backoff enabled, report whether this turn's wake saw a change. A change restores the configured interval; no report counts as quiet.",
        %{
          "result" => enum(~w(changed quiet), "Did anything change?"),
          "watch_id" =>
            str(
              "Optional watch id when checking in from a recovery turn or outside the watch's own turn."
            )
        },
        ["result"]
      ),
      tool(
        "watches.cancel",
        "Cancel one of your active watches by its id. It runs no more. Ontic Operator can cancel any watch it lists, and the agent that set it hears so.",
        %{"id" => str("The watch's id, from watches.create or watches.list.")},
        ["id"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("watches.create", args, %Context{} = ctx) do
    case Watches.create(ctx.session, args, ctx.now) do
      {:ok, %{hold: _}} = waiting ->
        waiting

      {:ok, watch} ->
        {:ok,
         %{
           watch: Watches.describe(watch, mine(ctx)),
           message:
             "Set the watch #{watch.label}. Its first run is due at #{DateTime.to_iso8601(watch.next_run_at)}."
         }}

      {:error, message} ->
        {:error, message}
    end
  end

  # A work session reads no personal watch (ontic.domains.req.scoped_reads).
  def call("watches.list", args, %Context{} = ctx) do
    Elsewhere.read("watches.list", args, ctx, "watches", fn ->
      mine = mine(ctx)
      {:ok, %{watches: Enum.map(listed(ctx), &Watches.describe(&1, mine))}}
    end)
  end

  def call("watches.check_in", args, %Context{} = ctx) do
    Ontic.Watches.Governance.check_in(ctx.session, args["result"], args["watch_id"])
  end

  def call("watches.cancel", args, %Context{} = ctx) do
    with {:ok, id} <- required(args, "id"),
         {:ok, watch, told} <- cancel(id, ctx) do
      {:ok,
       %{
         id: watch.id,
         status: "cancelled",
         message: "Cancelled the watch #{watch.label}.#{told}"
       }}
    end
  end

  # The Operator ends the watch of another agent too, when it may read it.
  defp cancel(id, ctx) do
    with {:error, _not_mine} = none <- Watches.cancel(ctx.session, id, ctx.now) do
      with true <- ctx.session.kind == :chat and Operator.operator?(ctx.agent),
           %Watch{} = watch <- Enum.find(listed(ctx), &(&1.id == id)),
           {:ok, _ended} <- Watches.cancel_by_owner(id, ctx.now) do
        {:ok, watch, tell(watch, ctx)}
      else
        _none -> none
      end
    else
      {:ok, watch} -> {:ok, watch, ""}
    end
  end

  # copy: agent
  defp tell(watch, ctx) do
    # The owner can have set it, and then it is not the agent's own.
    {whose, who} =
      if watch.created_by_agent_id,
        do: {"your watch", "The agent that set it"},
        else: {"the watch", "The agent it wakes"}

    text =
      "I cancelled #{whose} \"#{watch.label}\" (#{watch.id}). It runs no more, so nothing " <>
        "wakes you for it. If you still need it, set it again with watches.create."

    with "" <> _ = to <- reader(watch),
         {:ok, _sent} <- Messages.send(ctx, to, text, "messages.send") do
      " #{who} was told."
    else
      nil -> " Nobody was there to tell."
      {:error, why} -> " #{who} was not told: #{why}"
    end
  end

  defp reader(%Watch{target_type: :agent, target_id: id}),
    do: with(%{slug: slug} <- Agents.get(id), do: slug)

  defp reader(%Watch{target_id: id}), do: id

  defp listed(ctx),
    do: Watches.list(work_only: Context.work?(ctx), mine: mine(ctx), include_paused: true)

  defp mine(ctx) do
    case Watches.target(ctx.session) do
      {:ok, target} -> target
      {:error, _} -> nil
    end
  end
end
