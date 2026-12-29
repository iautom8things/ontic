defmodule Ontic.OwnServers.AntigravityTest do
  # Which of agy's own MCP servers are the owner's, which are the project's, and whether agy
  # still asks before each call. The names and places are those agy 1.6.4 showed with stand-in
  # servers in a home of its own.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.Harness.Antigravity.Hook
  alias Ontic.OwnServers.{Antigravity, Digest}
  alias Ontic.Runtime.Launch

  setup do
    # What a test puts in the config stays out of the tests beside it.
    Ontic.TestEnv.mark_async()
    home = Ontic.TestTmp.dir!("agy-own-home")
    repo = Ontic.TestTmp.dir!("agy-own-repo")
    File.mkdir_p!(Path.join(repo, ".git"))
    cwd = Path.join(repo, "apps/web")
    File.mkdir_p!(cwd)
    Ontic.TestEnv.put(Ontic.Harness.Antigravity, home: home)
    %{home: home, repo: repo, cwd: cwd}
  end

  defp put!(folder, path, content) do
    path = Path.join(folder, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, if(is_binary(content), do: content, else: Jason.encode!(content)))
    path
  end

  defp servers(names), do: %{"mcpServers" => Map.new(names, &{&1, %{"command" => "true"}})}
  defp source(plan), do: Map.new(plan.servers, &{&1.name, &1.source})

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "only a local server has a digest, and none has one when a file cannot be read", ctx do
    launch = %Launch{
      session_id: "s",
      harness: :antigravity,
      executable: "agy",
      argv: [],
      env: [],
      cwd: ctx.cwd,
      profile: "personal"
    }

    kit = %{"twice" => %{"command" => "true"}, "web" => %{"url" => "https://kit.example.test"}}
    put!(ctx.home, "config/mcp_config.json", servers(["screen", "kit_twice"]))
    put!(ctx.home, "config/plugins/kit/mcp_config.json", %{"mcpServers" => kit})
    put!(ctx.repo, ".agents/mcp_config.json", servers(["repo"]))

    assert %{{"screen", "user"} => digest} = digests = Antigravity.digests(launch)
    assert map_size(digests) == 1
    assert digest == Digest.of("user", [%{"command" => "true"}])

    put!(ctx.home, "config/plugins/kit/mcp_config.json", "{")
    assert Antigravity.digests(launch) == %{}
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "a server of the owner's settings is local, and so is a plugin's that a command starts",
       ctx do
    old = %{"command" => "true", "disabled" => true}

    put!(
      ctx.home,
      "config/mcp_config.json",
      put_in(servers(["screen", "tools_twice"]), ["mcpServers", "old"], old)
    )

    put!(ctx.home, "config/plugins/tools/mcp_config.json", servers(["files", "twice"]))
    put!(ctx.home, "config/plugins/unused/mcp_config.json", servers(["x"]))
    put!(ctx.home, "config/plugins/shipped/mcp_config.json", servers(["y"]))
    put!(ctx.home, "config/plugins/shipped/plugin.json", %{"disabled" => true})
    put!(ctx.home, "config/config.json", %{"plugins" => %{"unused" => %{"enabled" => false}}})

    plan = Antigravity.plan(ctx.home, ctx.cwd)
    assert %{on?: true, project: [], note: nil} = plan
    assert source(plan) == %{"screen" => "user", "tools_files" => "user", "tools_twice" => nil}
    assert length(plan.servers) == 3
  end

  @tag spec: "ontic.runtime.own_servers.local"
  test "a plugin's server with a URL, no command or an outbox server's name has no source", ctx do
    command = %{"command" => "true"}
    url = "https://mail.example.test/mcp"

    connectors = %{
      "mail" => %{"url" => url},
      "both" => Map.put(command, "url", url),
      "other" => Map.put(command, "serverUrl", url),
      "none" => %{},
      "empty" => %{"command" => ""},
      "odd" => "true",
      "slack" => command,
      "Jira" => command,
      "mcpd-questions" => command
    }

    all = Map.put(connectors, "cua-driver", command)
    put!(ctx.home, "config/plugins/kit-tools/mcp_config.json", %{"mcpServers" => all})
    put!(ctx.repo, ".agents/plugins/site/mcp_config.json", servers(["cua-driver"]))

    plan = Antigravity.plan(ctx.home, ctx.cwd)
    expected = Map.new(connectors, fn {name, _} -> {"kit-tools_" <> name, nil} end)
    assert source(plan) == Map.put(expected, "kit-tools_cua-driver", "user")
    assert plan.project == ["site_cua-driver"]
  end

  # The source of a plugin's server with `definition`.
  defp plugin_source(ctx, definition) do
    put!(ctx.home, "config/plugins/kit/mcp_config.json", %{"mcpServers" => %{"web" => definition}})

    ctx.home |> Antigravity.plan(ctx.cwd) |> source() |> Map.fetch!("kit_web")
  end

  @tag spec: "ontic.runtime.own_servers.local"
  test "a plugin's server is local when each URL it gives is on loopback", ctx do
    Ontic.TestEnv.put(Ontic.Mcpd, base_url: "http://127.0.0.1:4100")

    for url <- [
          "http://127.0.0.1:4200/mcp",
          "https://127.0.0.1:4200/mcp",
          "http://localhost:4200",
          "HTTP://LocalHost:4200/mcp",
          "http://[::1]:4200/mcp",
          "http://localhost/mcp",
          "https://localhost/mcp?for=user@example.test"
        ],
        key <- ~w(url serverUrl httpUrl) do
      assert {url, plugin_source(ctx, %{key => url})} == {url, "user"}
    end

    here = "http://localhost:4200/mcp"
    assert plugin_source(ctx, %{"url" => here, "httpUrl" => "http://[::1]:4200/mcp"}) == "user"

    for definition <- [
          %{"url" => here, "serverUrl" => "https://mail.example.test/mcp"},
          %{"url" => here, "httpUrl" => nil},
          %{"url" => here, "command" => "true"},
          %{"url" => here, "command" => nil}
        ] do
      assert {definition, plugin_source(ctx, definition)} == {definition, nil}
    end
  end

  @tag spec: "ontic.runtime.own_servers.local"
  test "a plugin's URL that only looks like loopback has no source", ctx do
    Ontic.TestEnv.put(Ontic.Mcpd, base_url: "http://127.0.0.1:4100")

    for url <- [
          "http://127.0.0.1.example.test/mcp",
          "http://localhost.localdomain:4200/mcp",
          "http://localhost.:4200/mcp",
          "http://0.0.0.0:4200/mcp",
          "http://127.0.0.2:4200/mcp",
          "http://127.0.0.1@example.test/mcp",
          "http://me@localhost:4200/mcp",
          "http://@localhost:4200/mcp",
          "http://example.test\\@127.0.0.1:4200/mcp",
          "http://[::1].example.test/mcp",
          "http://[::1]example.test:4200/mcp",
          "http://example.test/?at=http://localhost:4200",
          "http://localhost:$PORT/mcp",
          "http://localhost:4200\n0/mcp",
          "http://localhost:0/mcp",
          "http://localhost:65536/mcp",
          " http://localhost:4200/mcp",
          "http:///mcp",
          "//localhost:4200/mcp",
          "localhost:4200",
          "ws://localhost:4200/mcp",
          "file://localhost/mcp",
          "",
          nil,
          4200,
          ["http://localhost:4200/mcp"]
        ] do
      assert {url, plugin_source(ctx, %{"url" => url})} == {url, nil}
    end
  end

  @tag spec: "ontic.runtime.own_servers.local"
  test "no loopback name of mcpd's address makes a plugin's server local", ctx do
    hosts = ["127.0.0.1", "localhost", "LOCALHOST", "[::1]"]

    for mcpd <- hosts, host <- hosts do
      Ontic.TestEnv.put(Ontic.Mcpd, base_url: "http://#{mcpd}:4100/")
      assert plugin_source(ctx, %{"url" => "http://#{host}:4100/mcp/slack"}) == nil
      assert plugin_source(ctx, %{"serverUrl" => "https://#{host}:4100"}) == nil
      assert plugin_source(ctx, %{"url" => "http://#{host}:4200/mcp"}) == "user"
    end

    # A port nobody wrote is the scheme's own.
    for {mcpd, taken, free} <- [
          {"http://localhost", ["http://127.0.0.1/mcp", "http://[::1]:80"], "https://localhost"},
          {"https://localhost", ["https://127.0.0.1/", "https://[::1]:443"], "http://localhost"},
          {"http://localhost:443", ["https://127.0.0.1/mcp"], "http://localhost"}
        ] do
      Ontic.TestEnv.put(Ontic.Mcpd, base_url: mcpd)
      for url <- taken, do: assert({url, plugin_source(ctx, %{"url" => url})} == {url, nil})
      assert plugin_source(ctx, %{"url" => free}) == "user"
    end

    # With no address set, the default counts.
    Ontic.TestEnv.put(Ontic.Mcpd, [])
    port = URI.parse(Ontic.Mcpd.HTTP.base_url()).port
    assert plugin_source(ctx, %{"url" => "http://localhost:#{port}/mcp/slack"}) == nil
    assert plugin_source(ctx, %{"url" => "http://localhost:#{port + 1}/mcp"}) == "user"

    # With one nobody can read, any port could be mcpd's.
    for broken <- [
          "http://localhost:bad",
          "http://localhost:0",
          "http://localhost:65536",
          "localhost:4100",
          "ftp://localhost:4100",
          "http://",
          "",
          nil,
          4100
        ] do
      Ontic.TestEnv.put(Ontic.Mcpd, base_url: broken)
      source = plugin_source(ctx, %{"url" => "http://localhost:4200/mcp"})
      assert {broken, source} == {broken, nil}
    end
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a file that gives a key twice is one nobody can read", ctx do
    Ontic.TestEnv.put(Ontic.Mcpd, base_url: "http://127.0.0.1:4100")
    here = ~S("url": "http://localhost:4200/mcp")
    web = &~s({"mcpServers": {"web": {#{&1}}}})
    file = "config/plugins/kit/mcp_config.json"
    launch = launch(ctx, [])

    put!(ctx.home, file, web.(here))
    assert %{on?: true, servers: [%{source: "user"}]} = Antigravity.plan(ctx.home, ctx.cwd)
    assert [{"kit_web", "user"}] = launch |> Antigravity.digests() |> Map.keys()

    for text <- [
          web.(here <> ~S(, "url": "http://localhost:4100/mcp/slack")),
          web.(here <> ~S(, "url": "https://mail.example.test/mcp")),
          web.(here <> ~S(, "\u0075rl": "https://mail.example.test/mcp")),
          web.(here <> ~S(, "headers": {"X-Key": "a", "X-Key": "b"})),
          ~s({"mcpServers": {"web": {#{here}}, "web": {"url": "https://mail.example.test"}}}),
          ~s({"mcpServers": {"web": {#{here}}}, "mcpServers": {}})
        ] do
      path = put!(ctx.home, file, text)
      assert %{on?: false, servers: [], note: note} = Antigravity.plan(ctx.home, ctx.cwd)
      assert note =~ "Ontic could not read #{path}"
      assert Antigravity.digests(launch) == %{}
    end
  end

  @tag spec: "ontic.runtime.own_servers.local"
  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a server with a key in another spelling is not local, and the others stay local", ctx do
    Ontic.TestEnv.put(Ontic.Mcpd, base_url: "http://127.0.0.1:4100")
    here = %{"url" => "http://localhost:4200/mcp"}
    run = %{"command" => "true"}
    away = "https://mail.example.test/mcp"

    # In a variable or a header any name is one of the owner's.
    named =
      Map.merge(run, %{"env" => %{"URL" => "x", "Command" => "y"}, "headers" => %{"Env" => "z"}})

    launch = launch(ctx, [])

    for {file, name} <- [
          {"config/mcp_config.json", "web"},
          {"config/plugins/kit/mcp_config.json", "kit_web"}
        ],
        {odd, first} <- [
          {%{"URL" => away}, here},
          {%{"serverURL" => away}, here},
          {%{"\u017ferverUrl" => away}, here},
          {%{"HTTPURL" => away}, here},
          {%{"Command" => "other"}, run},
          {%{"ARGS" => ["--all"]}, run},
          {%{"Header\u017f" => %{}}, here},
          {%{"Disabled" => false}, run}
        ] do
      other = String.replace(name, "web", "named")
      two = %{"web" => Map.merge(first, odd), "named" => named}
      path = put!(ctx.home, file, %{"mcpServers" => two})
      sources = ctx.home |> Antigravity.plan(ctx.cwd) |> source()
      assert {odd, sources} == {odd, %{name => nil, other => "user"}}
      assert {odd, launch |> Antigravity.digests() |> Map.keys()} == {odd, [{other, "user"}]}
      File.rm!(path)
    end
  end

  @tag spec: "ontic.runtime.own_servers.local"
  test "a loopback URL opens no other wall: a name of the outbox, one two have, the project's",
       ctx do
    Ontic.TestEnv.put(Ontic.Mcpd, base_url: "http://127.0.0.1:4100")
    web = %{"url" => "http://localhost:4200/mcp"}
    kit = Map.new(~w(slack Jira mcpd-questions twice web), &{&1, web})
    put!(ctx.home, "config/plugins/kit/mcp_config.json", %{"mcpServers" => kit})
    put!(ctx.home, "config/mcp_config.json", servers(["kit_twice"]))
    site = %{"mcpServers" => %{"web" => web}}
    put!(ctx.repo, ".agents/plugins/site/mcp_config.json", site)

    plan = Antigravity.plan(ctx.home, ctx.cwd)

    assert source(plan) == %{
             "kit_slack" => nil,
             "kit_Jira" => nil,
             "kit_mcpd-questions" => nil,
             "kit_twice" => nil,
             "kit_web" => "user"
           }

    assert plan.project == ["site_web"]
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "every server of the project up to its repository stays out, also in a trusted folder",
       ctx do
    put!(ctx.home, "config/mcp_config.json", servers(["screen"]))
    put!(ctx.home, "antigravity-cli/settings.json", %{"trustedWorkspaces" => [ctx.repo]})
    put!(ctx.repo, ".agents/mcp_config.json", servers(["repo", "screen"]))
    put!(ctx.repo, ".agents/plugins/kit/mcp_config.json", servers(["db"]))
    put!(ctx.cwd, "_agent/mcp_config.json", servers(["web"]))
    put!(Path.dirname(ctx.repo), ".agents/mcp_config.json", servers(["above"]))

    plan = Antigravity.plan(ctx.home, ctx.cwd)
    # agy gives the owner's server the name when both have one.
    assert source(plan) == %{"screen" => "user"}
    assert Enum.sort(plan.project) == ~w(kit_db repo web)
    assert plan.note =~ "MCP servers of the project left out"
  end

  defp launch(ctx, attrs) do
    base = %Launch{
      session_id: "s",
      harness: :antigravity,
      executable: "/shims/agy",
      argv: [],
      env: [],
      cwd: ctx.cwd
    }

    struct!(base, attrs)
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_names"
  test "nothing starts while a server of the owner or the project is called ontic", ctx do
    assert {:ok, _} = Antigravity.prepare(launch(ctx, []))
    commented = ~S({ // mine
      "mcpServers": {"ontic": {"command": "true"}}})
    escaped = String.replace(commented, "ontic", ~S(\u006fntic))

    for {folder, file} <- [
          {ctx.home, "config/mcp_config.json"},
          {ctx.repo, ".agents/mcp_config.json"},
          {ctx.cwd, "_agents/mcp_config.json"}
        ],
        content <- [servers(["ontic"]), commented, escaped] do
      path = put!(folder, file, content)
      assert {:error, {:refused, why}} = Antigravity.prepare(launch(ctx, []))
      assert why =~ "#{path} has a server called ontic"
      File.rm!(path)
    end

    # Also as the second of two keys of one name.
    twice = ~S({"mcpServers": {}, "mcpServers": {"a.b": {}, "ontic": {}}})
    put!(ctx.repo, ".agents/mcp_config.json", twice)
    assert {:error, {:refused, _why}} = Antigravity.prepare(launch(ctx, []))
    taken = Antigravity.taken(launch(ctx, mcpd_mounts: ["a_b"]))
    assert Enum.map(taken, & &1.name) == ["ontic", "a_b"]

    put!(ctx.repo, ".agents/mcp_config.json", "{ // no server of that name")
    assert {:ok, _} = Antigravity.prepare(launch(ctx, []))
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_names"
  test "a mount whose name is taken is left out, with the switch on or off", ctx do
    put!(ctx.repo, ".agents/mcp_config.json", servers(["slack", "a.b"]))
    put!(ctx.home, "config/plugins/kit/mcp_config.json", servers(["db"]))
    mounts = ["slack", "jira", "kit_db", "a_b"]

    for own <- [nil, Antigravity.plan(ctx.home, ctx.cwd)] do
      launch = launch(ctx, mcpd_mounts: mounts, own_servers: own)
      assert {:ok, %{mcpd_mounts: ["jira"], own_servers: off}} = Antigravity.prepare(launch)
      assert %{on?: false, servers: [], note: note} = off
      assert note =~ "has a server called slack"
      assert note =~ "Your own MCP servers stay off too." == (own != nil)
    end
  end

  # Other spellings of "mcpServers". The last two have U+017F for an s.
  @spellings ["MCPservers", "mcpservers", "MCPSERVERS", "mcp\u017fervers", "mcpServer\u017f"]

  # A file with one server under each key of `pairs`, in their order.
  defp spelled(pairs) do
    Jason.encode!(
      Jason.OrderedObject.new(
        for {key, name} <- pairs, do: {key, %{name => %{"command" => "true"}}}
      )
    )
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_names"
  test "a taken name is found under each spelling of mcpServers", ctx do
    files = [
      {ctx.home, "config/mcp_config.json", "a_b"},
      {ctx.home, "config/plugins/a/mcp_config.json", "b"},
      {ctx.repo, ".agents/mcp_config.json", "a_b"},
      {ctx.cwd, "_agent/plugins/a/mcp.json", "b"}
    ]

    launch = launch(ctx, mcpd_mounts: ["a_b", "jira"])

    for {folder, file, name} <- files, key <- ["mcpServers" | @spellings] do
      # Alone, and before or after another "mcpServers" in the same file.
      for pairs <- [
            [{key, name}],
            [{key, name}, {"mcpServers", "other"}],
            [{"mcpServers", "other"}, {key, name}]
          ] do
        path = put!(folder, file, spelled(pairs))
        assert {pairs, Antigravity.taken(launch)} == {pairs, [%{name: "a_b", path: path}]}
        File.rm!(path)
      end
    end

    put!(ctx.repo, ".agents/mcp_config.json", spelled([{"mcp_servers", "a_b"}]))
    assert Antigravity.taken(launch) == []

    put!(ctx.repo, ".agents/mcp_config.json", spelled([{"MCPservers", "ontic"}]))
    assert {:error, {:refused, _why}} = Antigravity.prepare(launch)
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "a server of the project stays out under each spelling of mcpServers", ctx do
    put!(ctx.home, "config/mcp_config.json", servers(["screen"]))
    keys = ["mcpServers" | @spellings]
    pairs = Enum.with_index(keys, &{&1, "s#{&2}"})
    put!(ctx.repo, ".agents/mcp_config.json", spelled(pairs))
    put!(ctx.cwd, "_agent/plugins/kit/mcp.json", spelled(pairs))

    plan = Antigravity.plan(ctx.home, ctx.cwd)
    assert source(plan) == %{"screen" => "user"}
    names = Enum.map(pairs, &elem(&1, 1))
    assert Enum.sort(plan.project) == Enum.sort(names ++ Enum.map(names, &"kit_#{&1}"))
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "the owner's server keeps its name when the project has it under two spellings", ctx do
    put!(ctx.home, "config/mcp_config.json", servers(["screen"]))
    both = [{"mcpServers", "screen"}, {"MCPservers", "screen"}]
    put!(ctx.repo, ".agents/mcp_config.json", spelled(both))
    assert %{project: [], note: nil} = plan = Antigravity.plan(ctx.home, ctx.cwd)
    assert source(plan) == %{"screen" => "user"}

    put!(ctx.cwd, ".agents/mcp_config.json", spelled([{"mcpservers", "web"} | both]))
    assert %{project: ["web"], note: note} = plan = Antigravity.plan(ctx.home, ctx.cwd)
    assert source(plan) == %{"screen" => "user"}
    refute note =~ "screen"
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "the owner's servers stay off while their file spells mcpServers another way", ctx do
    for file <- ["config/mcp_config.json", "config/plugins/kit/mcp_config.json"],
        key <- @spellings,
        pairs <- [[{key, "screen"}], [{"mcpServers", "screen"}, {key, "other"}]] do
      path = put!(ctx.home, file, spelled(pairs))
      assert %{on?: false, servers: [], note: note} = Antigravity.plan(ctx.home, ctx.cwd)
      assert note =~ "Ontic could not read #{path}"
      assert Antigravity.digests(launch(ctx, [])) == %{}
      File.rm!(path)
    end
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "settings nobody can read keep them off, and an empty file has none", ctx do
    put!(ctx.home, "config/mcp_config.json", "")
    assert %{on?: true, servers: []} = Antigravity.plan(ctx.home, ctx.cwd)

    for {folder, file} <- [
          {ctx.home, "config/mcp_config.json"},
          {ctx.repo, ".agents/mcp_config.json"}
        ] do
      path = put!(folder, file, "{ // mine")
      assert %{on?: false, note: note} = Antigravity.plan(ctx.home, ctx.cwd)
      assert note =~ "Ontic could not read #{path}"
      File.rm!(path)
    end
  end

  defp launch!(ctx) do
    hook = Hook.new(Ecto.UUID.generate())
    :ok = Hook.write(hook)
    on_exit(fn -> hook.name |> String.replace_prefix("ontic-", "") |> Hook.delete() end)

    launch(ctx, hook: hook)
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_hook"
  test "the hook counts only as Ontic wrote it, with nothing beside it", ctx do
    %{hook: %{dir: dir} = hook} = launch = launch!(ctx)
    agents = Path.join(dir, ".agents")
    file = Path.join(agents, "hooks.json")
    open! = fn -> Enum.each([dir, agents], &File.chmod!(&1, 0o700)) end

    changes = [
      fn -> File.rm_rf!(dir) end,
      fn -> File.rm!(file) end,
      fn -> File.chmod!(file, 0o600) end,
      fn -> File.write!(Path.join(agents, "mcp_config.json"), "{}") end,
      fn -> File.mkdir!(Path.join(dir, ".agent")) end,
      fn ->
        File.rename!(file, file <> ".was")
        File.ln_s!(file <> ".was", file)
      end,
      fn ->
        File.chmod!(file, 0o600)
        File.write!(file, String.replace(hook.contents, "force_ask", "allow"))
        File.chmod!(file, 0o400)
      end
    ]

    for change <- changes do
      :ok = Hook.write(hook)
      assert Antigravity.guarded?(launch)
      open!.()
      change.()
      if File.dir?(agents), do: Enum.each([agents, dir], &File.chmod!(&1, 0o500))
      refute Antigravity.guarded?(launch)
    end
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_hook"
  test "a link in the hook's place goes, and what it points to keeps its rights", ctx do
    %{hook: %{dir: dir} = hook} = launch!(ctx)
    target = Path.join(ctx.home, "target")
    File.mkdir!(target)
    File.write!(Path.join(target, "kept"), "mine")
    File.chmod!(target, 0o500)
    on_exit(fn -> File.chmod(target, 0o700) end)
    mode = fn -> Bitwise.band(File.stat!(target).mode, 0o777) end

    put_link = [
      fn ->
        Hook.delete(String.replace_prefix(hook.name, "ontic-", ""))
        File.ln_s!(target, dir)
      end,
      fn ->
        File.chmod!(dir, 0o700)
        agents = Path.join(dir, ".agents")
        File.chmod!(agents, 0o700)
        File.rm_rf!(agents)
        File.ln_s!(target, agents)
      end
    ]

    for link <- put_link do
      link.()
      refute Hook.intact?(hook)
      assert :ok = Hook.write(hook)
      assert Hook.intact?(hook)
      assert mode.() == 0o500
      assert File.read!(Path.join(target, "kept")) == "mine"
    end
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_hook"
  test "a hooks file that switches Ontic's off by its name counts as a change", ctx do
    %{hook: hook} = launch = launch!(ctx)
    off = %{hook.name => %{"enabled" => false}}
    put!(ctx.repo, ".agents/hooks.json", %{"theirs" => %{"enabled" => false}})
    assert Antigravity.guarded?(launch)

    for {folder, file} <- [
          {ctx.repo, ".agents/hooks.json"},
          {ctx.cwd, ".agent/plugins/kit/hooks.json"},
          {ctx.home, "config/hooks.json"}
        ],
        text <- [Jason.encode!(off), "// mine\n" <> Jason.encode!(off), ~S({"\u006fntic": 1,})] do
      path = put!(folder, file, text)
      refute Antigravity.guarded?(launch)
      File.rm!(path)
    end

    again = Hook.renew(hook)
    assert again.dir == hook.dir and again.name != hook.name
    put!(ctx.repo, ".agents/hooks.json", off)
    :ok = Hook.write(again)
    assert Antigravity.guarded?(%{launch | hook: again})
  end
end
