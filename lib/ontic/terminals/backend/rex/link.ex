defmodule Ontic.Terminals.Backend.Rex.Link do
  @moduledoc """
  The one connection for requests to the Rex server of this machine. It connects with the first
  request and again with the first one after a break. It never starts a server: as a child of
  Ontic, Rex and every shell in it would end with Ontic.
  """
  use GenServer

  alias Ontic.Terminals.Backend.Rex.Wire
  alias Ontic.Terminals.CrashReport

  @revision 31
  @wait_ms 10_000

  @type answer :: {:ok, map()} | {:error, :gone | :unavailable | String.t()}

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts[:callers], name: opts[:name] || __MODULE__)

  @doc "Calls a method of Rex's API."
  @spec request(String.t(), map()) :: answer()
  def request(method, args) do
    GenServer.call(server(), {:request, method, args}, @wait_ms)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "As `request/2`, with the answer as a message (`:gen_server.check_response/2`)."
  @spec send_request(String.t(), map()) :: :gen_server.request_id()
  def send_request(method, args),
    do: :gen_server.send_request(server(), {:request, method, args})

  @doc "The name Rex gave this connection, or nil while there is none."
  @spec client_id() :: String.t() | nil
  def client_id do
    GenServer.call(server(), :client_id)
  catch
    :exit, _ -> nil
  end

  defp server, do: Ontic.Env.get(Ontic.Terminals.Backend.Rex, [])[:link] || __MODULE__

  @impl true
  def init(callers) do
    # A test's own socket follows its callers.
    Ontic.Env.adopt_callers(callers)
    {:ok, %{wire: nil, client: nil, next: 1, waiting: %{}}}
  end

  @impl true
  def handle_call(:client_id, _from, state), do: {:reply, state.client, state}

  def handle_call({:request, method, args}, from, state) do
    with {:ok, state} <- connected(state),
         {:ok, state} <- ask(state, method, args, {:reply, from, method, args}) do
      {:noreply, state}
    else
      {:error, why} -> {:reply, {:error, why}, broken(state)}
    end
  end

  @impl true
  def handle_info(_late, %{wire: nil} = state), do: {:noreply, state}

  def handle_info(message, state) do
    case Wire.stream(state.wire, message) do
      {:ok, wire, frames} -> {:noreply, Enum.reduce(frames, %{state | wire: wire}, &answer/2)}
      {:closed, _code, frames} -> {:noreply, frames |> Enum.reduce(state, &answer/2) |> broken()}
      :unknown -> {:noreply, state}
    end
  end

  # What they type can be a password, and agents read the log.
  @impl true
  def format_status(status), do: CrashReport.format(status, [:client])

  ## The connection

  defp connected(%{wire: nil} = state) do
    hello = %{
      type: :hello,
      client: %{kind: "app", name: "ontic", version: version(), platform: platform()},
      api_revision: @revision
    }

    with {:ok, socket} <- Ontic.Terminals.Backend.Rex.socket(),
         {:ok, wire} <- Wire.connect(socket, "/api/control", "rex.control.v1"),
         {:ok, wire} <- Wire.send_frame(wire, {:text, Jason.encode!(hello)}),
         {:ok, wire, client} <- welcome(wire) do
      {:ok, %{state | wire: wire, client: client}}
    end
  end

  defp connected(state), do: {:ok, state}

  defp welcome(wire) do
    socket = Mint.HTTP.get_socket(wire.conn)

    receive do
      message when is_port(elem(message, 1)) and elem(message, 1) == socket ->
        case Wire.stream(wire, message) do
          {:ok, wire, []} -> welcome(wire)
          {:ok, wire, [{:text, text}]} -> welcomed(wire, Jason.decode(text))
          _refused -> {:error, :unavailable}
        end
    after
      5_000 -> {:error, :unavailable}
    end
  end

  defp welcomed(wire, {:ok, %{"type" => "welcome", "client" => %{"id" => id}} = welcome}) do
    if welcome["api_revision"] == @revision,
      do: {:ok, wire, id},
      else: {:error, "This Rex is too old for Ontic. Update Rex."}
  end

  defp welcomed(_wire, _other), do: {:error, :unavailable}

  defp broken(state) do
    if state.wire, do: Wire.close(state.wire)

    for {_id, waiting} <- state.waiting, do: reply(waiting, {:error, :unavailable})
    %{state | wire: nil, client: nil, waiting: %{}}
  end

  ## Requests

  defp ask(state, method, args, waiting) do
    id = Integer.to_string(state.next)
    text = Jason.encode!(%{type: :request, id: id, method: method, payload: args})

    with {:ok, wire} <- Wire.send_frame(state.wire, {:text, text}) do
      waiting = Map.put(state.waiting, id, waiting)
      {:ok, %{state | wire: wire, next: state.next + 1, waiting: waiting}}
    end
  end

  defp answer({:text, text}, state) do
    with {:ok, %{"type" => "response", "id" => id} = response} <- Jason.decode(text),
         {waiting, left} when waiting != nil <- Map.pop(state.waiting, id) do
      settle(waiting, response, %{state | waiting: left})
    else
      # An event. What counts of them stands in the stream of the terminal too.
      _event -> state
    end
  end

  defp answer(_binary, state), do: state

  # A connection has to attach to a session before it asks about what is in it. So the first
  # request after each connect is refused, and goes again once attached.
  defp settle(
         {:reply, from, method, %{session_id: session} = args},
         %{"error" => %{"code" => "conflict"}},
         state
       )
       when method != "session.attach" do
    again(
      ask(state, "session.attach", %{session_id: session}, {:again, from, method, args}),
      state
    )
  end

  defp settle({:again, from, method, args}, %{"payload" => _view}, state),
    do: again(ask(state, method, args, {:last, from, method, args}), state)

  defp settle(waiting, response, state) do
    reply(waiting, result(response))
    state
  end

  defp again({:ok, state}, _before), do: state
  defp again({:error, _why}, state), do: broken(state)

  defp reply({_step, from, _method, _args}, answer), do: GenServer.reply(from, answer)

  defp result(%{"error" => %{"code" => code}}) when code in ["not_found", "session_not_found"],
    do: {:error, :gone}

  defp result(%{"error" => %{"message" => message}}), do: {:error, message}
  defp result(%{"error" => _}), do: {:error, :unavailable}
  defp result(response), do: {:ok, response["payload"] || %{}}

  defp version, do: to_string(Application.spec(:ontic, :vsn))

  defp platform do
    case :os.type() do
      {:unix, :darwin} -> "darwin"
      {_family, name} -> to_string(name)
    end
  end
end
