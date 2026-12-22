defmodule OnticWeb.RailProbeLive do
  @moduledoc """
  A page that holds the rail alone, so a test can count what the rail
  reads while the page around it moves: `{:put, assigns}` changes the
  current place and the waiting count.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [rail: 1]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket), do: {:ok, assign(socket, nav_active: :look, waiting: 0)}

  @impl Phoenix.LiveView
  def handle_info({:put, assigns}, socket), do: {:noreply, assign(socket, assigns)}

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <.rail nav_active={@nav_active} waiting={@waiting} />
    """
  end
end
