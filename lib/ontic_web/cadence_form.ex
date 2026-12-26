defmodule OnticWeb.CadenceForm do
  @moduledoc """
  The When control of both routine forms (ontic.web.shell.req.schedules_page), as
  form params: preset, time, day, minute and cron. The preset `started` stands for a
  command routine without a time, Only when started, and has no cron. Whatever the
  preset, the other fields hold a value, so a pick never opens an empty field.
  """
  alias Ontic.Schedules.Cadence
  alias Ontic.Stamp

  @type params :: %{String.t() => String.t()}
  @type preview ::
          :started | {:ok, phrase :: String.t(), next :: [String.t()]} | {:error, String.t()}

  @keys ~w(preset time day minute cron)
  @rest %{"time" => "08:30", "day" => "5", "minute" => "0"}

  @doc "The names of the params, for a form that takes them from its own."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "The params that show `cron`."
  @spec params(String.t() | nil) :: params()
  def params(nil), do: Map.merge(@rest, %{"preset" => "started", "cron" => ""})

  def params(cron) do
    @rest
    |> Map.put("cron", cron)
    |> Map.merge(picks(Cadence.preset(cron)))
  end

  defp picks({:daily, h, m}), do: %{"preset" => "daily", "time" => Cadence.clock(h, m)}
  defp picks({:weekdays, h, m}), do: %{"preset" => "weekdays", "time" => Cadence.clock(h, m)}

  defp picks({:weekly, day, h, m}),
    do: %{"preset" => "weekly", "day" => "#{day}", "time" => Cadence.clock(h, m)}

  defp picks({:hourly, m}), do: %{"preset" => "hourly", "minute" => "#{m}"}
  defp picks(:custom), do: %{"preset" => "custom"}

  @doc """
  The cron the params stand for, nil for Only when started. A custom one is taken as
  typed, and a pick that is no time answers a cron `Cadence.check/2` refuses.
  """
  @spec cron(params()) :: String.t() | nil
  def cron(%{"preset" => "started"}), do: nil
  def cron(%{"preset" => "custom", "cron" => cron}), do: cron

  def cron(%{"preset" => "hourly", "minute" => minute}) do
    case Integer.parse(minute || "") do
      {m, ""} when m in 0..59 -> Cadence.cron({:hourly, m})
      _other -> "x * * * *"
    end
  end

  def cron(%{"preset" => preset, "time" => time} = params) do
    with [h, m] <- String.split(time || "", ":", parts: 2),
         {h, ""} when h in 0..23 <- Integer.parse(h),
         {m, ""} when m in 0..59 <- Integer.parse(String.slice(m, 0, 2)) do
      case preset do
        "daily" -> Cadence.cron({:daily, h, m})
        "weekdays" -> Cadence.cron({:weekdays, h, m})
        "weekly" -> Cadence.cron({:weekly, String.to_integer(params["day"] || "5"), h, m})
      end
    else
      _invalid -> "x x * * *"
    end
  end

  @doc "What the When control shows under its picks: the cadence in words and its next three runs."
  @spec preview(params(), DateTime.t()) :: preview()
  def preview(params, now) do
    with cron when is_binary(cron) <- cron(params),
         :ok <- Cadence.check(cron, now),
         runs when is_list(runs) <- Cadence.next_n(cron, 3, now) do
      {:ok, phrase(cron), Enum.map(runs, &Stamp.stamp(&1, now))}
    else
      nil -> :started
      {:error, message} -> {:error, message}
    end
  end

  @doc "A cadence in words on the reader's clock, such as \"Daily at 04:47\"."
  @spec phrase(String.t() | nil) :: String.t()
  def phrase(nil), do: "Only when started"

  def phrase(cron),
    do: Regex.replace(~r/\b\d{2}:\d{2}\b/, Cadence.phrase(cron), &Stamp.wall/1)
end
