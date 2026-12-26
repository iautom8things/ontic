defmodule OnticWeb.CommandRoutineLive do
  @moduledoc """
  /schedules/commands/:id (ontic.command_routines.req.page): a command routine, its
  runs and the log of the picked one, `?run=` or else the newest.
  """
  use OnticWeb, :live_view

  @impl Phoenix.LiveView
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div id="command-routine"></div>
    """
  end
end
