defmodule Ontic.OwnServers.ThreadAllowTest do
  # Allow in this thread: what the owner's tap lets through, how they take it back and
  # when it ends. A live session's gate row stands in for a program with own servers.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Holds, OwnServers, Repo, Runtime}
  alias Ontic.Holds.Hold
  alias Ontic.Ledger.Change
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows

  @sources %{"mail" => "user", "notes" => "local", "calendar" => "claudeai", "odd" => nil}

  setup do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    own!(id)
    %{agent: agent, id: id}
  end

  defp own!(id) do
    row = %{harness: :claude, own_servers?: true, own_reads: %{}, own_sources: @sources}
    Rows.update(id, &Map.merge(&1, row))

    Rows.put_mcp_status(id, %{
      servers:
        for {name, source} <- @sources do
          %{name: name, status: :connected, tools: 1, own?: true, reads: [], source: source}
        end
    })
  end

  defp call(id, server, input \\ %{"to" => "ada@example.test"}) do
    n = System.unique_integer([:positive])

    id
    |> Rows.get()
    |> Gate.check(%{
      "tool" => "mcp__#{server}__send",
      "tool_use_id" => "toolu_#{n}",
      "input" => input,
      "mcp_server" => %{"name" => server, "source" => @sources[server]}
    })
    |> elem(0)
  end

  defp hold(id),
    do: Repo.one!(from h in Hold, where: h.session_id == ^id, order_by: [desc: h.n], limit: 1)

  defp allow!(id, server) do
    assert call(id, server) == :hold
    {:ok, hold} = Holds.approve(:owner, hold(id), scope: :session, via: :ontic)
    hold
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "the owner's tap lets that one server run, with any tool input, until they take it back",
       %{id: id} do
    hold = allow!(id, "mail")
    assert hold.result == "Allowed in this thread."
    assert_receive {:session, ^id, {:mcp_status, status}}
    assert OwnServers.allowed_in(status) == ["mail"]
    assert_receive {:session, ^id, :own_servers}

    assert call(id, "mail") == :allow
    assert call(id, "mail", %{"to" => "eve@example.test"}) == :allow
    assert call(id, "notes") == :hold

    assert OwnServers.ask_again({:owner, "a linked machine"}, id, "mail") == :ok
    assert OwnServers.allowed(id) == []

    assert Repo.exists?(
             from c in Change, where: c.reason == "Took back Allow in this thread for mail"
           )

    # No one-time allowance is left over from the tap.
    assert call(id, "mail") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "Allow once still covers one exact call", %{id: id} do
    assert call(id, "mail") == :hold
    {:ok, _} = Holds.approve(:owner, hold(id))
    assert call(id, "mail") == :allow
    assert call(id, "mail") == :hold
    assert OwnServers.allowed(id) == []
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "only the owner allows a server and takes it back", %{id: id, agent: agent} do
    assert call(id, "mail") == :hold

    for actor <- [
          {:agent, agent.id, id, 1},
          {:system, :gate},
          {:remote_agent, "laptop", "pm", id, :work}
        ] do
      assert Holds.approve(actor, hold(id), scope: :session) == {:error, :owner_only}
      assert OwnServers.ask_again(actor, id, "mail") == {:error, :owner_only}
    end

    assert call(id, "mail") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  @tag spec: "ontic.runtime.own_servers.local"
  test "a connector and an unplaced server never offer it and never take it", %{id: id} do
    for server <- ["calendar", "odd"] do
      assert call(id, server) == :hold
      hold = hold(id)
      assert Holds.thread_server(hold) == nil

      for opts <- [[scope: :session], [scope: :session, via: :ontic]],
          do: assert(Holds.approve(:owner, hold, opts) == {:error, :not_offered})

      # Not even with the server's name on the list.
      :ok = Rows.allow_server(id, server)
      assert call(id, server) == :hold
    end
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "it ends with the session, and a tap after that allows nothing", %{id: id, agent: agent} do
    allow!(id, "mail")
    assert call(id, "notes") == :hold
    late = hold(id)

    Runtime.end_session(id)
    await_status(id, :ended)
    assert eventually(fn -> Rows.get(id) == nil end)
    refute Rows.server_allowed?(id, "mail")

    assert {:error, {:refused, "Its session has ended." <> _}} =
             Holds.approve(:owner, late, scope: :session)

    assert Repo.get!(Hold, late.id).status == :pending
    assert Rows.allow_server(id, "mail") == {:error, :not_live}

    next = start!(agent)
    own!(next)
    assert call(next, "mail") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  test "Run free asks nothing for a local server, and Ask me asks again after it", %{id: id} do
    assert call(id, "mail") == :hold

    {:ok, mode} = Runtime.Session.set_permission(id, :run_free)
    assert mode in [:run_free, :gate_answered]
    assert call(id, "mail") == :allow
    assert call(id, "notes") == :allow
    assert call(id, "calendar") == :hold
    assert call(id, "odd") == :hold

    {:ok, :ask} = Runtime.Session.set_permission(id, :ask)
    assert OwnServers.allowed(id) == []
    assert call(id, "mail") == :hold
    assert call(id, "notes") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.evidence"
  test "a call that ran without a question stands in the thread", %{id: id} do
    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    assert call(id, "mail") == :allow
    say!(id, "m-1", "!tool mcp__mail__send ada@example.test\n!tool_done Sent\n!reply done")

    %{event: {:tool_started, %{call_id: call}}} =
      await_event(id, {:tool_started, %{name: "mcp__mail__send"}})

    await_event(id, {:turn_done, _})

    assert %{name: "mcp__mail__send", output: "Sent", status: :completed} =
             Runtime.Session.call_detail(id, call)
  end
end
