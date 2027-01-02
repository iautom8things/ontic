defmodule Ontic.Terminals.CrashReportTest do
  use Ontic.DataCase, async: true

  import ExUnit.CaptureLog

  alias Ontic.Terminals
  alias Ontic.Terminals.Backend.{Rex, Tmux}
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
end
