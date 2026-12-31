defmodule OnticWeb.LinkedJudges do
  @moduledoc """
  The judges that the owner asked on this machine from a linked one (ontic.studio.linked_judges).

  A judge is a model and takes minutes, longer than a request between two machines waits. So a tap
  starts them here and gets its answer at once, and the page asks again until they are done. One
  tap runs at a time, so one that arrives twice spends nothing more.
  """
  use Agent

  @typedoc "A pair of runs: the experiment, the task and the number of the pair."
  @type place :: {String.t(), String.t(), pos_integer()}

  @typedoc "all asks each judge that passed its test, and a judge's key tests that one."
  @type who :: String.t()

  @gone "The judges gave no answer. Ask again."

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(_opts), do: Agent.start_link(fn -> %{now: nil, last: nil} end, name: __MODULE__)

  @doc "Runs `fun` for `who` on the pair, unless judges are at work already."
  @spec start(place(), who(), (-> :ok | {:error, String.t()})) :: :ok | {:error, String.t()}
  def start(place, who, fun) do
    claimed =
      Agent.get_and_update(__MODULE__, fn
        %{now: nil} -> {:ok, %{now: {place, who}, last: nil}}
        %{now: {^place, ^who}} = same -> {:runs, same}
        busy -> {:busy, busy}
      end)

    case claimed do
      :ok ->
        {:ok, _pid} = Task.Supervisor.start_child(__MODULE__.Tasks, fn -> run(place, fun) end)
        :ok

      :runs ->
        :ok

      :busy ->
        {:error, "The judges there are at work on something else. Ask again in a few minutes."}
    end
  end

  defp run(place, fun) do
    refusal =
      try do
        with({:error, words} <- fun.(), do: words, else: (_ok -> nil))
      catch
        _kind, _reason -> @gone
      end

    Agent.update(__MODULE__, fn _now -> %{now: nil, last: refusal && {place, refusal}} end)
  end

  @doc "Who is asked about the pair now, and why the last tap on it came to nothing."
  @spec state(place()) :: %{asking: who() | nil, refusal: String.t() | nil}
  def state(place) do
    %{now: now, last: last} = Agent.get(__MODULE__, & &1)

    %{
      asking: with({^place, who} <- now, do: who, else: (_other -> nil)),
      refusal: with({^place, words} <- last, do: words, else: (_other -> nil))
    }
  end
end
