defmodule OnticWeb.LinkedTerminalSocket do
  @moduledoc """
  The socket of a terminal of a linked machine on a page here, at /live/linked-terminal/websocket
  (ontic.terminals.linked). To the page it is as `OnticWeb.TerminalSocket`, whose frames and close
  codes come from that machine as they are (`OnticWeb.Peer.Relay`).

  `token/4` names the device, the machine, the thread and the terminal, and counts for a minute.
  Whether the sign-in counts is asked here, and all else there.

  When there is no way to the terminal it closes with 4404 and a word for why: `offline`,
  `one_way`, `updating`, `not_allowed` or `no_such_terminal`. A socket that was open and lost its
  way closes with 1012, or 4404 when the link no longer allows it. The next try says why.
  """
  @behaviour Phoenix.Socket.Transport

  alias Ontic.Accounts.{Devices, Scope}
  alias Ontic.Fleet.Dial
  alias Ontic.Terminals.Linked
  alias OnticWeb.Peer.Relay
  alias Phoenix.Socket.Broadcast

  @salt "linked terminal socket"
  @token_s 60
  @refused 4401
  @gone 4404

  @doc "What the page connects with, or :error for a visitor whose device is not known."
  @spec token(Scope.t(), String.t(), String.t(), String.t()) :: {:ok, String.t()} | :error
  def token(%Scope{device_id: nil}, _instance, _slug, _id), do: :error

  def token(%Scope{device_id: device}, instance, slug, id),
    do: {:ok, Phoenix.Token.sign(OnticWeb.Endpoint, @salt, {device, instance, slug, id})}

  @impl true
  def child_spec(_opts), do: :ignore

  @impl true
  def connect(%{params: %{"token" => token}}) when is_binary(token) do
    case Phoenix.Token.verify(OnticWeb.Endpoint, @salt, token, max_age: @token_s) do
      {:ok, claims} -> {:ok, {:asks, claims}}
      {:error, _why} -> :error
    end
  end

  def connect(_info), do: :error

  # It listens for the sign-out before it asks, so one in between is not missed.
  @impl true
  def init({:asks, {device, instance, slug, id}} = state) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Devices.topic(device))

    with true <- Devices.signed_in?(device),
         :ok <- Linked.way(instance),
         {:ok, there} <- Dial.open(instance, Linked.socket_path(slug, id)) do
      Relay.init(Map.put(there, :signed_in, []))
    else
      false -> close({@refused, ""}, state)
      {:error, why} -> close({@gone, to_string(why)}, state)
      {:refused, status} -> close({@gone, refusal(status)}, state)
      why -> close({@gone, to_string(why)}, state)
    end
  end

  defp refusal(404), do: "no_such_terminal"
  defp refusal(status) when status >= 500, do: "offline"
  defp refusal(_status), do: "not_allowed"

  @impl true
  defdelegate handle_in(frame, state), to: Relay

  @impl true
  def handle_info(%Broadcast{event: "disconnect"}, state), do: close({@refused, ""}, state)
  def handle_info(message, state), do: Relay.handle_info(message, state)

  @impl true
  def terminate(_why, {:asks, _claims}), do: :ok
  def terminate(why, state), do: Relay.terminate(why, state)

  defp close(why, state), do: {:stop, :normal, why, state}
end
