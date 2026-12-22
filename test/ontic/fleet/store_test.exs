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

  @tag spec: "ontic.platform.fleet_store"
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
