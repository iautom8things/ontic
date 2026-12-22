defmodule Ontic.Bw.GitEnv do
  @moduledoc false

  # exec-port can have an older environment than the VM. Start from an
  # empty environment so Git overrides from either process cannot survive.
  def for_exec(overrides \\ []) do
    env =
      System.get_env()
      |> Map.merge(Map.new(overrides))
      |> Enum.reject(fn {key, value} -> String.starts_with?(key, "GIT_") or value == false end)

    [:clear, {"GIT_TERMINAL_PROMPT", "0"} | env]
  end
end
