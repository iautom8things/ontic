defmodule Ontic.OwnServersTest do
  # The owner's switch for a program's own MCP servers: which pick counts, who may
  # set it, and what a live session does.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{FakeHarness, OwnServers, Repo, Runtime}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session

  @tag spec: "ontic.runtime.own_servers.nearest_wins"
  test "it is off at first, and the nearest pick wins", %{seeded: s} do
    thread = %{kind: :chat, thread_id: Ecto.UUID.generate(), agent_id: s.pm.id}
    [own, agent, :all] = chain = OwnServers.chain(thread)
    assert OwnServers.state(chain) == %{pick: nil, default: false, on?: false}

    :ok = OwnServers.set(:owner, :all, true)
    assert OwnServers.state(chain) == %{pick: nil, default: true, on?: true}
    :ok = OwnServers.set(:owner, agent, false)
    refute OwnServers.on?(thread)
    :ok = OwnServers.set({:owner, "peer:laptop"}, own, true)
    assert OwnServers.state(chain) == %{pick: true, default: false, on?: true}
    :ok = OwnServers.set(:owner, own, nil)
    refute OwnServers.on?(thread)
  end

  @tag spec: "ontic.runtime.own_servers.nearest_wins"
  test "a helper has its own and its template's, never its starter's, and a trial none", %{
    seeded: s
  } do
    :ok = OwnServers.set(:owner, {:agent, s.pm.id}, true)

    helper = %{
      kind: :helper,
      id: Ecto.UUID.generate(),
      agent_id: s.worker.id,
      parent_session_id: "p"
    }

    refute OwnServers.on?(helper)
    :ok = OwnServers.set(:owner, {:helper, helper.id}, true)
    assert OwnServers.on?(helper)

    :ok = OwnServers.set(:owner, :all, true)

    for kind <- [:eval, :extractor, :side_chat],
        do: refute(OwnServers.on?(%{kind: kind, id: "x"}))
  end

  @tag spec: "ontic.runtime.own_servers.owner_only"
  test "no agent and no system job can switch it", %{seeded: s} do
    for actor <- [
          {:agent, s.pm.id, Ecto.UUID.generate(), 1},
          {:system, :gate},
          {:remote_agent, "laptop", "pm", Ecto.UUID.generate(), :work}
        ] do
      assert OwnServers.set(actor, :all, true) == {:error, :owner_only}
    end

    refute OwnServers.state([:all]).on?
  end

  @tag spec: "ontic.runtime.own_servers.switch_live"
  @tag spec: "ontic.runtime.own_servers.off_is_today"
  test "a live thread says so, starts its program again and keeps its conversation", %{fake: fake} do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    say!(id, "m-1", "!reply hello")
    await_event(id, {:turn_done, _})
    [first] = FakeHarness.starts(fake.log)
    assert "--strict-mcp-config" in first["argv"]
    refute Rows.get(id).own_servers?

    :ok = OwnServers.set(:owner, {:agent, agent.id}, true)
    await_event(id, {:notice, %{text: "Your MCP servers: on from the next turn." <> _}})
    assert eventually(fn -> Repo.get!(Session, id).status == :ended end)
    before = Repo.get!(Session, id)

    {:ok, next} = Runtime.start_session(agent.id, kind: :chat)
    assert eventually(fn -> length(FakeHarness.starts(fake.log)) == 2 end)
    second = List.last(FakeHarness.starts(fake.log))
    refute "--strict-mcp-config" in second["argv"]
    assert before.harness_session_id in second["argv"]
    assert Rows.get(next).own_servers?
  end
end
