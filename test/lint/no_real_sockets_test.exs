defmodule Ontic.Lint.NoRealSocketsTest do
  use ExUnit.Case, async: true

  @moduletag :lint

  @host "no-real-sockets.example"
  @url "http://#{@host}/healthz"

  setup do
    test_pid = self()
    handler = "no-real-sockets-#{inspect(test_pid)}"

    :telemetry.attach_many(
      handler,
      [[:finch, :request, :start], [:finch, :connect, :start]],
      &__MODULE__.tell/4,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # Every test's requests come by here, and others talk to servers of their own on this machine.
  def tell(event, _measurements, %{request: %{host: @host}}, test),
    do: send(test, {:finch, event})

  def tell(event, _measurements, %{host: @host}, test), do: send(test, {:finch, event})
  def tell(_event, _measurements, _another, _test), do: :ok

  @tag spec: "ontic.platform.no_real_sockets"
  test "a request with the app's Req options and no stub raises without a socket" do
    options = Application.fetch_env!(:ontic, :req_options)

    assert_raise RuntimeError, ~r/cannot find mock\/stub Ontic.Req/, fn ->
      Req.get!(@url, options)
    end

    refute_received {:finch, _event}
  end

  @tag spec: "ontic.platform.no_real_sockets"
  test "a Req.Test stub answers in place of the network" do
    Req.Test.stub(Ontic.Req, &Req.Test.json(&1, %{"ok" => true}))

    assert %{status: 200, body: %{"ok" => true}} =
             Req.get!(@url, Application.fetch_env!(:ontic, :req_options))

    refute_received {:finch, _event}
  end
end
