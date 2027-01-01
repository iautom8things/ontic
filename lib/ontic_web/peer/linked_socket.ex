defmodule OnticWeb.Peer.LinkedSocket do
  @moduledoc """
  A WebSocket that this machine serves to a linked one, for as long as the link allows it.

  It is another `WebSock` with a check around it. The check asks whether the link is still the one
  that opened the socket (`OnticWeb.Peer.PeerAuth.stands?/1`) and then `still?`, the caller's own
  question, such as whether the link may see the thread. Both read what holds now and nothing from
  the request.

  It asks at the start, at once when the owner changes a link (`Ontic.Fleet.Manager.subscribe/0`),
  and every 15 seconds, which finds a file changed by hand. On a no it closes with 4404 and the
  reason `not_allowed`.
  """
  @behaviour WebSock

  alias Ontic.Fleet.Manager
  alias OnticWeb.Peer.PeerAuth

  @check_ms to_timeout(second: 15)
  @check {__MODULE__, :check}
  @gone 4404

  @doc """
  Upgrades `conn`, which passed `OnticWeb.Peer.PeerAuth`, to the WebSock `socket` with `state`.
  `options` are those of `WebSockAdapter.upgrade/4`.
  """
  @spec upgrade(Plug.Conn.t(), module(), term(), (-> boolean()), keyword()) :: Plug.Conn.t()
  def upgrade(conn, socket, state, still?, options) do
    held = %{
      socket: socket,
      state: state,
      link: PeerAuth.link(conn),
      still?: still?,
      open?: false
    }

    WebSockAdapter.upgrade(conn, __MODULE__, held, options)
  end

  @impl WebSock
  def init(held) do
    # Listens first, so no change falls between the check and the first message.
    :ok = Manager.subscribe()

    if holds?(held) do
      Process.send_after(self(), @check, @check_ms)
      keep(held.socket.init(held.state), %{held | open?: true})
    else
      gone(held)
    end
  end

  @impl WebSock
  def handle_in(frame, held), do: keep(held.socket.handle_in(frame, held.state), held)

  @impl WebSock
  def handle_info(@check, held) do
    Process.send_after(self(), @check, @check_ms)
    check(held)
  end

  def handle_info(:links_changed, held), do: check(held)
  def handle_info(message, held), do: keep(held.socket.handle_info(message, held.state), held)

  @impl WebSock
  def terminate(why, %{open?: true, socket: socket, state: state}) do
    if function_exported?(socket, :terminate, 2), do: socket.terminate(why, state), else: :ok
  end

  def terminate(_why, _never_open), do: :ok

  defp check(held), do: if(holds?(held), do: {:ok, held}, else: gone(held))
  defp holds?(held), do: PeerAuth.stands?(held.link) and held.still?.()
  defp gone(held), do: {:stop, :normal, {@gone, "not_allowed"}, held}

  # Every answer of a WebSock has its state last.
  defp keep(answer, held) do
    last = tuple_size(answer) - 1
    put_elem(answer, last, %{held | state: elem(answer, last)})
  end
end
