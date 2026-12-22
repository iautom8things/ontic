defmodule Ontic.Artifacts.Cache do
  @moduledoc """
  What the Artifacts pane fetched lately, in memory only: a page's source
  from Exoterm and the parts an older session showed. An entry lives two
  minutes, and the cache holds the newest 32. Only answers are kept, never
  an error, so Try again asks again.
  """
  use Agent

  @ttl_ms to_timeout(minute: 2)
  @max 32

  def start_link(_opts), do: Agent.start_link(fn -> [] end, name: __MODULE__)

  @doc "The `{:ok, value}` under `key`, or what `fun` answers, kept when it is one."
  @spec fetch(term(), (-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def fetch(key, fun) do
    now = System.monotonic_time(:millisecond)

    case Agent.get(__MODULE__, &List.keyfind(&1, key, 0)) do
      {^key, value, at} when now - at < @ttl_ms ->
        {:ok, value}

      _miss ->
        with {:ok, value} <- fun.() do
          Agent.update(__MODULE__, &keep(&1, {key, value, now}))
          {:ok, value}
        end
    end
  end

  defp keep(entries, {key, _value, now} = entry) do
    fresh = Enum.filter(entries, fn {k, _value, at} -> k != key and now - at < @ttl_ms end)
    Enum.take([entry | fresh], @max)
  end
end
