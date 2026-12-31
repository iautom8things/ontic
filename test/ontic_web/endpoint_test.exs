defmodule OnticWeb.EndpointTest do
  use ExUnit.Case, async: true

  @moduletag :web_platform

  @tag spec: "ontic.web.threads.req.honest_connection"
  @tag spec: "ontic.web.threads.scenario.websocket_only"
  test "/live compresses its WebSocket, and the browser never falls back to long polling" do
    assert {"/live", Phoenix.LiveView.Socket, opts} =
             Enum.find(OnticWeb.Endpoint.__sockets__(), &match?({"/live", _, _}, &1))

    assert opts[:websocket][:compress] == true
    refute File.read!("assets/js/app.js") =~ "longPollFallbackMs"
  end

  @tag spec: "ontic.web.threads.req.file_attachments"
  test "uploads cross their own uncompressed socket, and /live keeps Bandit's inflate guard" do
    assert {_, Phoenix.LiveView.Socket, opts} =
             Enum.find(OnticWeb.Endpoint.__sockets__(), &match?({"/live/uploads", _, _}, &1))

    assert opts[:websocket][:compress] == false
    assert File.read!("assets/js/app.js") =~ ~s|new Socket(prefix + "/live/uploads"|
    refute OnticWeb.Endpoint.config(:http)[:websocket_options]
  end
end
