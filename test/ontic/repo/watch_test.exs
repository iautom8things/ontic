defmodule Ontic.Repo.WatchTest do
  # When Ontic says that its database is gone, and when it does not. The pool is this test:
  # it tells the watch of made-up connections.
  # async: false -- the watch keeps its answer in a persistent term of the whole VM
  use ExUnit.Case, async: false

  @moduletag :ops

  import ExUnit.CaptureLog

  alias Ontic.Repo.Watch

  setup do
    on_exit(fn ->
      for key <- [:gone_since, :needs_hand], do: :persistent_term.erase({Watch, key})
    end)

    Phoenix.PubSub.subscribe(Ontic.PubSub, Watch.topic())
    test = self()

    # Asks nobody but this test, so each question shows.
    ask = fn ->
      send(test, {:asked, self()})
      receive do: ({:answers, answer} -> answer)
    end

    watch =
      start_supervised!({Watch, name: nil, gone_after: 20, answers?: ask, ours?: fn -> false end})

    connection = spawn(fn -> receive do: (:never -> :ok) end)
    %{watch: watch, connection: connection}
  end

  @tag spec: "ontic.platform.database_gone"
  test "the last connection closed and no answer is an outage, and a new connection ends it",
       %{watch: watch, connection: connection} do
    send(watch, {:connected, connection})
    refute_receive {:asked, _}, 60
    closed_at = DateTime.utc_now()
    send(watch, {:disconnected, connection})

    log =
      capture_log(fn ->
        assert_receive {:asked, ^watch}
        assert Watch.gone_since() == nil
        send(watch, {:answers, false})
        assert_receive {:database, :gone}
      end)

    assert log =~ "Ontic's database does not answer since"
    refute DateTime.before?(Watch.gone_since(), closed_at)

    # Said once, however long it lasts.
    assert_receive {:asked, ^watch}
    send(watch, {:answers, false})
    assert_receive {:asked, ^watch}
    send(watch, {:connected, connection})
    send(watch, {:answers, false})
    assert_receive {:database, :back}
    refute_received {:database, :gone}
    assert Watch.gone_since() == nil
  end

  @tag spec: "ontic.platform.database_gone"
  test "a stop, a restart and an update of Ontic say nothing, although the database goes first",
       %{watch: watch, connection: connection} do
    send(watch, {:connected, connection})
    # What each of them does first (Ontic.Application.prep_stop/1).
    on_exit(fn -> :persistent_term.erase(OnticWeb.Restarting) end)
    :persistent_term.put(OnticWeb.Restarting, true)
    send(watch, {:disconnected, connection})

    assert_receive {:asked, ^watch}
    send(watch, {:answers, false})
    refute_receive {:database, _}, 100
    assert Watch.gone_since() == nil
  end

  @tag spec: "ontic.platform.database_gone"
  test "a start says nothing once the database answers", %{watch: watch} do
    # No connection told it anything yet.
    assert_receive {:asked, ^watch}
    send(watch, {:answers, true})
    refute_receive {:database, _}, 100
    assert Watch.gone_since() == nil
  end

  @tag spec: "ontic.platform.database_gone"
  test "a short pause, a connection that is still open and a database that answers say nothing",
       %{watch: watch, connection: connection} do
    send(watch, {:connected, connection})
    send(watch, {:connected, self()})
    send(watch, {:disconnected, connection})
    refute_receive {:asked, _}, 60

    # The last one ends without a word and another opens at once.
    send(watch, {:disconnected, self()})
    send(watch, {:connected, connection})
    refute_receive {:asked, _}, 60

    Process.exit(connection, :kill)
    assert_receive {:asked, ^watch}
    send(watch, {:answers, true})
    refute_receive {:asked, _}, 60
    refute_received {:database, _}
    assert Watch.gone_since() == nil
  end
end
