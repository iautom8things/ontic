defmodule OnticWeb.CadenceForm do
  @moduledoc """
  The When control of both routine forms (ontic.web.shell.req.schedules_page), as
  form params: preset, time, day, minute and cron. The preset `started` stands for a
  command routine without a time, Only when started, and has no cron.
  """

  @doc "The params that show `cron`."
  @spec params(String.t() | nil) :: %{String.t() => String.t()}
  def params(nil), do: %{"preset" => "started", "cron" => ""}
  def params(cron), do: %{"preset" => "custom", "cron" => cron}

  @doc "The cron the params stand for, nil for Only when started."
  @spec cron(%{String.t() => String.t()}) :: String.t() | nil
  def cron(%{"preset" => "started"}), do: nil
  def cron(%{"cron" => cron}), do: cron
end
