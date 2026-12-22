defmodule OnticWeb.PageBudget do
  @moduledoc """
  Measures one LiveView test phase at a time. Mount measures through async
  completion. HTML and element counts describe the settled connected page.
  Action bytes include both unsolicited diffs and diffs in event replies.
  """

  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest, only: [live: 1, render_async: 2]

  alias Phoenix.Socket.{Message, Reply, V2.JSONSerializer}

  @endpoint OnticWeb.Endpoint
  @query [:ontic, :repo, :query]
  @render_start [:phoenix, :live_view, :render, :start]
  @render_stop [:phoenix, :live_view, :render, :stop]
  @render_exception [:phoenix, :live_view, :render, :exception]
  @update_start [:phoenix, :live_component, :update, :start]
  @update_stop [:phoenix, :live_component, :update, :stop]
  @update_exception [:phoenix, :live_component, :update, :exception]

  def open(conn, path) do
    {conn, dead} = measure(:request, fn -> get(conn, path) end)

    {{view, html}, connected} =
      measure(:mount, fn ->
        {:ok, view, _html} = live(conn)
        {view, render_async(view, 15_000)}
      end)

    {view, %{dead: dead, connected: Map.merge(connected, page(view, html))}}
  end

  def action(view, fun) when is_function(fun, 0) do
    pid = view.pid
    1 = :erlang.trace(pid, true, [:send, {:tracer, self()}])

    {html, cost} =
      try do
        measure({:view, pid}, fn ->
          fun.()
          render_async(view, 15_000)
        end)
      after
        :erlang.trace(pid, false, [:send])
        delivered = :erlang.trace_delivered(pid)

        receive do
          {:trace_delivered, ^pid, ^delivered} -> :ok
        after
          5_000 -> raise "LiveView trace delivery timed out"
        end
      end

    cost
    |> Map.merge(page(view, html))
    |> Map.put(:diff_bytes, diff_bytes(pid, 0))
  end

  defp page(view, html) do
    %{socket: %{assigns: assigns}} = :sys.get_state(view.pid)

    %{
      html_bytes: byte_size(html),
      main_nodes: html |> LazyHTML.from_fragment() |> LazyHTML.query("#main *") |> Enum.count(),
      assign_bytes: :erlang.external_size(assigns)
    }
  end

  defp measure(scope, fun) do
    owner = self()
    ref = make_ref()

    :ok =
      :telemetry.attach_many(
        ref,
        [
          @query,
          @render_start,
          @render_stop,
          @render_exception,
          @update_start,
          @update_stop,
          @update_exception
        ],
        &__MODULE__.record/4,
        {owner, ref, scope}
      )

    try do
      result = fun.()
      {result, collect(ref, %{sql: 0, tables: %{}, renders: 0, render_sql: 0})}
    after
      :telemetry.detach(ref)
    end
  end

  @doc false
  def record(event, _measurements, metadata, {owner, ref, scope}) do
    # ClientProxy puts the test pid in the channel's callers. LiveView's
    # async tasks inherit that caller chain from the channel.
    if in_scope?(scope, owner) do
      case event do
        @render_start ->
          Process.put({__MODULE__, ref}, true)

        @render_exception ->
          Process.delete({__MODULE__, ref})

        @render_stop ->
          Process.delete({__MODULE__, ref})
          send(owner, {ref, :render})

        @update_start ->
          Process.put({__MODULE__, ref, :update}, true)

        update_end when update_end in [@update_stop, @update_exception] ->
          Process.delete({__MODULE__, ref, :update})

        @query ->
          rendering? = Process.get({__MODULE__, ref}) && !Process.get({__MODULE__, ref, :update})
          in_render = if rendering?, do: 1, else: 0
          send(owner, {ref, {:query, tables(metadata), in_render}})
      end
    end
  end

  defp in_scope?(:request, owner), do: self() == owner
  defp in_scope?(:mount, owner), do: owner in Process.get(:"$callers", [])

  defp in_scope?({:view, pid}, _owner),
    do: self() == pid or pid in Process.get(:"$callers", [])

  # Postgres quotes Ecto's table names. Count a statement once per table,
  # including joins and subqueries, and count transactions only in the total.
  defp tables(%{query: query, source: source}) do
    matches =
      Regex.scan(~r/\b(?:FROM|JOIN|INTO|UPDATE|TRUNCATE)\s+(?:"[^"]+"\.)?"([^"]+)"/i, query,
        capture: :all_but_first
      )

    Enum.uniq(Enum.reject([source | List.flatten(matches)], &is_nil/1))
  end

  defp collect(ref, cost) do
    receive do
      {^ref, :render} ->
        collect(ref, %{cost | renders: cost.renders + 1})

      {^ref, {:query, tables, in_render}} ->
        counts = Enum.reduce(tables, cost.tables, &Map.update(&2, &1, 1, fn n -> n + 1 end))

        collect(ref, %{
          cost
          | sql: cost.sql + 1,
            tables: counts,
            render_sql: cost.render_sql + in_render
        })
    after
      0 -> cost
    end
  end

  defp diff_bytes(pid, bytes) do
    receive do
      {:trace, ^pid, :send, %Message{event: "diff"} = message, _} ->
        diff_bytes(pid, bytes + wire_bytes(message))

      {:trace, ^pid, :send, %Reply{payload: %{diff: _}} = reply, _} ->
        diff_bytes(pid, bytes + wire_bytes(reply))

      {:trace, ^pid, :send, _message, _} ->
        diff_bytes(pid, bytes)
    after
      0 -> bytes
    end
  end

  defp wire_bytes(message) do
    {:socket_push, :text, data} = JSONSerializer.encode!(message)
    IO.iodata_length(data)
  end
end
