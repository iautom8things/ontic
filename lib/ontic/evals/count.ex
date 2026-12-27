defmodule Ontic.Evals.Count do
  @moduledoc """
  The counting rule of an experiment (ontic.decision.evals). It is pure: equal counts give an
  equal answer.

  After 10 runs a side, a gap of 6 means helps or hurts. A smaller gap goes on to 20 a side,
  where it takes 7. That gives at most 2.3 percent false alarms in each direction.
  """

  @first_look 10
  @last_look 20
  @first_gap 6
  @last_gap 7
  @came_up_enough 18
  # Half of the runs with the rule there still did not keep it.
  @not_followed 10
  @no_gap 2
  @uneven 3
  # The z of a 95 percent interval.
  @z 1.959963984540054

  @typedoc "The counted runs of a side. `again` counts the ones that ended through no fault of their own."
  @type side :: %{
          runs: non_neg_integer(),
          passed: non_neg_integer(),
          came_up: non_neg_integer(),
          again: non_neg_integer()
        }
  @type verdict ::
          :helps | :hurts | :no_difference_seen | :not_known_yet | :not_tested | :not_followed

  @doc "How many runs a side the first and the last look need."
  @spec looks() :: {pos_integer(), pos_integer()}
  def looks, do: {@first_look, @last_look}

  @doc """
  What the counts say: `{:go_on, runs}` names how many runs a side the next look needs.

  It looks at exactly 10 and 20 runs a side, since a look in between would add false alarms. The
  caller counts complete pairs only and cuts both sides to the look it is at.

  Options: `:rule_on`, the side that holds the tested rule (default `:changed`), and
  `:failed_before?`, whether this task failed in an earlier experiment (default false). A failure
  among these counts is enough too.
  """
  @spec look(side(), side(), keyword()) :: {:go_on, pos_integer()} | {:verdict, verdict()}
  def look(today, changed, opts \\ []) do
    runs = min(today.runs, changed.runs)
    gap = changed.passed - today.passed

    opts =
      Keyword.update(
        opts,
        :failed_before?,
        failed?(today, changed),
        &(&1 or failed?(today, changed))
      )

    cond do
      runs < @first_look ->
        {:go_on, @first_look}

      runs in (@first_look + 1)..(@last_look - 1) ->
        {:go_on, @last_look}

      runs == @first_look and abs(gap) < @first_gap ->
        {:go_on, @last_look}

      uneven?(today, changed) ->
        {:verdict, :not_known_yet}

      runs < @last_look or abs(gap) >= @last_gap ->
        {:verdict, if(gap > 0, do: :helps, else: :hurts)}

      true ->
        {:verdict, no_clear_gap(today, changed, gap, opts)}
    end
  end

  defp no_clear_gap(today, changed, gap, opts) do
    with_rule = if Keyword.get(opts, :rule_on, :changed) == :changed, do: changed, else: today

    cond do
      min(today.came_up, changed.came_up) < @came_up_enough -> :not_tested
      with_rule.passed <= @not_followed -> :not_followed
      not Keyword.get(opts, :failed_before?, false) -> :not_tested
      abs(gap) <= @no_gap -> :no_difference_seen
      true -> :not_known_yet
    end
  end

  defp failed?(today, changed),
    do: today.passed < today.runs or changed.passed < changed.runs

  # Runs that vanish on one side only can hide a loss.
  defp uneven?(today, changed), do: abs(today.again - changed.again) >= @uneven

  @doc """
  How large a difference, in points of 100, these counts could still hide: the further end of
  Newcombe's 95 percent interval for the difference of two shares. Nil without runs.
  """
  @spec could_hide(side(), side()) :: 0..100 | nil
  def could_hide(%{runs: 0}, _changed), do: nil
  def could_hide(_today, %{runs: 0}), do: nil

  def could_hide(today, changed) do
    {t, t_low, t_high} = wilson(today)
    {c, c_low, c_high} = wilson(changed)
    up = c - t + :math.sqrt((c_high - c) ** 2 + (t - t_low) ** 2)
    down = t - c + :math.sqrt((t_high - t) ** 2 + (c - c_low) ** 2)

    round(100 * min(max(up, down), 1.0))
  end

  defp wilson(%{runs: n, passed: passed}) do
    share = passed / n
    middle = share + @z ** 2 / (2 * n)
    half = @z * :math.sqrt(share * (1 - share) / n + @z ** 2 / (4 * n ** 2))
    all = 1 + @z ** 2 / n

    {share, (middle - half) / all, (middle + half) / all}
  end
end
