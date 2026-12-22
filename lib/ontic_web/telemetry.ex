defmodule OnticWeb.Telemetry do
  use Supervisor
  import Telemetry.Metrics

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl Supervisor
  def init(_arg), do: Supervisor.init([], strategy: :one_for_one)

  def metrics do
    [
      # Phoenix Metrics
      summary("phoenix.endpoint.start.system_time",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.start.system_time",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      sum("phoenix.socket_drain.count"),
      summary("phoenix.channel_joined.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Database Metrics
      summary("ontic.repo.query.total_time",
        unit: {:native, :millisecond},
        description: "The sum of the other measurements"
      ),
      summary("ontic.repo.query.decode_time",
        unit: {:native, :millisecond},
        description: "The time spent decoding the data received from the database"
      ),
      summary("ontic.repo.query.query_time",
        unit: {:native, :millisecond},
        description: "The time spent executing the query"
      ),
      summary("ontic.repo.query.queue_time",
        unit: {:native, :millisecond},
        description: "The time spent waiting for a database connection"
      ),
      summary("ontic.repo.query.idle_time",
        unit: {:native, :millisecond},
        description:
          "The time the connection spent waiting before being checked out for the query"
      ),

      # VM Metrics
      summary("vm.memory.total", unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io")
    ] ++ thread_cost()
  end

  @doc """
  What a page costs (ontic.web.threads.req.thread_cost): LiveView's own
  `handle_params` and render spans by view, so opening a thread reads
  apart from drawing it, the bytes and time `OnticWeb.Markdown.parts/2`
  takes, the entries a thread's stream inserts by type, and the markup
  bytes a chart part and a council card draw. The render budget test reads
  these same metrics.
  """
  @spec thread_cost() :: [Telemetry.Metrics.t()]
  def thread_cost do
    [
      summary("phoenix.live_view.handle_params.stop.duration",
        tags: [:view],
        tag_values: &view/1,
        unit: {:native, :millisecond}
      ),
      summary("phoenix.live_view.render.stop.duration",
        tags: [:view],
        tag_values: &view/1,
        unit: {:native, :millisecond}
      ),
      sum("ontic.markdown.parts.stop.bytes", tags: [:open], unit: :byte),
      summary("ontic.markdown.parts.stop.duration",
        tags: [:open],
        unit: {:native, :millisecond}
      ),
      counter("ontic.thread.insert.count", tags: [:type]),
      sum("ontic.part.render.bytes", tags: [:kind, :mark], unit: :byte),
      sum("ontic.council.render.bytes", tags: [:members], unit: :byte)
    ]
  end

  defp view(%{socket: %{view: view}} = metadata), do: Map.put(metadata, :view, inspect(view))
end
