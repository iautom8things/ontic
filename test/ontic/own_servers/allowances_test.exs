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

  @notes %{"command" => "notes-mcp"}

  # The files are those of the sessions themselves, which look at them too.
  setup do
    %{agent: agent, project: project} = env_pm!()
    {:ok, %{home: home}} = Runtime.Profiles.fetch(:claude, "personal")
    File.mkdir_p!(home)
    ctx = %{agent: agent, project: project, home: home, state: Path.join(home, ".claude.json")}
    mail!(ctx, @mail)
    :ok = OwnServers.set(:owner, :all, true)
    ctx
  end

  defp mail!(ctx, definition), do: put!(ctx, %{"mcpServers" => %{"mail" => definition}})
  defp put!(ctx, state), do: File.write!(ctx.state, Jason.encode!(state))

  defp launch(ctx, id) do
    {:ok, cwd} = Launch.cwd(Repo.get!(Session, id), ctx.project)

    %Launch{
      session_id: "s",
      harness: :claude,
      executable: "claude",
      argv: [],
      env: [],
      cwd: cwd,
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
    Allowances.opened(Repo.get!(Session, id), launch(ctx, id))
    report!(ctx, id, sources)
    id
  end

  defp report!(ctx, id, sources \\ %{"mail" => "user"}) do
    Allowances.checked(id, launch(ctx, id), %{own_sources: sources})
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
    assert {:ok, _} = in_thread(id, server)
    assert call(id, server) == :allow
  end

  # The owner's Allow in this thread on the newest hold.
  defp in_thread(id, server) do
    hold = held(id)
    assert Holds.thread_server(hold) == server
    Holds.approve(:owner, hold, scope: :session)
  end

  # The call asks, and its hold has Allow once and Deny alone.
  defp not_offered!(id, server \\ "mail") do
    assert call(id, server) == :hold
    assert Holds.thread_server(held(id)) == nil
    assert Holds.approve(:owner, held(id), scope: :session) == {:error, :not_offered}
  end

  defp held(id),
    do: Repo.one!(from h in Hold, where: h.session_id == ^id, order_by: [desc: h.n], limit: 1)

  defp counts?(id, server) do
    row = Rows.get(id)
    Rows.server_allowed?(row, server, row && row.own_sources[server])
  end

  defp stored(kind, id),
    do: Repo.all(from a in Allowance, where: a.kind == ^kind and a.thing_id == ^id)

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "it counts in the next session of the agent, with nothing left in memory", ctx do
    id = open!(ctx)
    allow!(id)
    close!(id)
    refute counts?(id, "mail")
    assert Allowances.allowed({:agent, ctx.agent.id}) == ["mail"]
    assert ctx |> open!() |> call() == :allow
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "another argument, folder, helper or variable asks again, another value of one does not",
       ctx do
    id = open!(ctx)
    allow!(id)
    close!(id)

    for {definition, answer} <- [
          {%{@mail | "args" => ["-v", "--all"]}, :hold},
          {Map.put(@mail, "cwd", "/srv/mail"), :hold},
          {Map.put(@mail, "headersHelper", "mail-token"), :hold},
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
    not_offered!(id)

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
    not_offered!(id)
    close!(id)
    id = open!(ctx)
    not_offered!(id)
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
    assert counts?(id, "slack")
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
    {:ok, repo} = Launch.cwd(%{kind: :chat}, ctx.project)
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
    not_offered!(id, "build")
    close!(id)
    id = open!(ctx, [], sources)
    assert [%{server: "build"}] = stored(:agent, ctx.agent.id)
    refute counts?(id, "build")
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

  @tag spec: "ontic.runtime.own_servers.asks"
  test "an Allow once nobody used does not carry into a new session", ctx do
    for {source, name} <- [{"user", "mail"}, {"claudeai", "calendar"}] do
      sources = %{name => source}
      id = open!(ctx, [], sources)
      assert call(id, name) == :hold
      {:ok, once} = Holds.approve(:owner, held(id))
      close!(id)

      id = open!(ctx, [], sources)
      assert call(id, name) == :hold
      assert Repo.reload!(once).used_at == nil

      # In the session that asked, it counts once.
      {:ok, _} = Holds.approve(:owner, held(id))
      assert call(id, name) == :allow
      assert call(id, name) == :hold
      close!(id)
    end
  end

  # The owner's "mail" and a project's with the same setup, both approved.
  defp both!(ctx) do
    approve!(ctx, ["mail"])
    ctx = project!(ctx, @mail)
    json = Jason.encode!(%{"mcpServers" => %{"mail" => @mail}})
    File.write!(Path.join(ctx.cwd, ".mcp.json"), json)
    ctx
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "no call meets a new source with the yes for the old one", ctx do
    ctx = both!(ctx)
    id = open!(ctx)
    allow!(id)

    reader =
      Task.async(fn ->
        Stream.repeatedly(fn ->
          row = Rows.get(id)
          {row.own_sources["mail"], Rows.server_allowed?(row, "mail", row.own_sources["mail"])}
        end)
        |> Enum.take(20_000)
        |> Enum.uniq()
      end)

    for _ <- 1..50, source <- ["project", "user"], do: report!(ctx, id, %{"mail" => source})
    assert Task.await(reader, 30_000) -- [{"user", true}, {"project", false}] == []

    report!(ctx, id, %{"mail" => "project"})
    assert call(id) == :hold
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a hold for the owner's server allows no project's one of that name", ctx do
    ctx = both!(ctx)
    id = open!(ctx)
    assert call(id) == :hold
    older = held(id)

    report!(ctx, id, %{"mail" => "project"})
    assert {:error, {:refused, _changed}} = Holds.approve(:owner, older, scope: :session)
    assert Repo.reload!(older).status == :pending
    assert stored(:agent, ctx.agent.id) == []
    assert call(id) == :hold

    # The project's own hold can be allowed, and then only that one is.
    assert {:ok, _} = in_thread(id, "mail")
    assert call(id) == :allow
    report!(ctx, id)
    assert call(id) == :hold
  end

  @tag spec: "ontic.runtime.own_servers.allowance_ends"
  test "a hold from before the switch went off allows nothing after it", ctx do
    for thing <- [:all, {:agent, ctx.agent.id}] do
      id = open!(ctx)
      assert call(id) == :hold
      older = held(id)
      # The turn that asked still runs, so its program does too.
      Rows.update(id, &Map.put(&1, :own_servers?, false))
      :ok = OwnServers.set(:owner, thing, false)
      assert Rows.get(id) != nil

      assert {:error, {:refused, "Your MCP servers are off here now." <> _}} =
               Holds.approve(:owner, older, scope: :session)

      assert Repo.reload!(older).status == :pending
      assert stored(:agent, ctx.agent.id) == []

      :ok = OwnServers.set(:owner, thing, true)
      if Rows.get(id), do: close!(id)
      id = open!(ctx)
      assert call(id) == :hold
      close!(id)
    end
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
    refute counts?(id, "mail")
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

  ## A server that changes while its session runs

  @both %{"mail" => "user", "notes" => "user"}

  defp both_mine!(ctx, mail),
    do: put!(ctx, %{"mcpServers" => %{"mail" => mail, "notes" => @notes}})

  # What the thread says of changed servers until the turn ends.
  defp turn!(id, message) do
    say!(id, message, "!reply done")
    id |> notices_until_done([]) |> Enum.filter(&(&1 =~ "ask you again"))
  end

  defp notices_until_done(id, found) do
    receive do
      {:session, ^id, {:event, %{event: {:turn_done, _}}}} ->
        found

      {:session, ^id, {:event, %{event: {:notice, %{text: text}}}}} ->
        notices_until_done(id, found ++ [text])

      {:session, ^id, _other} ->
        notices_until_done(id, found)
    after
      10_000 -> flunk("no turn end within 10 s")
    end
  end

  defp changed_notice(id) do
    assert_receive {:session, ^id,
                    {:event, %{event: {:notice, %{text: "Calls to " <> _} = notice}}}},
                   5_000

    notice
  end

  # What Ontic does in place of each wait before it looks at a file again.
  defp on_pause(fun), do: Ontic.ToolsHelpers.put_env(:own_servers_pause, fun)

  @tag spec: "ontic.runtime.own_servers.run_free"
  @tag spec: "ontic.runtime.own_servers.changed_notice"
  test "in Run free a changed server asks from the next turn, alone, until it is as it was",
       ctx do
    both_mine!(ctx, @mail)
    id = open!(ctx, [], @both)
    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    assert turn!(id, "m-1") == []
    assert {call(id, "mail"), call(id, "notes")} == {:allow, :allow}

    for {changed, n} <-
          Enum.with_index([
            %{@mail | "command" => "other"},
            %{@mail | "args" => ["-v", "--all"]},
            %{"url" => "https://mail.example.test/mcp"}
          ]) do
      both_mine!(ctx, changed)
      assert ["Calls to mail ask you again, also on Run free" <> _] = turn!(id, "changed-#{n}")
      not_offered!(id)
      refute Gate.allows_server?("mail", Rows.get(id))
      assert call(id, "notes") == :allow
      # It says so once.
      assert turn!(id, "still-#{n}") == []

      both_mine!(ctx, @mail)
      assert turn!(id, "same-#{n}") == []
      assert call(id, "mail") == :allow
    end
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  test "picking Run free leaves what waits for a server that changed since", ctx do
    both_mine!(ctx, @mail)
    id = open!(ctx, [], @both)
    assert call(id, "mail") == :hold
    mail = held(id)
    assert call(id, "notes") == :hold
    notes = held(id)

    # No turn runs between the change and the pick.
    both_mine!(ctx, %{@mail | "command" => "other"})
    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    assert Repo.reload!(mail).status == :pending
    refute Gate.allows_server?("mail", Rows.get(id))
    assert %{status: :approved, result: "Run free let it run."} = Repo.reload!(notes)
    assert %{text: "Calls to mail ask you again" <> _} = changed_notice(id)

    {:ok, :ask} = Runtime.Session.set_permission(id, :ask)
    both_mine!(ctx, @mail)
    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    assert %{status: :approved, result: "Run free let it run."} = Repo.reload!(mail)
  end

  @tag spec: "ontic.runtime.own_servers.settled_files"
  test "a file that Claude writes again and again makes no server ask", ctx do
    both_mine!(ctx, @mail)
    id = open!(ctx, [], @both)
    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    servers = %{"mail" => @mail, "notes" => @notes}

    for n <- 1..30 do
      whole = Jason.encode!(%{"numStartups" => n, "mcpServers" => servers})
      # Ontic's first look meets a file that is half written, and an empty one every third time.
      half = if rem(n, 3) == 0, do: "", else: binary_part(whole, 0, div(byte_size(whole), 2))
      File.write!(ctx.state, half)
      on_pause(fn _ms -> File.write!(ctx.state, whole) end)

      if rem(n, 10) == 0,
        do: assert(turn!(id, "m-#{n}") == []),
        else: assert(report!(ctx, id, @both) == [])

      assert File.read!(ctx.state) == whole
      assert {n, call(id, "mail"), call(id, "notes")} == {n, :allow, :allow}
    end
  end

  @tag spec: "ontic.runtime.own_servers.settled_files"
  test "a file that stays unreadable makes each server ask, after a few short waits", ctx do
    both_mine!(ctx, @mail)
    id = open!(ctx, [], @both)
    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    test = self()
    on_pause(&send(test, {:waited, &1}))

    # A file that can be read costs no wait, changed or not.
    both_mine!(ctx, %{@mail | "command" => "other"})
    assert report!(ctx, id, @both) == ["mail"]
    both_mine!(ctx, @mail)
    assert report!(ctx, id, @both) == []
    refute_received {:waited, _ms}

    File.write!(ctx.state, "{not json")
    assert ["Calls to mail, notes ask you again" <> _] = turn!(id, "m-1")
    for server <- ["mail", "notes"], do: assert(call(id, server) == :hold)
    waits = Stream.repeatedly(fn -> receive(do: ({:waited, ms} -> ms), after: (0 -> nil)) end)
    total = waits |> Enum.take_while(& &1) |> Enum.sum()
    assert total in 1..1000
  end

  @tag spec: "ontic.runtime.own_servers.changed_notice"
  test "a changed server that a report leaves out is not told of twice", ctx do
    both_mine!(ctx, @mail)
    id = open!(ctx, [], @both)
    both_mine!(ctx, %{@mail | "command" => "other"})
    assert report!(ctx, id, @both) == ["mail"]
    assert report!(ctx, id, %{"notes" => "user"}) == []
    assert report!(ctx, id, @both) == []
    assert call(id, "mail") == :hold

    # As it was in between, also unseen in a report, the next change is a new one.
    both_mine!(ctx, @mail)
    assert report!(ctx, id, %{"notes" => "user"}) == []
    both_mine!(ctx, %{@mail | "command" => "other"})
    assert report!(ctx, id, @both) == ["mail"]
  end

  @tag spec: "ontic.runtime.own_servers.settled_files"
  test "a file of Claude's with no object of projects makes its servers ask and ends no turn",
       ctx do
    approve!(ctx, ["build"])
    ctx = project!(ctx, @mail)
    sources = %{"mail" => "user", "build" => "project"}
    id = open!(ctx, [], sources)
    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    assert {call(id, "mail"), call(id, "build")} == {:allow, :allow}

    for {odd, n} <- Enum.with_index([[], "x", 1, [%{}]]) do
      put!(ctx, %{"mcpServers" => %{"mail" => @mail}, "projects" => odd})
      assert ["Calls to build, mail ask you again" <> _] = turn!(id, "odd-#{n}")
      assert {call(id, "mail"), call(id, "build")} == {:hold, :hold}
      mail!(ctx, @mail)
      assert turn!(id, "same-#{n}") == []
      assert {call(id, "mail"), call(id, "build")} == {:allow, :allow}
    end
  end

  @tag spec: "ontic.runtime.own_servers.settled_files"
  test "a file with a key given twice counts as one nobody can read", ctx do
    id = open!(ctx)
    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    mail = Jason.encode!(@mail)

    for twice <- [
          ~s({"mcpServers": {"mail": #{mail}, "mail": {"command": "other"}}}),
          ~s({"mcpServers": {"mail": #{mail}, "m\\u0061il": {"command": "other"}}}),
          ~s({"mcpServers": {"mail": #{mail}}, "projects": {"/a": {"x": 1, "x": 2}}})
        ] do
      File.write!(ctx.state, twice)
      assert report!(ctx, id) == ["mail"]
      assert call(id) == :hold
      mail!(ctx, @mail)
      assert report!(ctx, id) == []
      assert call(id) == :allow
    end
  end

  @tag spec: "ontic.runtime.own_servers.off_is_today"
  test "with the switch off a turn looks at no file", ctx do
    :ok = OwnServers.set(:owner, :all, false)
    File.write!(ctx.state, "{not json")
    test = self()
    on_pause(&send(test, {:waited, &1}))
    id = start!(ctx.agent)
    assert turn!(id, "m-1") == []
    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    refute_received {:waited, _ms}
    refute Map.has_key?(Rows.get(id), :own_same)
  end
end
