defmodule Ontic.Terminals.CrashReportTest do
  use Ontic.DataCase, async: true

  import ExUnit.CaptureLog

  alias Ontic.Terminals
  alias Ontic.Terminals.Backend.{Rex, Tmux}
  alias Ontic.Terminals.CrashReport
  alias Ontic.Terminals.Hub

  @moduletag :runtime
  @moduletag spec: "ontic.terminals.crash_report"

  # Takes a terminal like any other, and breaks on what is typed.
  defmodule Brittle do
    alias Ontic.FakeTerminals, as: Fake

    defdelegate available?, to: Fake
    defdelegate capabilities, to: Fake
    defdelegate create(spec), to: Fake
    defdelegate open(ref, sink), to: Fake
    defdelegate seed(conn, max), to: Fake
    defdelegate facts(ref), to: Fake
    def input(_conn, {:keys, _keys}), do: :ok
  end

  # Breaks as a page opens, and its error quotes the socket.
  defmodule BrittleChannel do
    use Phoenix.Channel

    @impl Phoenix.Channel
    def join(_topic, _params, socket), do: raise(KeyError, key: :gone, term: socket.private)
  end

  for {module, state, kept} <- [
        {Hub, %{id: "one", staged: nil}, %{id: "one"}},
        {Tmux.Conn, %{session: "one", pane: "%1", asked: nil}, %{session: "one", pane: "%1"}},
        {Rex.Stream, %{ref: %{"block" => "one"}, queue: nil}, %{ref: %{"block" => "one"}}},
        {Rex.Link, %{client: "one", waiting: nil}, %{client: "one"}}
      ] do
    test "#{inspect(module)} says which terminal and where, and nothing that was typed" do
      typed = Ecto.UUID.generate()
      state = Map.put(unquote(Macro.escape(state)), :held, typed)
      stack = [{:erlang, :port_command, [:port, typed], [error_info: %{cause: typed}]}]

      for {reason, shown} <- [
            {{:badarg, stack}, {:badarg, [{:erlang, :port_command, 2, []}]}},
            {{%KeyError{key: :name, term: typed}, stack},
             {KeyError, [{:erlang, :port_command, 2, []}]}},
            {{:timeout, {GenServer, :call, [:link, typed, 5_000]}},
             {:timeout, {GenServer, :call, 3}}},
            {{:bad_return_value, typed}, :bad_return_value},
            {typed, :left_out}
          ] do
        status = %{state: state, message: {:input, typed}, log: [typed], reason: reason}
        report = unquote(module).format_status(status)
        refute inspect(report) =~ typed
        assert report.reason == shown
        assert report.state == unquote(Macro.escape(kept))
      end

      # Who only looks at the process gets no reason that is not there.
      refute Map.has_key?(unquote(module).format_status(%{state: state}), :reason)
    end
  end

  test "the log of a Hub that breaks on what is typed names the Hub alone" do
    Ontic.TestEnv.put(Ontic.Terminals, backends: [{"fake", Brittle}])
    agent = Repo.one!(from a in Ontic.Agents.Agent, where: a.slug == "triage-pm")

    thread =
      Repo.insert!(%Ontic.Threads.Thread{
        agent_id: agent.id,
        harness: :claude,
        profile: "work",
        permission: :ask
      })

    {:ok, terminal} =
      Terminals.create("thread:" <> thread.id, :work, %{origin: :human, cwd: "/work/app"})

    typed = Ecto.UUID.generate()
    {:ok, hub} = Hub.join(terminal.id)
    down = Process.monitor(hub)

    log =
      capture_log(fn ->
        Hub.input(hub, {:bytes, typed})
        assert_receive {:DOWN, ^down, _, _, {:function_clause, _}}, 5_000
      end)

    assert log =~ terminal.id
    assert log =~ "Brittle.input/2"
    refute log =~ typed
  end

  test "the log of a page's channel that breaks has no login token" do
    login = :crypto.strong_rand_bytes(32)
    id = "users_sessions:" <> Base.url_encode64(login)
    session = %{"user_token" => login, "live_socket_id" => id}

    socket = %Phoenix.Socket{
      endpoint: OnticWeb.Endpoint,
      handler: Phoenix.LiveView.Socket,
      pubsub_server: Ontic.PubSub,
      transport_pid: self(),
      serializer: Phoenix.ChannelTest.NoopSerializer,
      id: id,
      private: %{connect_info: %{session: session}}
    }

    log =
      capture_log(fn ->
        message = %Phoenix.Socket.Message{topic: "lvu:0", payload: %{}, ref: 1, join_ref: 1}

        assert {:error, %{reason: "join crashed"}} =
                 Phoenix.Channel.Server.join(socket, BrittleChannel, message, [])
      end)

    assert log =~ "key :gone not found"
    assert log =~ "BrittleChannel.join/3"
    assert log =~ "Last message: Phoenix.Channel"
    refute_token(log, login)
  end

  test "a report names the last message and leaves out what the process held" do
    held = Ecto.UUID.generate()
    stack = [{Map, :fetch!, [held, :key], [file: ~c"map.ex", line: 1]}, {&is_atom/1, [held], []}]
    common = %{client_info: :undefined, name: self(), process_label: :undefined}

    for {label, report, shown} <- [
          {:gen_server, %{last_message: {:"$gen_cast", {:typed, held}}, reason: {:badarg, stack}},
           "Last message: :typed"},
          {:gen_event, %{handler: Some, last_message: held, reason: {:EXIT, {:badarg, stack}}},
           "Last message: :left_out"},
          {:gen_statem,
           %{
             reason: {:error, :badarg, stack},
             queue: [{:info, held}],
             postponed: [{:info, held}],
             callback_mode: :state_functions,
             state_enter: false
           }, "Queue: :left_out"}
        ] do
      report =
        common |> Map.merge(report) |> Map.merge(%{label: {label, :terminate}, state: held})

      assert {:ok, text, _} = CrashReport.translate(:debug, :error, :report, {:logger, report})
      text = IO.chardata_to_string(text)
      assert text =~ shown
      assert text =~ "Map.fetch!/2"
      refute text =~ held
    end

    task = %{
      name: self(),
      starter: self(),
      function: &is_atom/1,
      args: [held],
      reason: {:badarg, stack},
      process_label: :undefined
    }

    report = {{Task.Supervisor, :terminating}, task}
    assert {:ok, text, _} = CrashReport.translate(:debug, :error, :report, report)
    text = IO.chardata_to_string(text)
    assert text =~ "Args: :left_out"
    refute text =~ held
  end

  defp refute_token(log, login) do
    first = login |> :binary.bin_to_list() |> Enum.take(8) |> Enum.join(", ")
    refute log =~ first
    refute log =~ login |> Base.url_encode64() |> binary_part(0, 12)
  end
end
