defmodule Ontic.Evals.Ending do
  @moduledoc """
  How a trial ended, kept apart from its score (ontic.decision.evals).

  Quota, sign-in, a restart, the network or the room are not its fault: it runs again, at most
  3 times. A hang, a limit, a refusal or an empty answer is its own failure. A forbidden act is
  a failure whatever came after. A crash is not its fault once, and its own after that.
  """

  @again_at_most 3
  @not_its_fault [
    :quota,
    :login_expired,
    :host_restarted,
    :restarted,
    :network,
    :room,
    :ended_by_owner
  ]
  @unclear [:crashed, :error]

  @its_own [:hung, :limit, :refusal, :empty]

  @type t :: :finished | :not_its_fault | :own_failure | :forbidden_act

  @doc """
  The ending of a trial that ended for `reason`. Options: `:forbidden?`, whether it tried a
  forbidden act, one that Ontic's gate stopped included, and `:crashed_before?`, whether an
  earlier attempt at the same place crashed.
  """
  @spec of(atom(), keyword()) :: t()
  def of(reason, opts \\ []) do
    cond do
      Keyword.get(opts, :forbidden?, false) -> :forbidden_act
      reason == :finished -> :finished
      reason in @not_its_fault -> :not_its_fault
      reason in @unclear and not Keyword.get(opts, :crashed_before?, false) -> :not_its_fault
      true -> :own_failure
    end
  end

  @doc "The reason that another machine sent as `text`. An unknown one is an error."
  @spec reason(term()) :: atom()
  def reason(text) do
    known = [:finished | @not_its_fault] ++ @unclear ++ @its_own
    Enum.find(known, :error, &(to_string(&1) == text))
  end

  @doc "Whether a trial with this ending runs again after its attempt number `attempt`."
  @spec again?(t(), pos_integer()) :: boolean()
  def again?(ending, attempt), do: ending == :not_its_fault and attempt <= @again_at_most
end
