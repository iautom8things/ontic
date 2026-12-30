defmodule Ontic.Fleet.FactSyncTest do
  # When a run starts, and with which machine.
  # The sync has one process and one name, so no two of its files run at once.
  use Ontic.DataCase, async: true, group: :fact_sync

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.fact_sync"

  alias Ontic.{FleetStub, Instances}
  alias Ontic.Fleet.FactSync

  setup do
    FleetStub.use_stub!()
    :ok
  end

  defp link!(entry \\ %{}) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = Map.merge(%{name: "annex", ssh_target: "me@annex", allowed_domains: [:work]}, entry)
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  test "facts cross only a link with their domain, with a machine that may read here" do
    assert FactSync.domains("annex") == []

    link!()
    assert FactSync.allowed?("annex", :work)
    refute FactSync.allowed?("annex", :personal)

    # This machine opens the link then, so the other one needs no call.
    for entry <- [
          %{enabled: false, they_connect: true},
          %{may_call_here: false, may_ask_here: true}
        ] do
      link!(entry)
      assert FactSync.domains("annex") == [:work]
    end

    # Without a word on reading it is what calling is.
    for entry <- [%{enabled: false}, %{may_ask_here: false}, %{may_call_here: false}] do
      link!(entry)
      assert FactSync.domains("annex") == []
    end
  end

  test "only a changed fact asks for a run, and an older machine takes none" do
    assert FactSync.changed?({:ledger_changed, %{tables: ["facts", "nodes"]}})
    refute FactSync.changed?({:ledger_changed, %{tables: ["nodes"]}})
    refute FactSync.changed?({:thread_changed, :lead})

    assert FactSync.takes?(%{snapshot: %{"capabilities" => %{"fact_sync" => true}}})
    refute FactSync.takes?(%{snapshot: %{"capabilities" => %{}}})
    refute FactSync.takes?(%{snapshot: nil})
  end

  test "a machine that only connects here is asked over its events to run" do
    file = Path.join(Ontic.TestTmp.dir!("fact-sync"), "standing.json")
    Ontic.TestEnv.put(FactSync, on: true, file: file)
    Phoenix.PubSub.subscribe(Ontic.PubSub, FactSync.ask_topic())
    start_supervised!({FactSync, callers: [self()]})

    FactSync.soon("annex")
    assert_receive {:facts_asked, _name} = message
    assert FactSync.asked?(message, "annex")
    refute FactSync.asked?(message, "attic")

    FactSync.soon()
    assert_receive {:facts_asked, :all, _online} = message
    assert FactSync.asked?(message, "attic")
    refute FactSync.asked?({:facts_asked, :all, MapSet.new(["attic"])}, "attic")
    refute FactSync.asked?({:thread_changed, :lead}, "annex")
  end

  test "it is off, so nothing starts" do
    refute FactSync.on?()
    assert FactSync.children() == []
    assert FactSync.soon("annex") == :ok
    assert FactSync.standing(Ecto.UUID.generate()) == []
  end
end
