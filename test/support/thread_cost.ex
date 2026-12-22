defmodule OnticWeb.ThreadCost do
  @moduledoc """
  What one thread page costs, read through `OnticWeb.Telemetry.thread_cost/0`,
  the metrics LiveDashboard shows (ontic.web.threads.req.thread_cost).

  `attach/0` reports each of those metrics' values, from any process, to
  the calling test. `take/1` folds what one page's process reported since
  the last take into entries inserted by type, markdown calls and bytes,
  renders and `handle_params` calls by view, and their milliseconds
  (`:ms`), which only a local run reads.

  `turns/1` is n stored turns of the ux-quiet repro's first turn, 14 tool
  calls and a 2.6 KB markdown reply each, and `reply!/2` that reply cut
  into n text deltas as a fake harness `!replay` file.
  """

  alias OnticWeb.UxqTurn

  @doc "Reports the thread cost metrics to the calling process until the test ends."
  def attach do
    id = {__MODULE__, make_ref()}
    metrics = OnticWeb.Telemetry.thread_cost()
    events = metrics |> Enum.map(& &1.event_name) |> Enum.uniq()
    config = %{to: self(), metrics: metrics}
    :ok = :telemetry.attach_many(id, events, &__MODULE__.handle_event/4, config)
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def handle_event(event, measurements, metadata, %{to: to, metrics: metrics}) do
    for %{event_name: ^event} = metric <- metrics, keep?(metric, metadata) do
      tags = metadata |> metric.tag_values.() |> Map.take(metric.tags)
      send(to, {__MODULE__, self(), metric.name, tags, measure(metric, measurements, metadata)})
    end
  end

  defp keep?(%{keep: nil}, _metadata), do: true
  defp keep?(%{keep: keep}, metadata), do: keep.(metadata)

  defp measure(%{measurement: fun}, measurements, _metadata) when is_function(fun, 1),
    do: fun.(measurements)

  defp measure(%{measurement: fun}, measurements, metadata) when is_function(fun, 2),
    do: fun.(measurements, metadata)

  defp measure(%{measurement: key}, measurements, _metadata), do: Map.fetch!(measurements, key)

  @doc """
  What `pid` reported since the last take, as `%{inserts: %{type => n},
  markdown: %{calls: n, bytes: n}, renders: %{view => n}, handle_params:
  %{view => n}, ms: %{handle_params: ms, render: ms, markdown: ms}}`.
  Reports from other processes are dropped.
  """
  def take(pid),
    do:
      drain(pid, %{
        inserts: %{},
        markdown: %{calls: 0, bytes: 0},
        parts: %{},
        councils: [],
        renders: %{},
        handle_params: %{},
        ms: %{handle_params: 0, render: 0, markdown: 0}
      })

  defp drain(pid, cost) do
    receive do
      {__MODULE__, ^pid, name, tags, value} -> drain(pid, add(cost, name, tags, value))
      {__MODULE__, _other, _name, _tags, _value} -> drain(pid, cost)
    after
      0 -> cost
    end
  end

  defp add(cost, [:ontic, :thread, :insert, :count], %{type: type}, _value),
    do: update_in(cost, [:inserts, type], &((&1 || 0) + 1))

  defp add(cost, [:ontic, :part, :render, :bytes], %{kind: :chart, mark: mark}, bytes),
    do: update_in(cost, [:parts, mark], fn values -> [bytes | values || []] end)

  defp add(cost, [:ontic, :council, :render, :bytes], _tags, bytes),
    do: %{cost | councils: [bytes | cost.councils]}

  defp add(cost, [:ontic, :markdown, :parts, :stop, :bytes], _tags, bytes),
    do: %{cost | markdown: %{calls: cost.markdown.calls + 1, bytes: cost.markdown.bytes + bytes}}

  defp add(cost, [:ontic, :markdown, :parts, :stop, :duration], _tags, ms),
    do: update_in(cost, [:ms, :markdown], &(&1 + ms))

  defp add(cost, [:phoenix, :live_view, :render, :stop, :duration], %{view: view}, ms),
    do:
      cost
      |> update_in([:renders, view], &((&1 || 0) + 1))
      |> update_in([:ms, :render], &(&1 + ms))

  defp add(cost, [:phoenix, :live_view, :handle_params, :stop, :duration], %{view: view}, ms),
    do:
      cost
      |> update_in([:handle_params, view], &((&1 || 0) + 1))
      |> update_in([:ms, :handle_params], &(&1 + ms))

  @doc """
  `n` turns as Claude's storage holds them: the ux-quiet repro's first
  turn, once per turn with its own message and call ids, ten minutes apart
  from Dec 1, 2026 14:00 UTC, so every turn falls on one past day.
  """
  def turns(n) do
    for i <- 1..n,
        message <- UxqTurn.messages(DateTime.add(~U[2026-12-01 14:00:00Z], (i - 1) * 600), 1) do
      tools = Enum.map(message.tools, &%{&1 | call_id: "b#{i}-" <> &1.call_id})
      %{message | message_id: "b#{i}-" <> message.message_id, tools: tools}
    end
  end

  def chart(mark, rows, color \\ false) do
    encoding = %{
      "x" => %{"field" => "Turn", "type" => "ordinal"},
      "y" => %{"field" => "Tokens", "type" => "quantitative"}
    }

    %{
      "kind" => "chart",
      "spec" => %{
        "title" => "Tokens per turn",
        "mark" => mark,
        "data" => %{"values" => rows},
        "encoding" =>
          if(color, do: Map.put(encoding, "color", %{"field" => "Model"}), else: encoding)
      }
    }
  end

  def points(count, series \\ 1) do
    for i <- 1..count, group <- 1..series do
      %{
        "Turn" => "Turn #{i}",
        "Tokens" => rem(i * 719, 1300) + group * 300,
        "Model" => "Model #{group}"
      }
    end
  end

  @doc "The repro's reply cut into `n` text deltas of message `id`, then its message_done, as a `!replay` file."
  def reply!(n, id) do
    graphemes = String.graphemes(UxqTurn.reply())
    len = length(graphemes)

    deltas =
      for i <- 0..(n - 1) do
        from = div(i * len, n)
        text = graphemes |> Enum.slice(from, div((i + 1) * len, n) - from) |> Enum.join()
        %{event: "text_delta", message_id: id, text: text}
      end

    path = Path.join(Ontic.TestTmp.dir!("thread-cost"), "reply.jsonl")
    lines = deltas ++ [%{event: "message_done", message_id: id}]
    File.write!(path, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
    path
  end
end
