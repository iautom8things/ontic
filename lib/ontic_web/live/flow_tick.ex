defmodule OnticWeb.Live.FlowTick do
  @moduledoc """
  Redraws what running flow steps do at most once a second on a page, however
  many steps speak. The page passes the function that reads
  `Ontic.Flows.activity/1` into its assigns, and hands on `:flow_tick`.
  """
  import Phoenix.LiveView, only: [put_private: 3]

  alias Phoenix.LiveView.Socket

  @every to_timeout(second: 1)

  @doc "Takes `{:flow_activity, run_id}`: redraws now, or with the next tick."
  @spec activity(Socket.t(), (Socket.t() -> Socket.t())) :: Socket.t()
  def activity(socket, redraw) do
    if socket.private[:flow_tick] do
      put_private(socket, :flow_tick, :due)
    else
      Process.send_after(self(), :flow_tick, @every)
      socket |> put_private(:flow_tick, :drawn) |> redraw.()
    end
  end

  @doc "Takes `:flow_tick`: redraws when a step spoke since the last one."
  @spec tick(Socket.t(), (Socket.t() -> Socket.t())) :: Socket.t()
  def tick(socket, redraw) do
    due? = socket.private[:flow_tick] == :due
    socket = put_private(socket, :flow_tick, nil)
    if due?, do: activity(socket, redraw), else: socket
  end
end
