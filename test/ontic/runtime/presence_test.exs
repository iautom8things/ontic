defmodule Ontic.Runtime.PresenceTest do
  # Presence.connected?/0 follows signed-in LiveView pages through the mount
  # telemetry handler Ontic.Application attaches.
  # async: false -- drives the global Ontic.Presence singleton
  use OnticWeb.ConnCase, async: false

  @moduletag :runtime

  import Phoenix.LiveViewTest

  alias Ontic.Presence

  setup :register_and_log_in_owner

  defp disconnect(view) do
    ref = Process.monitor(view.pid)
    GenServer.stop(view.pid, :normal)
    assert_receive {:DOWN, ^ref, :process, _, _}
  end

  # The Registry hears of a page's exit a moment after the test's monitor
  # does, so the answer is read with a bounded poll.
  defp settles_to(expected, tries \\ 40) do
    cond do
      Presence.connected?() == expected -> true
      tries == 0 -> false
      true -> receive(after: (25 -> settles_to(expected, tries - 1)))
    end
  end

  @tag spec: "ontic.runtime.session.req.presence"
  @tag spec: "ontic.runtime.session.scenario.presence_follows_pages"
  test "true while a signed-in page is connected from any device", %{conn: conn, owner: owner} do
    refute Presence.connected?()

    {:ok, phone, _html} = live(conn, ~p"/")
    assert Presence.connected?()

    {:ok, desk, _html} = live(log_in_user(build_conn(), owner), ~p"/")
    assert Presence.connected?()

    disconnect(phone)
    assert settles_to(true)

    disconnect(desk)
    assert settles_to(false)

    {:ok, _login, _html} = live(build_conn(), ~p"/login")
    refute Presence.connected?()
  end
end
