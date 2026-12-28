defmodule Ontic.Presence do
  @moduledoc """
  Whether the owner has Ontic open (ontic.runtime.session.req.presence):
  `connected?/0` is true while at least one signed-in LiveView page is
  connected, from any device, and false once the last one disconnects. A
  page with no one signed in, such as /login, never counts.

  It hooks LiveView's mount telemetry, so no page module changes: a
  connected mount with a signed-in scope registers its LiveView process in
  a duplicate-key Registry, and the entry goes when the process does.
  `Ontic.Application` starts the Registry and attaches the handler. D1's
  Sender relay reads it.
  """

  @registry __MODULE__.Registry
  @handler "ontic-presence"

  @doc false
  def child_spec(_arg), do: Registry.child_spec(keys: :duplicate, name: @registry)

  @doc "Attaches the mount telemetry handler."
  @spec attach() :: :ok | {:error, :already_exists}
  def attach do
    :telemetry.attach(
      @handler,
      [:phoenix, :live_view, :mount, :stop],
      &__MODULE__.handle_event/4,
      nil
    )
  end

  @doc "Whether a signed-in page is connected now."
  @spec connected?() :: boolean()
  def connected?, do: Registry.count(@registry) > 0

  @doc """
  Closes the connection of each signed-in page as a restart does, so the page keeps what
  is typed in it and connects again by itself.
  """
  @spec drain() :: :ok
  def drain do
    for {page, _} <- Registry.lookup(@registry, :page),
        do: send(page, %Phoenix.Socket.Broadcast{event: "phx_drain"})

    :ok
  end

  @doc false
  def handle_event(_event, _measurements, %{socket: socket}, _config) do
    if Phoenix.LiveView.connected?(socket) and signed_in?(socket.assigns[:current_scope]) do
      {:ok, _} = Registry.register(@registry, :page, nil)
    end

    :ok
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  defp signed_in?(%{user: %{}}), do: true
  defp signed_in?(_scope), do: false
end
