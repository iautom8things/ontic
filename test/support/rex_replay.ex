defmodule Ontic.RexReplay do
  @moduledoc """
  A Rex server that plays back what a real one said (test/fixtures/rex/session.json, recorded from
  Rex 1.0.1, API revision 31, with new ids). It answers over a Unix socket of its own and is as
  strict as Rex where that matters: a request about a session is refused until the connection
  attached to it, and a connection gets one stream for each block.

  The test gets `{:rex, :asked, method, args}` for each request and `{:rex, :stream, pid}` for each
  stream, which `play/2` lets say a recorded part. `hold: ["format"]` keeps the answer to a method
  back: the message is then `{:rex, :held, method, answer}`, and calling `answer` gives it.
  """
  @behaviour Plug

  import Plug.Conn

  @fixture "test/fixtures/rex/session.json"

  def recorded, do: @fixture |> File.read!() |> Jason.decode!()

  @doc """
  Starts one and points `Ontic.Terminals.Backend.Rex` of this test at it. `env:` adds to that
  config. It is no Mac without it, so that no test opens an app.
  """
  def start!(opts \\ []) do
    socket = Path.join(Ontic.TestTmp.dir!("rex"), "s")
    link = {:global, {__MODULE__, make_ref()}}
    plug = {__MODULE__, Map.new(opts) |> Map.put_new(:hold, []) |> Map.put(:test, self())}

    ExUnit.Callbacks.start_supervised!(
      {Bandit, plug: plug, ip: {:local, socket}, port: 0, startup_log: false}
    )

    env = Keyword.merge([socket: socket, link: link, os: {:unix, :linux}], opts[:env] || [])
    Ontic.TestEnv.put(Ontic.Terminals.Backend.Rex, env)
    callers = Ontic.Env.test_callers()

    ExUnit.Callbacks.start_supervised!(
      {Ontic.Terminals.Backend.Rex.Link, name: link, callers: callers}
    )

    socket
  end

  def play(stream, part), do: send(stream, {:play, part})

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{path_info: ["api", kind]} = conn, opts) when kind in ["control", "data"] do
    handler = if kind == "control", do: __MODULE__.Control, else: __MODULE__.Data
    opts = Map.put(opts, :recorded, recorded())
    conn |> WebSockAdapter.upgrade(handler, opts, []) |> halt()
  end

  defmodule Control do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(opts), do: {:ok, Map.put(opts, :attached, [])}

    @impl true
    def handle_in({text, opcode: :text}, state), do: text |> Jason.decode!() |> take(state)

    defp take(%{"type" => "hello", "api_revision" => 31}, state),
      do: {:push, {:text, Jason.encode!(state.recorded["welcome"])}, state}

    defp take(%{"id" => id, "method" => "session.attach", "payload" => args}, state) do
      state = %{state | attached: [args["session_id"] | state.attached]}
      {:push, answer(id, state.recorded["replies"]["session.attach"]), state}
    end

    defp take(%{"id" => id, "method" => method, "payload" => args}, state) do
      if Map.get(args, "session_id", hd(state.attached ++ [nil])) in [nil | state.attached] do
        {method, args} =
          if method == "block.method", do: {args["method"], args["args"]}, else: {method, args}

        reply = reply(method, args, state)

        if method in state.hold do
          me = self()
          send(state.test, {:rex, :held, method, fn -> send(me, {:answer, id, reply}) end})
          {:ok, state}
        else
          send(state.test, {:rex, :asked, method, args})
          {:push, answer(id, reply), state}
        end
      else
        error = %{code: "conflict", message: "stream is not attached", status: 409}
        {:push, answer(id, %{"error" => error}), state}
      end
    end

    defp reply("format", %{"format" => "text"}, state), do: state.recorded["replies"]["text"]

    defp reply(method, args, state) do
      case Map.get(state, :replies, %{}) do
        %{^method => reply} when is_function(reply) ->
          reply.(args)

        %{^method => reply} ->
          reply

        _recorded ->
          if method in Map.get(state, :gone, []),
            do: state.recorded["replies"]["gone"],
            else: Map.get(state.recorded["replies"], method, %{})
      end
    end

    defp answer(id, %{"error" => error}),
      do: {:text, Jason.encode!(%{type: :response, id: id, seq: 0, error: error})}

    defp answer(id, payload),
      do: {:text, Jason.encode!(%{type: :response, id: id, seq: 0, payload: payload})}

    @impl true
    def handle_info({:answer, id, reply}, state), do: {:push, answer(id, reply), state}
    def handle_info(_other, state), do: {:ok, state}
  end

  defmodule Data do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(opts), do: {:ok, opts}

    # The ticket, as the 16 bytes it stands for.
    @impl true
    def handle_in({<<0x01, _ticket::binary-size(16)>>, opcode: :binary}, state) do
      if state[:refuse] do
        {:stop, :normal, {1008, "data handshake rejected"}, {:binary, <<0x82, 0x02>>}, state}
      else
        send(state.test, {:rex, :stream, self()})
        {:push, frames(state, "open"), state}
      end
    end

    @impl true
    def handle_info({:play, {:bytes, bytes}}, state), do: {:push, {:binary, bytes}, state}

    def handle_info({:play, part}, state) do
      case Enum.split_with(state.recorded["stream"][part], &(&1["op"] == "binary")) do
        {_, []} -> {:push, frames(state, part), state}
        {_, [_close]} -> {:stop, :normal, {4000, "block closed"}, frames(state, part), state}
      end
    end

    def handle_info(:cut, state), do: {:stop, :normal, {1001, ""}, state}
    def handle_info(_other, state), do: {:ok, state}

    defp frames(state, part) do
      for %{"op" => "binary", "data" => data} <- state.recorded["stream"][part],
          do: {:binary, Base.decode64!(data)}
    end
  end
end
