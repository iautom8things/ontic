defmodule Ontic.OwnServers.ThreadAllowTest do
  # Allow in this thread: what the owner's tap lets through, how they take it back and
  # when it ends. A live session's gate row stands in for a program with own servers.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  alias Ontic.{Agents, Holds, OwnServers, Repo, Runtime, Threads}
  alias Ontic.Holds.Hold
  alias Ontic.Ledger.Change
  alias Ontic.OwnServers.Allowances
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session
  alias OnticWeb.ObjectComponents

  @sources %{
    "mail" => "user",
    "notes" => "local",
    "slack" => "user",
    "calendar" => "claudeai",
    "odd" => nil
  }

  setup do
    %{agent: agent, project: project} = env_pm!()
    :ok = OwnServers.set(:owner, :all, true)
    id = start!(agent)
    own!(id)
    %{agent: agent, project: project, id: id}
  end

  defp own!(id) do
    # Only a local server has a setup. The connector's stands for one Ontic got wrong.
    run = &%{"command" => &1}
    local = claude_servers!(id, Map.new(~w(mail slack), &{&1, run.(&1)}), %{"notes" => run.("n")})
    setup = Map.put(local, {"calendar", "claudeai"}, "as-calendar")

    row = %{
      harness: :claude,
      own_servers?: true,
      own_reads: %{},
      own_sources: @sources,
      own_reported: @sources,
      own_holder: Allowances.holder(Repo.get!(Session, id)),
      own_digests: setup,
      own_same: setup
    }

    Rows.update(id, &Map.merge(&1, row))
    Allowances.load(id)

    Rows.put_mcp_status(id, %{
      servers:
        for {name, source} <- @sources do
          %{name: name, status: :connected, tools: 1, own?: true, reads: [], source: source}
        end
    })
  end

  # What the gate lets through now, as the pages read it.
  defp allowed(id), do: id |> Rows.mcp_status() |> allowed_in()
  defp allowed_in(status), do: for(%{allowed?: true, name: name} <- status.servers, do: name)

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

  defp held!(id, server, input \\ %{"to" => "ada@example.test"}) do
    assert call(id, server, input) == :hold
    hold(id)
  end

  defp once!(id, server) do
    {:ok, hold} = Holds.approve(:owner, held!(id, server))
    hold
  end

  defp run_free!(id) do
    {:ok, mode} = Runtime.Session.set_permission(id, :run_free)
    assert Gate.run_free?(%{mode: mode})
  end

  defp allow!(id, server) do
    assert call(id, server) == :hold
    {:ok, hold} = Holds.approve(:owner, hold(id), scope: :session, via: :ontic)
    hold
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "the owner's tap lets that one server run, with any tool input, until they take it back",
       %{id: id, agent: agent} do
    hold = allow!(id, "mail")
    assert hold.result == "Allowed in this thread."
    assert_receive {:session, ^id, {:mcp_status, status}}
    assert allowed_in(status) == ["mail"]
    assert_receive {:session, ^id, :own_servers}

    assert call(id, "mail") == :allow
    assert call(id, "mail", %{"to" => "eve@example.test"}) == :allow
    assert call(id, "notes") == :hold

    assert Allowances.ask_again({:owner, "a linked machine"}, {:agent, agent.id}, "mail") == :ok
    assert allowed(id) == []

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
    assert allowed(id) == []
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
      assert Allowances.ask_again(actor, {:agent, agent.id}, "mail") == {:error, :owner_only}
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
      :ok = Rows.allow_servers(id, %{server => "as-" <> server})
      assert call(id, server) == :hold
    end
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "a tap after the session ended allows nothing, and what was allowed before stays",
       %{id: id, agent: agent} do
    allow!(id, "mail")
    assert call(id, "notes") == :hold
    late = hold(id)

    Runtime.end_session(id)
    await_status(id, :ended)
    assert eventually(fn -> Rows.get(id) == nil end)
    refute Rows.server_allowed?(Rows.get(id), "mail", "user")

    assert {:error, {:refused, "Its session has ended." <> _}} =
             Holds.approve(:owner, late, scope: :session)

    assert Repo.get!(Hold, late.id).status == :pending
    assert Rows.allow_servers(id, %{"mail" => "as-mail"}) == {:error, :not_live}

    next = start!(agent)
    own!(next)
    assert call(next, "mail") == :allow
    assert call(next, "notes") == :hold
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
    assert allowed(id) == []
    assert call(id, "mail") == :hold
    assert call(id, "notes") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "a server the owner allowed stays allowed and listed through Run free and back",
       %{id: id, agent: agent} do
    allow!(id, "mail")
    run_free!(id)
    assert call(id, "mail") == :allow
    assert call(id, "notes") == :allow

    {:ok, :ask} = Runtime.Session.set_permission(id, :ask)
    assert allowed(id) == ["mail"]
    assert call(id, "mail") == :allow
    assert call(id, "notes") == :hold

    assert Allowances.ask_again(:owner, {:agent, agent.id}, "mail") == :ok
    assert call(id, "mail") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  test "Run free settles what waits for a local server and tells the agent, and no other hold",
       %{id: id} do
    local = for server <- ["mail", "notes"], do: held!(id, server)
    strict = for server <- ["calendar", "odd", "slack"], do: held!(id, server)

    run_free!(id)

    for hold <- local do
      settled = Repo.reload!(hold)
      assert %{status: :approved, result: "Run free let it run."} = settled
      assert ObjectComponents.receipt_text(settled) =~ ~r/\ARun free let it run /

      assert [job] =
               Enum.filter(
                 all_enqueued(worker: Holds.Notify),
                 &(&1.args["message_id"] == "hold-decision:" <> hold.id)
               )

      assert job.args["session_id"] == id
      assert job.args["text"] =~ "Hold #{hold.ref} no longer waits"
      refute job.args["text"] =~ "approved"
    end

    for hold <- strict, do: assert(Repo.reload!(hold).status == :pending)
    assert length(all_enqueued(worker: Holds.Notify)) == 2

    # It left nothing to spend later.
    {:ok, :ask} = Runtime.Session.set_permission(id, :ask)
    assert call(id, "mail") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  test "an Allow once is used up when its call runs under Run free", %{id: id} do
    once = once!(id, "mail")
    run_free!(id)
    assert call(id, "mail") == :allow
    assert Repo.reload!(once).used_at

    {:ok, :ask} = Runtime.Session.set_permission(id, :ask)
    assert call(id, "mail") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  test "an Allow once that never ran ends on the way back to Ask me, another tool's stays",
       %{id: id} do
    once = once!(id, "mail")
    others = [once!(id, "calendar"), once!(id, "slack")]
    run_free!(id)
    {:ok, :ask} = Runtime.Session.set_permission(id, :ask)

    assert ObjectComponents.receipt_text(Repo.reload!(once)) ==
             "Approved, but it did not run. It asks again now."

    assert call(id, "mail") == :hold
    for hold <- others, do: assert(Repo.reload!(hold).used_at == nil)
    assert call(id, "calendar") == :allow
    assert call(id, "slack") == :allow
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "Ask again leaves no Allow once behind for that server, and keeps another server's",
       %{id: id, agent: agent, project: project} do
    first = held!(id, "mail")
    second = held!(id, "mail", %{"to" => "eve@example.test"})
    notes = once!(id, "notes")

    {:ok, thread} = Threads.create(project, %{}, by: :owner)
    neighbour = start!(Agents.get(thread.agent_id), thread_id: thread.id)
    assert neighbour != id
    {:ok, :ask} = Runtime.Session.set_permission(neighbour, :ask)
    own!(neighbour)
    theirs = once!(neighbour, "mail")

    {:ok, _} = Holds.approve(:owner, first)
    {:ok, _} = Holds.approve(:owner, second, scope: :session)
    assert Allowances.ask_again(:owner, {:agent, agent.id}, "mail") == :ok

    assert call(id, "mail") == :hold
    assert call(id, "mail", %{"to" => "eve@example.test"}) == :hold
    assert Repo.reload!(notes).used_at == nil
    assert Repo.reload!(theirs).used_at == nil
    assert call(id, "notes") == :allow
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  test "an Allow once is used up when its call runs by Allow in this thread", %{id: id} do
    once = once!(id, "mail")

    {:ok, _} =
      Holds.approve(:owner, held!(id, "mail", %{"to" => "eve@example.test"}), scope: :session)

    assert call(id, "mail") == :allow
    assert %{used_at: %DateTime{}, result: result} = Repo.reload!(once)
    refute result == "Approved, but it did not run. It asks again now."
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
