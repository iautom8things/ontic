defmodule OnticWeb.TerminalSocket do
  @moduledoc """
  The socket of one terminal on a page, at /live/terminal/websocket (ontic.terminals.socket).
  Terminal output is its own socket, not the page's: compressed, a burst of it inflates more than
  25 times, which Bandit takes for a zip bomb, and a page's patches would wait behind it.

  The page gets a token from `token/2` and connects with it within a minute. The token names the
  device, the conversation, the terminal and the domain. The row in the database says whether they
  still belong together. It closes when the device is signed out.

  Binary frames are the terminal's bytes, both ways. Text frames are JSON with a `type`:

    * to the page: `seed_start` (`cols`, `rows`), `seed_end`, `size` (`cols`, `rows`, `owner`),
      `state` (`access`, `foreground`, `idle`, `hidden_input`, `viewers`), `pong` (`at`),
      `staged` (`staged`: `id`, `command`, `by` and `why`, or null), `keyboard` (`who`: `owner` or `agent`)
    * from the page: `answer` (`id`, `answer`: `run` or `dismiss`) to a staged command,
      `take_over`, `hand_back`, `ack` (`bytes`), `resize` (`cols`, `rows`, `mode`: `request` or `take`),
      `paste` (`text`), and `ping`, since a page that says nothing for 60 seconds is cut off.
      One with `at`, a number, gets a `pong` with the same, so the page sees how long the way is

  It closes with 4401 when the token or the sign-in no longer counts, 4404 when the terminal is
  gone, 4410 when its program ended, 4408 when the page fell too far behind, and 4400 for a frame
  it does not know. The page tries again with a new token after all of them but 4410.
  """
  @behaviour Phoenix.Socket.Transport

  alias Ontic.Accounts.{Devices, Scope}
  alias Ontic.Terminals
  alias Ontic.Terminals.{Hub, Terminal}
  alias Phoenix.Socket.Broadcast

  @salt "terminal socket"
  @token_s 60
  @max_input 256 * 1024
  @max_side 1_000

  @refused 4401
  @gone 4404
  @ended 4410
  @slow 4408
  @unknown 4400
  @too_big 1009

  @doc "What the page connects with, or :error for a visitor whose device is not known."
  @spec token(Scope.t(), Terminal.t()) :: {:ok, String.t()} | :error
  def token(%Scope{device_id: nil}, _terminal), do: :error

  def token(%Scope{device_id: device}, %Terminal{} = terminal) do
    claims = {device, Terminals.key(terminal), terminal.id, terminal.domain}
    {:ok, Phoenix.Token.sign(OnticWeb.Endpoint, @salt, claims)}
  end

  @doc """
  What it starts from for the owner on a linked machine, whose sign-in counts there. There it stands
  behind `OnticWeb.Peer.LinkedSocket`, which asks whether the link still allows it.
  """
  @spec linked(Terminal.t()) :: map()
  def linked(%Terminal{} = terminal),
    do: %{claims: {:linked, Terminals.key(terminal), terminal.id, terminal.domain}, hub: nil}

  @impl true
  def child_spec(_opts), do: :ignore

  @impl true
  def connect(%{params: %{"token" => token}}) when is_binary(token) do
    case Phoenix.Token.verify(OnticWeb.Endpoint, @salt, token, max_age: @token_s) do
      {:ok, claims} -> {:ok, %{claims: claims, hub: nil}}
      {:error, _why} -> :error
    end
  end

  def connect(_info), do: :error

  # It listens for the sign-out before it asks, so one in between is not missed.
  @impl true
  def init(%{claims: {who, key, id, domain}} = state) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())

    with {:device, true} <- {:device, signed_in?(who)},
         %Terminal{domain: ^domain} = terminal <- Terminals.get(id),
         ^key <- Terminals.key(terminal),
         {:ok, hub} <- Hub.join(id) do
      Process.monitor(hub)
      {:ok, %{state | hub: hub}}
    else
      {:device, false} -> close(@refused, state)
      _gone -> {:stop, :normal, {@gone, "no_such_terminal"}, state}
    end
  end

  defp signed_in?(:linked), do: true

  defp signed_in?(device) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Devices.topic(device))
    Devices.signed_in?(device)
  end

  @impl true
  def handle_in({bytes, opcode: :binary}, state) when byte_size(bytes) > @max_input,
    do: close(@too_big, state)

  def handle_in({"", opcode: :binary}, state), do: {:ok, state}

  def handle_in({bytes, opcode: :binary}, state) do
    Hub.input(state.hub, {:bytes, bytes})
    {:ok, state}
  end

  def handle_in({text, opcode: :text}, state) do
    with {:ok, message} <- Jason.decode(text),
         :ok <- take(message, state.hub) do
      answered(message, state)
    else
      _unknown -> close(@unknown, state)
    end
  end

  defp answered(%{"type" => "ping", "at" => at}, state) when is_number(at),
    do: push(%{type: :pong, at: at}, state)

  defp answered(_message, state), do: {:ok, state}

  defp take(%{"type" => "ack", "bytes" => bytes}, hub) when is_integer(bytes) and bytes > 0,
    do: Hub.ack(hub, bytes)

  defp take(%{"type" => "resize", "cols" => cols, "rows" => rows, "mode" => mode}, hub)
       when cols in 1..@max_side and rows in 1..@max_side and mode in ["request", "take"],
       do: Hub.resize(hub, {cols, rows}, if(mode == "take", do: :take, else: :request))

  defp take(%{"type" => "paste", "text" => text}, hub)
       when is_binary(text) and byte_size(text) <= @max_input,
       do: Hub.input(hub, {:paste, text})

  defp take(%{"type" => "answer", "id" => id, "answer" => answer}, hub)
       when is_binary(id) and answer in ["run", "dismiss"],
       do: Hub.answer(hub, id, if(answer == "run", do: :run, else: :dismiss))

  defp take(%{"type" => "take_over"}, hub), do: Hub.take_over(hub)
  defp take(%{"type" => "hand_back"}, hub), do: Hub.hand_back(hub)
  defp take(%{"type" => "ping"}, _hub), do: :ok
  defp take(_message, _hub), do: :error

  @impl true
  def handle_info({:terminal, {:output, bytes}}, state), do: {:push, {:binary, bytes}, state}

  def handle_info({:terminal, {:seed_start, {cols, rows}}}, state),
    do: push(%{type: :seed_start, cols: cols, rows: rows}, state)

  def handle_info({:terminal, :seed_end}, state), do: push(%{type: :seed_end}, state)

  def handle_info({:terminal, {:size, cols, rows, owner}}, state),
    do: push(%{type: :size, cols: cols, rows: rows, owner: owner}, state)

  def handle_info({:terminal, {:state, now}}, state), do: push(Map.put(now, :type, :state), state)

  def handle_info({:terminal, {:staged, staged}}, state),
    do: push(%{type: :staged, staged: staged}, state)

  def handle_info({:terminal, {:keyboard, who}}, state),
    do: push(%{type: :keyboard, who: who}, state)

  def handle_info({:terminal, {:closed, :exited}}, state), do: close(@ended, state)
  def handle_info({:terminal, {:closed, :gone}}, state), do: close(@gone, state)
  def handle_info({:terminal, {:closed, :slow}}, state), do: close(@slow, state)
  # The owner turned terminals off for this machine. The program goes on.
  def handle_info({:terminals_switched, false}, state), do: close(@gone, state)
  def handle_info(%Broadcast{event: "disconnect"}, state), do: close(@refused, state)
  def handle_info({:DOWN, _, :process, hub, _}, %{hub: hub} = state), do: close(@gone, state)
  def handle_info(_other, state), do: {:ok, state}

  @impl true
  def terminate(_why, _state), do: :ok

  defp push(message, state), do: {:push, {:text, Jason.encode!(message)}, state}
  defp close(code, state), do: {:stop, :normal, {code, ""}, state}
end
