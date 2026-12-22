defmodule Ontic.Backfill.Headroom do
  @moduledoc """
  Whether the extractor's profile has room for the backfill's turns, from
  `agent-usage --tool <harness> --profile <profile> --headroom --json`
  (ontic.backfill.quota_retries_one_item). The start job asks it for the
  runtime `Ontic.Backfill.extractor_runtime/1` picks for the run's project:
  the work profile for a work project, a personal profile for a personal
  one. agent-usage prints the profile's
  row: a left_percent above zero with state ok is headroom, and anything
  else waits until the row's `ends_at`. A run that cannot read agent-usage
  starts anyway; a turn that then meets the quota waits on its own.

  This module is the default implementation of its own behaviour; a test
  swaps it through `config :ontic, Ontic.Backfill, headroom: module`.
  Options, over `config :ontic, Ontic.Backfill.Headroom`: `:bin` (default
  `agent-usage`, found on the PATH `:env` gives), `:env` and
  `:timeout` (milliseconds, default 15 seconds).
  """

  @callback check(harness :: atom(), profile :: String.t()) ::
              :ok | {:wait, DateTime.t()} | {:error, String.t()}

  @behaviour __MODULE__

  @doc "The configured implementation."
  @spec impl() :: module()
  def impl,
    do: Keyword.get(Ontic.Env.get(Ontic.Backfill, []), :headroom, __MODULE__)

  @impl Ontic.Backfill.Headroom
  def check(harness, profile) do
    opts = Ontic.Env.get(__MODULE__, [])

    with {:ok, output} <- run(harness, profile, opts),
         {:ok, row} <- decode(output) do
      verdict(row, to_string(profile))
    end
  end

  defp run(harness, profile, opts) do
    env = Keyword.get(opts, :env, [])
    bin = Keyword.get(opts, :bin, "agent-usage")
    timeout = Keyword.get(opts, :timeout, to_timeout(second: 15))

    args = ["--tool", to_string(harness), "--profile", to_string(profile), "--headroom", "--json"]

    case Ontic.Usage.command(bin, args, env, timeout) do
      {:error, "agent-usage printed output that is not JSON"} ->
        {:error, "agent-usage printed no headroom row"}

      result ->
        result
    end
  end

  defp decode(output) do
    case Jason.decode(output) do
      {:ok, %{} = row} -> {:ok, row}
      {:ok, [%{} = row | _]} -> {:ok, row}
      _ -> {:error, "agent-usage printed no headroom row"}
    end
  end

  defp verdict(%{"profile" => profile} = row, profile) do
    left = row["left_percent"]

    if row["state"] == "ok" and is_number(left) and left > 0 do
      :ok
    else
      case DateTime.from_iso8601(to_string(row["ends_at"])) do
        {:ok, at, _offset} -> {:wait, Ontic.Backfill.Records.usec(at)}
        _ -> {:error, "agent-usage reports no room and no reset time for #{profile}"}
      end
    end
  end

  defp verdict(_row, profile), do: {:error, "agent-usage printed no row for #{profile}"}
end
