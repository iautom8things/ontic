defmodule Ontic.Evals.Runner do
  @moduledoc """
  What `Ontic.Jobs.EvalRun` does for one run (ontic.evals.run_in_eval_session):
  it asks the run's questions in its eval session one per turn, in order,
  each only after the previous turn ended, records each answer
  (`Ontic.Evals.record!/4`), marks the run done after the last one and
  closes the session, which ends as finished.

  Only refs served in the turn that answers count as citations
  (ontic.evals.citations_served_only), and neither the session's context
  block nor an earlier turn serves any, so each prompt asks the PM to look
  up in that turn every fact it cites.

  A session that ends before the last answer (quota, login_expired,
  crashed, hung, error, or host_restarted after an Ontic restart) fails the
  run with its reason, the quota's reset time and the question it stopped
  at, keeping the answers before it (ontic.evals.failed_run_retry). A
  failed run is never resumed: when the job runs a second time, after a
  restart or a crash of the job itself, it ends the session if it still
  lives and fails the run. Retry starts a new run.

  The attempt that asks holds a global name for the run while it drives
  it. Oban's Lifeline rescues a job by its age alone, so a long run can get
  a second attempt while the first still asks; that attempt finds the name
  held and leaves the run and its session alone.

  The runner subscribes to the session's topic, so it hears each turn's
  start, its report (`Ontic.Turns`) and its end, and reads the session row
  every `@check_ms` in case a broadcast went missing.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Evals, Repo, Runtime}
  alias Ontic.Evals.{Question, RehearsalQuestion, Run}
  alias Ontic.Sessions.{Session, Turn}

  @check_ms to_timeout(second: 30)
  @turn_ms to_timeout(minute: 60)

  @cite_note """
  Answer from what Ontic's tools return in this turn. Look up each fact you rely on now, even one you already saw in <ontic-context> or an earlier answer, and cite it with its [[f-...]] marker. A ref no tool returned in this turn does not count as a citation.
  """

  @doc """
  Runs attempt `attempt` of run `run_id`. Answers `:ok` whatever the run's
  outcome: the run row records it. Options: `:turn_ms`, the longest one
  question's turn may take before the session is ended as hung.
  """
  @spec perform(String.t(), pos_integer(), keyword()) :: :ok
  def perform(run_id, attempt \\ 1, opts \\ []) do
    case Repo.get(Run, run_id) do
      %Run{status: :running} = run ->
        cond do
          driven?(run) -> :ok
          attempt > 1 -> abandon(run)
          true -> drive(run, opts)
        end

      _done_or_gone ->
        :ok
    end
  end

  defp driver(run), do: {__MODULE__, run.id}

  # An earlier attempt still asks this run's questions.
  defp driven?(run), do: :global.whereis_name(driver(run)) != :undefined

  # A second attempt with no attempt still asking never resumes: the run
  # fails with the session's end reason, and the session ends if it still
  # lives.
  defp abandon(run) do
    case ended(run.session_id) do
      {reason, reset_at} ->
        Evals.fail!(run, reason, reset_at)

      nil ->
        Evals.fail!(run, :error)
        _ = Runtime.end_session(run.session_id, :error)
    end

    :ok
  end

  defp drive(run, opts) do
    case :global.register_name(driver(run), self()) do
      :yes ->
        topic = Runtime.topic(run.session_id)
        :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

        try do
          case ended(run.session_id) do
            nil -> ask(run, run.asking || 1, opts)
            {reason, reset_at} -> Evals.fail!(run, reason, reset_at)
          end
        after
          Phoenix.PubSub.unsubscribe(Ontic.PubSub, topic)
          :global.unregister_name(driver(run))
        end

      :no ->
        :ok
    end

    :ok
  end

  defp ask(run, position, opts) do
    case Enum.at(run.question_ids, position - 1) do
      nil ->
        Evals.done!(run)
        _ = Runtime.close(run.session_id)

      question_id ->
        run = if run.asking == position, do: run, else: Evals.asking!(run, position)
        message_id = "eval-#{run.id}-#{position}"

        with :ok <- put(run, message_id, @cite_note <> "\n" <> text(run, question_id)),
             {:ok, turn, refs} <- await(run.session_id, deadline(opts)) do
          Evals.record!(run, position, turn, refs)
          ask(run, position + 1, opts)
        else
          # The run fails before its session ends, so a reader that
          # reconciles in between never takes the end for the reason.
          :hung ->
            Evals.fail!(run, :hung)
            _ = Runtime.end_session(run.session_id, :hung)

          {:ended, reason, reset_at} ->
            Evals.fail!(run, reason, reset_at)
        end
    end
  end

  defp put(run, message_id, text) do
    case Runtime.send_message(run.session_id, message_id, text) do
      result when result in [:ok, :duplicate] -> :ok
      {:error, :not_live} -> ended_now(run.session_id)
    end
  end

  defp text(%Run{set: :acceptance}, id), do: Repo.get!(Question, id).text
  defp text(%Run{set: :rehearsal}, id), do: Repo.get!(RehearsalQuestion, id).text

  defp deadline(opts),
    do: System.monotonic_time(:millisecond) + Keyword.get(opts, :turn_ms, @turn_ms)

  # The turn starts (running or waiting on an ask), reports and ends
  # (idle), or the session ends. Answers the turn's seq and cited refs.
  defp await(id, deadline, started? \\ false, report \\ nil) do
    left = deadline - System.monotonic_time(:millisecond)

    receive do
      {:session, ^id, {:status, status}} when status in [:running, :waiting] ->
        await(id, deadline, true, report)

      {:session, ^id, {:turn_report, report}} ->
        await(id, deadline, true, report)

      {:session, ^id, {:status, :idle}} when started? ->
        answered(id, report)

      {:session, ^id, {:status, :ended}} ->
        ended_now(id)
    after
      min(max(left, 0), @check_ms) ->
        cond do
          ended(id) != nil ->
            ended_now(id)

          left <= 0 ->
            :hung

          true ->
            await(id, deadline, started?, report)
        end
    end
  end

  defp answered(_id, %{seq: seq, raw_cited: cited}), do: {:ok, seq, cited}

  defp answered(id, nil) do
    case Repo.one(
           from t in Turn,
             where: t.session_id == ^id,
             order_by: [desc: t.seq],
             limit: 1,
             select: {t.seq, t.cited_refs}
         ) do
      {seq, cited} -> {:ok, seq, cited || []}
      nil -> {:ok, 1, []}
    end
  end

  defp ended(id) do
    case Repo.get(Session, id) do
      %Session{status: :ended} = s -> {s.end_reason || :error, s.reset_at}
      nil -> {:error, nil}
      _live -> nil
    end
  end

  defp ended_now(id) do
    {reason, reset_at} = ended(id) || {:error, nil}
    {:ended, reason, reset_at}
  end
end
