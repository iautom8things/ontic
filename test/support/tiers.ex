defmodule Ontic.Tiers do
  @moduledoc """
  Runs the Makefile's test targets and mix test from a test, for the tier and
  host checks.
  """

  @probes "test/lint/probes"

  def probe(name), do: Path.join(@probes, "#{name}_probe.exs")

  @doc "Runs `make <target> VAR=value...`; returns {output, exit status}."
  def make(target, vars \\ []) do
    args = [target | Enum.map(vars, fn {k, v} -> "#{k}=#{v}" end)]
    System.cmd("make", ["--no-print-directory" | args], stderr_to_stdout: true)
  end

  @doc "Runs mix test with args; returns {output, exit status}."
  def mix_test(args, env \\ []) do
    System.cmd("mix", ["test" | args], stderr_to_stdout: true, env: env)
  end

  @doc "The probes that ran, sorted, as printed by the probe files."
  def ran(output) do
    ~r/probe ran: (\S+)/
    |> Regex.scan(output)
    |> Enum.map(fn [_, tier] -> tier end)
    |> Enum.sort()
  end

  @doc "The HOME each probe saw."
  def homes(output) do
    ~r/probe ran: \S+ HOME=(\S+)/ |> Regex.scan(output) |> Enum.map(fn [_, home] -> home end)
  end
end
