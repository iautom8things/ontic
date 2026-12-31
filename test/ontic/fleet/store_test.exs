defmodule Ontic.Fleet.StoreTest do
  # :ontic_fleet and :ontic_fleet_idem: each async test reads and writes its
  # own fleet, and an idempotency key answers for 10 minutes.
  use ExUnit.Case, async: true

  @moduletag :projects

  alias Ontic.Fleet.Store

  setup do: Ontic.TestEnv.mark_async()

  defp peer(name, fields \\ %{}) do
    Map.merge(
      %{
        name: name,
        ssh_target: "me@" <> name,
        remote_port: 4849,
        ssh_key_path: nil,
        allowed_domains: [:work],
        enabled: true,
        status: :offline,
        last_seen_at: nil
      },
      fields
    )
  end

  @tag spec: "ontic.web.threads.req.remote_first_page"
  test "a thread's kept page holds the older entries read, while the pages meet and stay small" do
    page = fn ids, cursor ->
      # What a page says of the turns before it goes with its cursor.
      %{"entries" => Enum.map(ids, &%{"id" => &1}), "cursor" => cursor, "earlier_turns" => cursor}
    end

    kept = fn ->
      kept = Store.page("annex", "pm")
      assert kept["earlier_turns"] == kept["cursor"]
      {Enum.map(kept["entries"], & &1["id"]), kept["cursor"]}
    end

    Store.put_page("annex", "pm", page.([5, 6], "c5"))
    Store.put_earlier("annex", "pm", "c5", page.([3, 4], "c3"))
    Store.put_earlier("annex", "pm", "c5", page.([1, 2], "c1"))
    assert kept.() == {[3, 4, 5, 6], "c3"}

    # A newer page joins where it meets the kept one, and else takes its place.
    Store.put_page("annex", "pm", page.([6, 7], "c6"))
    assert kept.() == {[3, 4, 5, 6, 7], "c3"}
    Store.put_page("annex", "pm", page.([9], "c9"))
    assert kept.() == {[9], "c9"}

    # Past 200 it keeps the last 50, which no longer meet a cursor.
    Store.add_entries("annex", "pm", for(n <- 10..300, do: %{"id" => n}))
    assert kept.() == {Enum.to_list(251..300), nil}
    Store.put_page("annex", "pm", page.([290, 300], "c290"))
    assert kept.() == {[290, 300], "c290"}
  end

  @tag spec: "ontic.web.threads.req.remote_first_page"
  test "windows that write to one kept page at once lose no entry" do
    Store.put_page("annex", "pm", %{"entries" => [%{"id" => 0}], "cursor" => "c0"})

    1..150
    |> Enum.map(&Task.async(fn -> Store.add_entries("annex", "pm", [%{"id" => &1}]) end))
    |> Task.await_many()

    assert Enum.sort(for %{"id" => id} <- Store.page("annex", "pm")["entries"], do: id) ==
             Enum.to_list(0..150)
  end

  @tag spec: "ontic.platform.fleet_store"
  test "a change made while another is worked out is kept, and a peer that went stays gone" do
    :ok = Store.put(peer("annex"))

    meanwhile = fn other ->
      Store.update("annex", fn peer ->
        # Only the first time, as a second process would.
        if Process.put(other, true) == nil, do: other.()
        Map.put(peer, :status, :online)
      end)
    end

    :ok = meanwhile.(fn -> Store.update("annex", &Map.put(&1, :error, "away")) end)
    assert %{status: :online, error: "away"} = Store.get("annex")

    :ok = meanwhile.(fn -> Store.replace([]) end)
    assert Store.get("annex") == nil
  end

  @tag spec: "ontic.platform.fleet_store"
  @tag spec: "ontic.platform.line_requests"
  test "a machine that connects here counts as on for as long as it does, and its setting stays" do
    entry = peer("annex", %{enabled: false, they_connect: true})
    Store.put(entry)

    for _again <- 1..2 do
      Store.update("annex", &Store.on_line(&1, true))
      Store.update("annex", &%{&1 | status: :online})
      assert %{enabled: true, line: true, status: :online} = Store.get("annex")
      assert [%{enabled: true}] = Store.list()
      refute Store.set_on?("annex")

      # Its file is read again while it is connected.
      Store.replace([entry])
      assert %{enabled: true, line: true} = Store.get("annex")
      refute Store.set_on?("annex")

      Store.update("annex", &Store.on_line(&1, false))
      assert %{enabled: false, status: :offline} = Store.get("annex")
    end

    # One that the owner has on stays on when the line goes.
    Store.put(peer("annex", %{line: true}))
    Store.update("annex", &Store.on_line(&1, false))
    assert %{enabled: true, line: false} = Store.get("annex")
  end

  test "put, get, list, replace, test isolation, and 10-minute idempotency TTL" do
    assert Store.list() == []
    assert Store.get("annex") == nil

    :ok = Store.put(peer("annex"))
    :ok = Store.put(peer("homebox-two", %{enabled: false}))
    assert Store.get("annex").ssh_target == "me@annex"
    assert Enum.map(Store.list(), & &1.name) == ["annex", "homebox-two"]

    parent = self()
    spawn(fn -> send(parent, {:outside, Store.get("annex"), Store.list()}) end)
    assert_receive {:outside, nil, outside}
    refute Enum.any?(outside, &(&1.name == "annex"))

    :ok = Store.replace([peer("annex", %{allowed_domains: [:personal]})])
    assert [%{name: "annex", allowed_domains: [:personal]}] = Store.list()

    key = {:request, System.unique_integer()}
    now = System.monotonic_time(:millisecond)
    assert Store.idem_get(key) == nil
    :ok = Store.idem_put(key, {:ok, 42})
    assert Store.idem_get(key, now + to_timeout(minute: 9)) == {:ok, 42}
    assert Store.idem_get(key, now + to_timeout(minute: 10) + 1_000) == nil
  end
end
