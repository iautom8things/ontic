defmodule OnticWeb.ThreadLive.Usage do
  @moduledoc """
  Reads what the open thread used for Logs, Usage (ontic.web.threads.req.thread_usage): here or on
  the machine the thread is on, and then from each machine that has a helper or a worker of it.

  Such a machine is asked once for all of them (`GET /peer/v1/operator/thread_usage`). One that is away,
  or too old to say, leaves them in the report as not known.
  """
  alias Ontic.Fleet.Remote
  alias Ontic.Instances
  alias Ontic.Usage.Report
  alias OnticWeb.DomainFocus
  alias OnticWeb.Peer.Scope

  # As many as one request names.
  @most 50

  @doc """
  The report of `place` in `period`, or in the one it opens on with nil. Nil where nothing ran
  yet, and `:unknown` when its machine gave no answer.
  """
  @spec read(
          String.t() | {String.t(), String.t()},
          String.t() | nil,
          DateTime.t() | nil,
          DomainFocus.focus()
        ) :: Report.t() | nil | :unknown
  def read({machine, slug}, period, _began, focus) do
    case Remote.get_thread_usage(machine, slug, period) do
      {:ok, %{"usage" => nil}} ->
        nil

      {:ok, %{"usage" => json}} ->
        with(nil <- Report.from_json(json), do: :unknown) |> whole(focus)

      _older_or_away ->
        :unknown
    end
  end

  def read(key, period, began, focus) do
    key
    |> Report.read(period || Report.default_period(began), only: DomainFocus.wall(focus))
    |> whole(focus)
  end

  defp whole(%{away: [_ | _] = away, period: period} = report, focus) do
    away
    |> Enum.group_by(& &1.machine)
    |> Task.async_stream(
      fn {machine, asked} -> {machine, asked, answers(machine, asked, period, focus)} end,
      timeout: :infinity
    )
    |> Enum.reduce(report, fn {:ok, {machine, asked, answers}}, report ->
      Report.join(report, machine, asked, answers)
    end)
  end

  defp whole(report, _focus), do: report

  defp answers(machine, asked, period, focus) do
    keys = for %{kind: kind, id: id} <- asked, do: "#{kind}:#{id}"

    if machine == Instances.name() do
      wall = DomainFocus.wall(focus)
      for key <- keys, report = Report.read(key, period, only: wall), into: %{}, do: {key, report}
    else
      for some <- Enum.chunk_every(keys, @most),
          {key, json} <- asked(machine, some, period),
          report = Report.from_json(json),
          into: %{},
          do: {key, report}
    end
  end

  defp asked(machine, keys, period) do
    case Remote.get_usage(machine, keys, period) do
      {:ok, %{"usage" => %{} = usage}} -> usage
      _older_or_away -> []
    end
  end

  ## Over a link

  @doc "The period a link asked for, or the one that a thread which began at `began` opens on."
  @spec period(term(), DateTime.t() | nil) :: String.t()
  def period(asked, began),
    do: if(asked in Report.periods(), do: asked, else: Report.default_period(began))

  @doc "What a link that reads by `only` hears of the conversation `key`."
  @spec to_json(String.t(), String.t(), Scope.reach()) :: map()
  def to_json(key, period, only),
    do: %{"usage" => Report.read(key, period, only: only || :all, linked: true)}

  @doc "The same for some workers and helpers. One it may not know of is left out."
  @spec each_json([String.t()], String.t(), Scope.reach()) :: map()
  def each_json(keys, period, only) do
    usage =
      for key <- Enum.take(keys, @most),
          key?(key),
          report = to_json(key, period, only)["usage"],
          into: %{},
          do: {key, report}

    %{"usage" => usage}
  end

  defp key?("worker:" <> _ref), do: true
  defp key?("helper:" <> id), do: match?({:ok, _id}, Ecto.UUID.cast(id))
  defp key?(_another), do: false
end
