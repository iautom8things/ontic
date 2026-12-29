defmodule Ontic.OwnServers.AllowancesTest do
  # What the owner allowed in a thread, kept in the database: when it counts again, whose it
  # is and what ends it. Claude's files are real, and a live session's gate row stands in for
  # the program that reads them.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  import ExUnit.CaptureLog

  alias Ontic.{Agents, Holds, Ledger, OwnServers, Repo, Runtime, Threads, Workers}
  alias Ontic.Holds.Hold
  alias Ontic.OwnServers.{Allowance, Allowances}
  alias Ontic.Runtime.{Gate, Launch}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @mail %{"command" => "mail-mcp", "args" => ["-v"], "env" => %{"TOKEN" => "made-up-secret"}}

  setup do
    %{agent: agent, project: project} = env_pm!()
    root = Ontic.TestTmp.physical_dir!("own-allowances")
    home = Path.join(root, ".claude")
    File.mkdir_p!(home)
    ctx = %{agent: agent, project: project, home: home, state: Path.join(root, ".claude.json")}
    mail!(ctx, @mail)
    :ok = OwnServers.set(:owner, :all, true)
    ctx
  end

  defp mail!(ctx, definition), do: put!(ctx, %{"mcpServers" => %{"mail" => definition}})
  defp put!(ctx, state), do: File.write!(ctx.state, Jason.encode!(state))

  defp launch(ctx) do
    %Launch{
      session_id: "s",
      harness: :claude,
      executable: "claude",
      argv: [],
      env: [],
      cwd: ctx[:cwd] || ctx.home,
      profile: "personal",
      profile_home: ctx.home,
      own_servers: %{on?: true, skip: [], hooks_off?: false, note: nil}
    }
  end

  # A session of `agent` as it opens and hears from Claude where its servers are from.
  defp open!(ctx, opts \\ [], sources \\ %{"mail" => "user"}) do
    {agent, opts} = Keyword.pop(opts, :agent, ctx.agent)
    id = start!(agent, opts)
    {:ok, :ask} = Runtime.Session.set_permission(id, :ask)
    Rows.update(id, &Map.merge(&1, %{harness: :claude, own_servers?: true, own_reads: %{}}))
    Allowances.opened(Repo.get!(Session, id), launch(ctx))
    report!(ctx, id, sources)
    id
  end

  defp report!(ctx, id, sources \\ %{"mail" => "user"}) do
    Rows.update(id, &Map.put(&1, :own_sources, sources))
    Allowances.checked(id, launch(ctx))
  end

  defp close!(id) do
    Runtime.end_session(id)
    assert eventually(fn -> Rows.get(id) == nil end)
  end

  defp call(id, server \\ "mail") do
    row = Rows.get(id)

    row
    |> Gate.check(%{
      "tool" => "mcp__#{server}__send",
      "tool_use_id" => "toolu_#{System.unique_integer([:positive])}",
      "input" => %{"to" => "ada@example.test"},
      "mcp_server" => %{"name" => server, "source" => row.own_sources[server]}
    })
    |> elem(0)
  end

  defp allow!(id, server \\ "mail") do
    assert call(id, server) == :hold
    held = from h in Hold, where: h.session_id == ^id, order_by: [desc: h.n], limit: 1
    {:ok, _} = Holds.approve(:owner, Repo.one!(held), scope: :session)
    assert call(id, server) == :allow
  end

  defp stored(kind, id),
    do: Repo.all(from a in Allowance, where: a.kind == ^kind and a.thing_id == ^id)

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "it counts in the next session of the agent, with nothing left in memory", ctx do
    id = open!(ctx)
    allow!(id)
    close!(id)
    refute Rows.server_allowed?(id, "mail")
    assert Allowances.allowed({:agent, ctx.agent.id}) == ["mail"]
    assert ctx |> open!() |> call() == :allow
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "another argument or another variable asks again, another value of one does not", ctx do
    id = open!(ctx)
    allow!(id)
    close!(id)

    for {definition, answer} <- [
          {%{@mail | "args" => ["-v", "--all"]}, :hold},
          {%{@mail | "env" => %{"KEY" => "made-up-secret"}}, :hold},
          {%{@mail | "env" => %{"TOKEN" => "rotated"}}, :allow}
        ] do
      mail!(ctx, definition)
      id = open!(ctx)
      assert call(id) == answer
      close!(id)
    end
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a file that changes while the session runs ends the yes at the next report", ctx do
    id = open!(ctx)
    allow!(id)

    mail!(ctx, %{@mail | "command" => "other"})
    report!(ctx, id)
    assert call(id) == :hold
    refute Allowances.allowable?(id, "mail")

    # The program still runs the one the owner allowed.
    mail!(ctx, @mail)
    report!(ctx, id)
    assert call(id) == :allow
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "with a file Ontic cannot read, or a server that no file has, it asks", ctx do
    id = open!(ctx)
    allow!(id)

    File.write!(ctx.state, "{not json")
    report!(ctx, id)
    assert call(id) == :hold
    close!(id)
    id = open!(ctx)
    assert call(id) == :hold
    refute Allowances.allowable?(id, "mail")
    close!(id)

    put!(ctx, %{})
    assert ctx |> open!() |> call() == :hold
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "no value of a variable or a header reaches the row, the ledger or the log", ctx do
    mail!(ctx, Map.put(@mail, "headers", %{"X-Key" => "made-up-header"}))

    log =
      capture_log(fn ->
        id = open!(ctx)
        allow!(id)
        refute inspect(Rows.get(id)) =~ "made-up"
      end)

    refute log =~ "made-up"
    assert [%Allowance{server: "mail", digest: digest}] = stored(:agent, ctx.agent.id)
    assert digest =~ ~r/\A[0-9a-f]{64}\z/
    refute inspect(table_texts()) =~ "made-up-"
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  @tag spec: "ontic.runtime.own_servers.local"
  test "one that became a connector, a project's or an outbox server is not let through", ctx do
    id = open!(ctx)
    allow!(id)

    for source <- ["claudeai", "plugin", "managed", "project", nil] do
      report!(ctx, id, %{"mail" => source})
      assert call(id) == :hold
    end

    # Rows that say yes to these names change nothing either.
    [%{digest: digest}] = stored(:agent, ctx.agent.id)

    for name <- ~w(slack jira mcpd-questions),
        do:
          Repo.insert!(%Allowance{
            kind: :agent,
            thing_id: ctx.agent.id,
            server: name,
            digest: digest
          })

    put!(ctx, %{"mcpServers" => Map.new(~w(slack jira mcpd-questions), &{&1, @mail})})
    sources = Map.new(~w(slack jira mcpd-questions), &{&1, "user"})
    close!(id)
    id = open!(ctx, [], sources)
    assert Rows.server_allowed?(id, "slack")
    for name <- Map.keys(sources), do: assert(call(id, name) == :hold)
  end

  # The owner approves a project's servers in Claude, in a file of their own.
  defp approve!(ctx, names),
    do:
      File.write!(
        Path.join(ctx.home, "settings.json"),
        Jason.encode!(%{"enabledMcpjsonServers" => names})
      )

  defp project!(ctx, definition) do
    repo = Path.join(Path.dirname(ctx.home), "repo")
    File.mkdir_p!(repo)
    json = Jason.encode!(%{"mcpServers" => %{"build" => definition}})
    File.write!(Path.join(repo, ".mcp.json"), json)
    Map.put(ctx, :cwd, repo)
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "an approved server of a project asks again once its .mcp.json changed", ctx do
    approve!(ctx, ["build"])
    ctx = project!(ctx, @mail)
    sources = %{"build" => "project"}
    id = open!(ctx, [], sources)
    allow!(id, "build")
    close!(id)
    id = open!(ctx, [], sources)
    assert call(id, "build") == :allow

    project!(ctx, %{@mail | "args" => ["-v", "--all"]})
    report!(ctx, id, sources)
    assert call(id, "build") == :hold
    close!(id)
    assert ctx |> open!([], sources) |> call("build") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  @tag spec: "ontic.runtime.own_servers.project_servers"
  test "a project's server lets nothing through once its approval in Claude is taken back", ctx do
    approve!(ctx, ["build"])
    ctx = project!(ctx, @mail)
    sources = %{"build" => "project"}
    id = open!(ctx, [], sources)
    allow!(id, "build")

    # Also while a program still runs it and says so.
    approve!(ctx, [])
    report!(ctx, id, sources)
    assert call(id, "build") == :hold
    refute Allowances.allowable?(id, "build")
    close!(id)
    id = open!(ctx, [], sources)
    assert [%{server: "build"}] = stored(:agent, ctx.agent.id)
    refute Rows.server_allowed?(id, "build")
    assert call(id, "build") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "another thread, the agent's own chat and another agent start without it", ctx do
    {:ok, thread} = Threads.create(ctx.project, %{}, by: :owner)
    {:ok, other} = Threads.create(ctx.project, %{}, by: :owner)
    agent = Agents.get(thread.agent_id)
    id = open!(ctx, agent: agent, thread_id: thread.id)
    allow!(id)
    assert [_] = stored(:thread, thread.id)

    assert ctx |> open!(agent: agent, thread_id: other.id) |> call() == :hold
    assert ctx |> open!(agent: agent) |> call() == :hold

    {:ok, %{agent: second}} =
      Agents.create(:owner, %{
        slug: env_slug() <> "-second",
        name: "Second",
        kind: :chat,
        project_id: ctx.project.id,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    assert ctx |> open!(agent: second) |> call() == :hold
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "a worker, a helper and a chat each hold their own, and a trial holds none", ctx do
    worker = worker!("bw-own#{System.unique_integer([:positive])}")
    session = %{kind: :worker, ticket_ref: worker.ticket_ref, agent_id: ctx.agent.id}
    assert Allowances.holder(session) == {:worker, worker.id}
    # Never the template all workers share.
    assert Allowances.holder(%{session | ticket_ref: "bw-none"}) == nil
    helper = %{kind: :helper, id: "h", agent_id: ctx.agent.id}
    assert Allowances.holder(helper) == {:helper, "h"}
    chat = %{kind: :chat, thread_id: nil, agent_id: "a"}
    assert Allowances.holder(chat) == {:agent, "a"}
    assert Allowances.holder(%{chat | thread_id: "t"}) == {:thread, "t"}
    assert Allowances.holder(%{kind: :eval, id: "e"}) == nil
  end

  @tag spec: "ontic.runtime.own_servers.allowance_ends"
  test "Ask again deletes it with no session live, and an unused Allow once with it", ctx do
    id = open!(ctx)
    assert call(id) == :hold
    {:ok, once} = Holds.approve(:owner, Repo.get_by!(Hold, session_id: id))
    allow_other!(id)
    close!(id)

    assert Allowances.ask_again(:owner, {:agent, ctx.agent.id}, "mail") == :ok
    assert stored(:agent, ctx.agent.id) == []
    assert Repo.reload!(once).used_at
    assert ctx |> open!() |> call() == :hold
  end

  # Allows the server through another call, so the Allow once before stays unused.
  defp allow_other!(id) do
    :hold =
      id
      |> Rows.get()
      |> Gate.check(%{
        "tool" => "mcp__mail__drop",
        "tool_use_id" => "toolu_other",
        "input" => %{},
        "mcp_server" => %{"name" => "mail", "source" => "user"}
      })
      |> elem(0)

    waiting = Repo.get_by!(Hold, session_id: id, status: :pending)
    {:ok, _} = Holds.approve(:owner, waiting, scope: :session)
  end

  @tag spec: "ontic.runtime.own_servers.allowance_ends"
  test "a switch turned off drops what it turns off, and nothing that stays on", ctx do
    {:ok, thread} = Threads.create(ctx.project, %{}, by: :owner)
    agent = Agents.get(thread.agent_id)
    {own, chat} = {{:thread, thread.id}, {:agent, agent.id}}

    # An idle session ends when its switch goes off, so each look opens what is not live.
    look = fn opts ->
      id = Runtime.lookup(opts[:key]) || open!(ctx, Keyword.delete(opts, :key))
      {id, call(id)}
    end

    in_thread = [key: own, agent: agent, thread_id: thread.id]
    in_chat = [key: {:chat, agent.slug}, agent: agent]
    again = fn -> for at <- [in_thread, in_chat], {id, :hold} <- [look.(at)], do: allow!(id) end
    both = fn -> {Allowances.allowed(own), Allowances.allowed(chat)} end
    again.()
    assert both.() == {["mail"], ["mail"]}

    # The thread's own switch. A session that still runs a turn loses it at once.
    {id, :allow} = look.(in_thread)
    Rows.update(id, &Map.put(&1, :own_servers?, false))
    :ok = OwnServers.set(:owner, own, false)
    assert both.() == {[], ["mail"]}
    assert Rows.get(id) != nil
    refute Rows.server_allowed?(id, "mail")
    Rows.update(id, &Map.put(&1, :own_servers?, true))

    # The agent's, for its chat and a thread that follows it.
    :ok = OwnServers.set(:owner, own, nil)
    again.()
    assert both.() == {["mail"], ["mail"]}
    :ok = OwnServers.set(:owner, chat, false)
    assert both.() == {[], []}

    # The setting, and not for a thread with a pick of its own.
    :ok = OwnServers.set(:owner, chat, nil)
    :ok = OwnServers.set(:owner, own, true)
    again.()
    :ok = OwnServers.set(:owner, :all, false)
    assert both.() == {["mail"], []}

    # As the default counts as off once the default is.
    :ok = OwnServers.set(:owner, own, nil)
    assert both.() == {[], []}
    :ok = OwnServers.set(:owner, :all, true)
    assert {_id, :hold} = look.(in_thread)
    assert {_id, :hold} = look.(in_chat)
  end

  @tag spec: "ontic.runtime.own_servers.allowance_ends"
  test "settling a thread keeps it, archiving deletes it", ctx do
    {:ok, thread} = Threads.create(ctx.project, %{}, by: :owner)
    agent = Agents.get(thread.agent_id)
    ctx |> open!(agent: agent, thread_id: thread.id) |> allow!()

    {:ok, _} = Threads.settle(thread)
    assert Allowances.allowed({:thread, thread.id}) == ["mail"]
    {:ok, archived} = Threads.archive(thread)
    assert Allowances.allowed({:thread, thread.id}) == []

    # An agent's archive ends the same way.
    {:ok, _} = Threads.unarchive(archived)
    row!(:thread, thread.id)
    Threads.finish_agent_archive(archived)
    assert Allowances.allowed({:thread, thread.id}) == []

    row!(:agent, ctx.agent.id)
    {:ok, _} = Agents.archive(:owner, ctx.agent)
    assert Allowances.allowed({:agent, ctx.agent.id}) == []
  end

  defp row!(kind, id),
    do: Repo.insert!(%Allowance{kind: kind, thing_id: id, server: "mail", digest: "d"})

  defp worker!(ref) do
    worker = %Worker{ticket_ref: ref, title: "A job", repo: "/tmp/job", status: :started}

    {:ok, {_, worker}} =
      Ledger.transact({:system, :test}, "A worker", fn _ -> Repo.insert(worker) end)

    worker
  end

  @tag spec: "ontic.runtime.own_servers.allowance_ends"
  test "stopping a worker deletes it", _ctx do
    worker = worker!("bw-own#{System.unique_integer([:positive])}")
    row!(:worker, worker.id)
    row!(:worker, Ecto.UUID.generate())
    assert {:ok, _} = Workers.stop(Workers.owner(), worker.ticket_ref)
    assert stored(:worker, worker.id) == []
    assert Repo.aggregate(Allowance, :count) == 1
  end
end
