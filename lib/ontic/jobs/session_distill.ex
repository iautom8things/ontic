defmodule Ontic.Jobs.SessionDistill do
  @moduledoc """
  Oban worker on the `:house` queue that distills a rotated or ended session
  into a structured, secret-screened `Ontic.Context.Checkpoint` (summary,
  open loops, watch findings, and carried world-memory stats).

  Idempotent and safe when the session's transcript file is absent or
  unreadable: it falls back cleanly to durable world records.
  """
  use Oban.Worker,
    queue: :house,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:session_id],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Holds, Repo}
  alias Ontic.Context.{Checkpoint, Snapshot}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Conversations

  @doc "Enqueues asynchronous distillation for `session_id`."
  @spec enqueue(String.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(session_id, opts \\ []) when is_binary(session_id) do
    trigger = Keyword.get(opts, :trigger, :rotate)

    args =
      %{"session_id" => session_id, "trigger" => to_string(trigger)}
      |> then(fn map ->
        case opts[:checkpoint_id] do
          id when is_binary(id) -> Map.put(map, "checkpoint_id", id)
          _ -> map
        end
      end)

    args
    |> new()
    |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"session_id" => session_id} = args} = job) do
    case Repo.get(Session, session_id) do
      nil ->
        :ok

      %Session{} = session ->
        distill(session, args, job)
    end
  end

  defp distill(%Session{} = session, args, job) do
    snapshot = Snapshot.build(session)
    summary = transcript_summary(session)
    open_loops = extract_open_loops(session, snapshot)
    watch_findings = extract_watch_findings(snapshot)

    checkpoint_id =
      args["checkpoint_id"] ||
        case Checkpoint.latest_for_session(session.id) do
          %Checkpoint{id: id} -> id
          nil -> nil
        end

    attrs = [
      trigger: args["trigger"] || :rotate,
      checkpoint_id: checkpoint_id,
      summary: summary,
      open_loops: open_loops,
      watch_findings: watch_findings,
      carried_stats: snapshot.stats
    ]

    case Checkpoint.record(session, attrs) do
      {:ok, _checkpoint} ->
        :ok

      {:error, :secret_scan_unavailable} when job.attempt < job.max_attempts ->
        {:error, :secret_scan_unavailable}

      {:error, :secret_scan_unavailable} ->
        Logger.warning(
          "SessionDistill skipped free text for #{session.id}: secret screening unavailable"
        )

        _ =
          Checkpoint.record(session,
            trigger: args["trigger"] || :rotate,
            checkpoint_id: checkpoint_id,
            carried_stats: snapshot.stats
          )

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp transcript_summary(%Session{} = session) do
    work_only? = session.domain == :work

    case safe_read_transcript(session.id, work_only?) do
      {:ok, %{messages: messages}} when is_list(messages) and messages != [] ->
        cleaned =
          messages
          |> Enum.map(fn %{role: role, text: text} -> {role, sanitize_message(text)} end)
          |> Enum.reject(fn {_role, text} -> text == "" end)

        first_user =
          Enum.find_value(cleaned, fn
            {role, text} when role in ["user", :user] -> text
            _ -> nil
          end)

        last_user =
          cleaned
          |> Enum.reverse()
          |> Enum.find_value(fn
            {role, text} when role in ["user", :user] -> text
            _ -> nil
          end)

        last_assistant =
          cleaned
          |> Enum.reverse()
          |> Enum.find_value(fn
            {role, text} when role not in ["user", :user] -> text
            _ -> nil
          end)

        parts =
          [
            first_user && "Goal: #{clip(first_user, 300)}",
            last_user && last_user != first_user && "Latest request: #{clip(last_user, 300)}",
            last_assistant && "Latest reply: #{clip(last_assistant, 600)}"
          ]
          |> Enum.filter(&is_binary/1)

        case parts do
          [] -> nil
          lines -> Enum.join(lines, "\n")
        end

      _other ->
        nil
    end
  end

  defp safe_read_transcript(session_id, work_only?) do
    Conversations.read_session(session_id, work_only?, nil)
  rescue
    _ -> {:error, :unreadable}
  catch
    :exit, _ -> {:error, :unreadable}
  end

  defp extract_open_loops(%Session{} = session, snapshot) do
    reason = session.end_reason && Atom.to_string(session.end_reason)

    cut_turn =
      case Records.last_turn(session.id) do
        %{seq: seq, stop_reason: ^reason} when is_binary(reason) ->
          ["Turn #{seq} interrupted on #{reason}."]

        _ ->
          []
      end

    holds =
      Repo.all(
        from h in Hold,
          where: h.session_id == ^session.id,
          where: ^Hold.waiting(),
          order_by: [asc: h.n],
          select: struct(h, [:kind, :ref, :target, :payload])
      )
      |> Enum.map(fn %Hold{kind: kind, ref: ref} = hold ->
        target =
          if kind == :question,
            do: hold |> Holds.target_preview() |> sanitize_message(),
            else: sanitize_message(hold.target)

        "Waiting hold #{ref} (#{kind})#{if target != "", do: " on #{clip(target, 120)}", else: ""}"
      end)

    commitments =
      Enum.map(snapshot.commitments, fn
        %{kind: :ticket, ref: ref, summary: summary, status: status} ->
          "Commitment #{ref} (#{status}): #{clip(summary || "", 160)}"

        %{kind: :promise, summary: summary, status: status} ->
          "Promise (#{status}): #{clip(summary || "", 160)}"
      end)

    (cut_turn ++ holds ++ commitments)
    |> Enum.uniq()
    |> Enum.take(15)
  end

  defp extract_watch_findings(snapshot) do
    pr_lines =
      Enum.map(snapshot.pr_watches, fn w ->
        parts =
          [
            w.checks_state && "checks #{w.checks_state}",
            w.review_state && "review #{w.review_state}",
            w.mergeable == :conflicting && "merge conflict"
          ]
          |> Enum.filter(&is_binary/1)

        state = if parts == [], do: "active", else: Enum.join(parts, ", ")
        "PR #{w.repo_slug}##{w.pr_number}: #{state}"
      end)

    watch_lines =
      Enum.map(snapshot.watches, fn w ->
        detail = if w.last_finding, do: " (#{w.last_finding})", else: ""
        "#{w.label} [#{w.watch_kind}]#{detail}"
      end)

    (pr_lines ++ watch_lines)
    |> Enum.uniq()
    |> Enum.take(15)
  end

  defp sanitize_message(text) when is_binary(text) do
    text
    |> String.split("[tool result]", parts: 2)
    |> hd()
    |> Checkpoint.sanitize_text()
  end

  defp sanitize_message(_other), do: ""

  defp clip(text, max) when is_binary(text) do
    text
    |> Checkpoint.sanitize_text()
    |> Checkpoint.truncate(max)
  end
end
