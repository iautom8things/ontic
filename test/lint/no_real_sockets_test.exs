defmodule Ontic.Lint.NoRealSocketsTest do
  use ExUnit.Case, async: true

  @moduletag :lint

  @url "http://example.com/healthz"

  setup do
    test_pid = self()
    handler = "no-real-sockets-#{inspect(test_pid)}"

    :telemetry.attach_many(
      handler,
      [[:finch, :request, :start], [:finch, :connect, :start]],
      fn event, _measurements, _meta, _config -> send(test_pid, {:finch, event}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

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
