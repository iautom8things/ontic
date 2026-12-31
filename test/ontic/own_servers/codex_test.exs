defmodule Ontic.OwnServers.CodexTest do
  # What Codex loads and runs with the owner's own MCP servers on, from what Codex 0.179.0
  # answers to `hooks/list` and `mcp list --json`. A shell script stands in for it.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.OwnServers.{Allowances, Codex, Digest}
  alias Ontic.Runtime.{Gate, HookPlan, Launch}
  alias Ontic.Runtime.Gate.Rows

  @ours %{
    "key" => "/<session-flags>/config.toml:pre_tool_use:0:0",
    "eventName" => "preToolUse",
    "handlerType" => "command",
    "command" => ~s(exec "$ONTIC_GATE_BIN"),
    "matcher" => "mcp__.*",
    "source" => "sessionFlags",
    "enabled" => true,
    "isManaged" => false,
    "trustStatus" => "trusted",
    "currentHash" => "sha256:05f87e7016aeba5d1fb3a766074e13d82fc8de8a573dc4cd711817e5f04b2e25"
  }

  defp hook(key, extra) do
    Map.merge(@ours, %{
      "key" => key,
      "command" => "true",
      "source" => "user",
      "currentHash" => "sha256:x"
    })
    |> Map.merge(extra)
  end

  defp server(name, extra \\ %{}) do
    transport = %{"type" => "stdio", "command" => "x", "args" => []}

    Map.merge(
      %{"name" => name, "enabled" => true, "transport" => transport, "auth_status" => "unknown"},
      extra
    )
  end

  # `own` is what Codex lists for an untrusted folder, `all` for a trusted one.
  defp launch(own, all, hooks, opts \\ []) do
    dir = Ontic.TestTmp.dir!("own-codex")
    File.write!(Path.join(dir, "untrusted"), Jason.encode!(own))
    File.write!(Path.join(dir, "trusted"), Jason.encode!(all))
    rows = [%{"cwd" => dir, "hooks" => hooks, "errors" => opts[:errors] || []}]

    File.write!(
      Path.join(dir, "hooks"),
      Jason.encode!(%{"id" => 2, "result" => %{"data" => rows}})
    )

    File.write!(
      Path.join(dir, "config"),
      Jason.encode!(%{"id" => 2, "result" => opts[:config] || %{}})
    )

    exe = Path.join(dir, "codex")

    File.write!(exe, """
    #!/bin/sh
    printf '%s\\n' "$*" >> '#{dir}/log'
    case "$*" in
      *app-server*)
        read -r _; echo '{"id":1,"result":{}}'
        read -r _; read -r asked
        case "$asked" in
          *config/read*) cat '#{dir}/config' ;;
          *) cat '#{dir}/hooks' ;;
        esac
        # Like Codex, it leaves when nobody talks to it any more.
        echo; cat >/dev/null ;;
      *'"/"={trust_level="trusted"}'*) cat '#{dir}/trusted' ;;
      *) cat '#{dir}/untrusted' ;;
    esac
    """)

    File.chmod!(exe, 0o755)

    %Launch{
      session_id: "s",
      harness: :codex,
      executable: exe,
      argv: ["app-server"],
      env: [{"PATH", "/usr/bin:/bin"}, {"ONTIC_MCP_TOKEN", "made-up"}],
      cwd: dir,
      profile: "work",
      profile_home: dir,
      mcpd_mounts: opts[:mounts] || [],
      own_servers: Codex.plan()
    }
  end

  @tag spec: "ontic.runtime.own_servers.codex_start"
  test "the owner's servers load behind Ontic's hook, and what the project adds or changes does not" do
    web = %{"type" => "streamable_http", "url" => "http://127.0.0.1:2"}

    own = [
      server("mail"),
      server("notes"),
      server("old", %{"enabled" => false}),
      server("tickets")
    ]

    all = [
      server("mail", %{"auth_status" => "oAuth"}),
      server("notes", %{"transport" => %{"type" => "stdio", "command" => "y", "args" => []}}),
      server("old"),
      server("repo", %{"transport" => web}),
      server("tickets")
    ]

    rewrites = hook("a", %{"matcher" => "mcp__.*"})
    calls = hook("b", %{"eventName" => "stop", "handlerType" => "mcpTool"})
    bash = hook("c", %{"matcher" => "Bash"})
    launch = launch(own, all, [rewrites, calls, bash, @ours], mounts: ["tickets"])
    assert {:ok, started} = Codex.prepare(launch)

    assert %{on?: true, names: ["mail"], calls: :mcp, note: note} = started.own_servers

    assert note ==
             "Codex hooks that could call an MCP tool or change a call without asking you are off in this session. MCP servers that the project's settings add or change are left out: notes, old, repo."

    flags = started.argv -- launch.argv

    assert [
             "-c",
             "features.apps=false",
             "-c",
             "features.hooks=true",
             "-c",
             "hooks.PreToolUse=" <> ours,
             "-c",
             state | off
           ] =
             flags

    assert ours =~ ~s(onFailure="block")
    assert "hooks.state={" <> _ = state
    assert state =~ ~s("a"={enabled=false},"b"={enabled=false},"/<session-flags>)

    assert off == [
             "-c",
             ~s(mcp_servers.notes={command="true",enabled=false}),
             "-c",
             ~s(mcp_servers.old={command="true",enabled=false}),
             "-c",
             ~s(mcp_servers.repo={url="http://127.0.0.1:1",enabled=false})
           ]

    assert started.env -- launch.env == [
             {"ONTIC_GATE_BIN", HookPlan.path()},
             {"ONTIC_GATE_TOKEN", "made-up"}
           ]
  end

  @tag spec: "ontic.runtime.own_servers.local"
  test "a server is local only when the owner's own config alone defines it" do
    layer = fn type, servers, extra ->
      Map.merge(%{"name" => %{"type" => type}, "config" => %{"mcp_servers" => servers}}, extra)
    end

    x = %{"command" => "x"}

    config = %{
      "layers" => [
        %{"name" => %{"type" => "sessionFlags"}, "config" => %{"features" => %{}}},
        layer.("project", %{"mail" => x}, %{"disabledReason" => "not trusted"}),
        layer.("user", %{"mail" => x, "both" => x, "other" => %{"command" => "y"}}, %{}),
        layer.("system", %{"both" => x, "admin" => x}, %{})
      ]
    }

    # Codex also lists what a plugin brought, and no layer has that one.
    list = Enum.map(~w(mail both other admin plugged), &server/1)
    assert {:ok, started} = list |> launch(list, [@ours], config: config) |> Codex.prepare()
    assert started.own_servers.names == ~w(mail both other admin plugged)
    assert started.own_servers.local == ["mail"]

    for config <- [%{}, %{"layers" => nil}, %{"layers" => []}] do
      assert {:ok, started} = list |> launch(list, [@ours], config: config) |> Codex.prepare()
      assert started.own_servers.local == []
      assert length(started.own_servers.names) == 5
    end
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a server's digest is of what Codex said at the start, until config.toml says another" do
    mail = %{"command" => "x", "args" => ["-v"], "env" => %{"TOKEN" => "made-up"}}
    layer = %{"name" => %{"type" => "user"}, "config" => %{"mcp_servers" => %{"mail" => mail}}}
    list = [server("mail"), server("plugged")]
    launch = launch(list, list, [@ours], config: %{"layers" => [layer]})
    toml = Path.join(launch.profile_home, "config.toml")
    text = ~s(model = "m"\n\n[mcp_servers.mail]\ncommand = "x"\nargs = ["-v"]\n)
    File.write!(toml, text)

    assert {:ok, started} = Codex.prepare(launch)
    digests = %{{"mail", "user"} => Digest.of("user", [mail])}
    assert Codex.digests(started) == digests
    refute inspect(started.own_servers) =~ "made-up"

    # Codex notes by itself that it trusts a folder.
    File.write!(toml, text <> ~s(\n[projects."/tmp/a"]\ntrust_level = "trusted"\n))
    assert Codex.digests(started) == digests

    for changed <- [
          String.replace(text, "-v", "-x"),
          text <> ~s(\n[projects."/tmp/a"]\nmcp_servers.mail.command = "y"\n),
          text <> ~s([mcp_servers.mail.env]\nKEY = "a"\n)
        ] do
      File.write!(toml, changed)
      assert Codex.digests(started) == %{}
    end

    File.rm!(toml)
    assert Codex.digests(started) == %{}
    assert {:ok, started} = Codex.prepare(launch)
    assert Codex.digests(started) == %{}
  end

  # For each of `texts`, a session that Codex started with the servers mail and notes as
  # config.toml has them in it. Answers the file with a function that writes another text and
  # says which servers changed since the last look, and which run without a question after it.
  defp looks!(texts) do
    launches = Enum.map(texts, &with_both/1)

    launches
    |> Task.async_stream(&Codex.prepare/1, timeout: 60_000, max_concurrency: 10)
    |> Enum.zip_with(texts, fn {:ok, {:ok, started}}, text -> look(started, text) end)
  end

  defp with_both(text) do
    names = ~w(mail notes)
    servers = Map.new(names, &{&1, %{"command" => "x", "args" => ["-v"]}})
    layer = %{"name" => %{"type" => "user"}, "config" => %{"mcp_servers" => servers}}
    list = Enum.map(names, &server/1)
    launch = launch(list, list, [@ours], config: %{"layers" => [layer]})
    File.write!(Path.join(launch.profile_home, "config.toml"), text)
    launch
  end

  defp look(started, text) do
    names = ~w(mail notes)
    toml = Path.join(started.profile_home, "config.toml")
    id = Ecto.UUID.generate()
    digests = Codex.digests(started)
    assert map_size(digests) == 2
    row = %{pid: self(), harness: :codex, mode: :run_free, own_servers?: true, own_reads: %{}}
    :ok = Rows.open(id, Map.merge(row, %{own_digests: digests, own_same: digests}))
    on_exit(fn -> Rows.close(id) end)

    look = fn text ->
      File.write!(toml, text)
      changed = Allowances.checked(id, started, %{own_sources: Map.new(names, &{&1, "user"})})
      {changed, Enum.filter(names, &Gate.allows_server?(&1, Rows.get(id)))}
    end

    assert look.(text) == {[], names}
    {toml, look}
  end

  @both ~w(mail notes)
  @mail ~s([mcp_servers.mail]\ncommand = "x"\nargs = [\n  "-v", # loud\n]\n)
  @toml ~s(model = "m"\n\n#{@mail}\n[mcp_servers."notes"]\ncommand = "x"\nargs = ["-v"]\n)

  @tag spec: "ontic.runtime.own_servers.run_free"
  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a change to one server in config.toml makes that one ask in Run free, no other edit does" do
    [{_toml, look}] = looks!([@toml])

    for same <- [
          String.replace(@toml, ~s("m"), ~s("another")),
          String.replace(@toml, "# loud", "# quiet"),
          @toml <> ~s(\n[tui]\ntheme = """\n[mcp_servers.mail]\ncommand = "y"\n"""\n),
          @toml <> ~s(\n[projects."/tmp/mcp"]\ntrust_level = "trusted"\n),
          @toml <> ~s(\n[profiles.fast]\nmodel = "small"\n),
          ~s(mcp_oauth_callback_port = 4300\n) <> @toml
        ] do
      assert {same, look.(same)} == {same, {[], @both}}
    end

    for one <- [
          String.replace(@toml, ~s(  "-v",), ~s(  "-x",)),
          String.replace(@toml, @mail, ""),
          @toml <> ~s(\n[mcp_servers.mail.env]\nKEY = "a"\n),
          @toml <> ~s(\n["mcp_\\u0073ervers".'mail'.env]\nKEY = "a"\n),
          ~s(mcp_servers.mail.cwd = "/y"\n) <> @toml
        ] do
      assert {one, look.(one)} == {one, {["mail"], ["notes"]}}
      assert look.(@toml) == {[], @both}
    end
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  @tag spec: "ontic.runtime.own_servers.settled_files"
  test "a change that could be about any server in config.toml counts for each" do
    [{toml, look}] = looks!([@toml])

    for all <- [
          ~s(profile = "work"\n) <> @toml,
          @toml <> ~s(\n[profiles.work.mcp_servers.mail]\ncommand = "y"\n),
          @toml <> ~s(\n[projects."/tmp/a"]\nmcp_servers.mail.command = "y"\n),
          @toml <>
            ~s(\n[projects."/tmp/a"]\ntrust_level = "trusted"\nmcp_servers.mail.url = "y"\n),
          @toml <> "\nbroken = [\n",
          "\n"
        ] do
      assert {all, look.(all)} == {all, {@both, []}}
      assert look.(@toml) == {[], @both}
    end

    # One look that meets a file that is being written changes nothing.
    Ontic.TestEnv.mark_async()
    Ontic.TestEnv.put(:own_servers_pause, fn _ms -> File.write!(toml, @toml) end)
    for half <- ["", ~s(model = "m), "[mcp_servers.ma"], do: assert(look.(half) == {[], @both})
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "each way to write a server in config.toml is told apart from the others" do
    long = fn text -> ~s(args = ["-c", """#{text}"""]\n) end
    quoted = fn text -> "args = ['-c', '''#{text}''']\n" end
    notes = ~s([mcp_servers.notes]\ncommand = "x"\n)

    cases = [
      {~s(mcp_servers = { mail = { command = "x", args = ["-v"] }, notes = { command = "x" } }\n),
       ~s(["-v"]), ~s(["-y"])},
      {~s(mcp_servers.mail.command = "x"\nmcp_servers.notes.command = "x"\n),
       ~s(mail.command = "x"), ~s(mail.command = "y")},
      {~s(mcp_servers.mail.args = [\n  "a=[",\n  "b"\n]\nmcp_servers.notes.command = "x"\n),
       ~s("b"), ~s("c")},
      {~s([mcp_servers]\nmail = {command = "x"}\nnotes = {command = "x"}\n),
       ~s(mail = {command = "x"}), ~s(mail = {command = "y"})},
      {~s([mcp_servers.'mail']\ncommand = "x"\n) <> notes, ~s('mail']\ncommand = "x"),
       ~s('mail']\ncommand = "y")},
      {String.replace(@toml, "\n", "\r\n"), ~s(  "-v"), ~s(  "-y")},
      # Only a blank line, or the space at the end of a line, is another.
      {~s([mcp_servers.mail]\ncommand = "x"\n) <> long.("a\nb") <> notes, "a\nb", "a\n\nb"},
      {~s([mcp_servers.mail]\ncommand = "x"\n) <> quoted.("a\nb") <> notes, "a\nb", "a \nb"},
      {~s([mcp_servers.mail]\ncommand = "x"\n) <>
         long.(~S(\"""\n[mcp_servers.notes])) <> notes, ~S(\n[mcp), ~S(\n [mcp)}
    ]

    cases = for {text, from, to} <- cases, do: {~s(model = "m"\n) <> text, from, to}
    looks = cases |> Enum.map(&elem(&1, 0)) |> looks!()

    for {{text, from, to}, {_toml, look}} <- Enum.zip(cases, looks) do
      assert String.contains?(text, from)
      assert {text, look.(String.replace(text, ~s("m"), ~s("another")))} == {text, {[], @both}}
      one = String.replace(text, from, to)
      assert {one, look.(one)} == {one, {["mail"], ["notes"]}}
      assert {text, look.(text)} == {text, {[], @both}}
    end
  end

  @tag spec: "ontic.runtime.own_servers.codex_names"
  test "a server whose name could be read as another's stays out" do
    names = ~w(a-b a_b ontic__mail x__y _lead trail_ fine my-files)
    list = Enum.map(names, &server/1)
    assert {:ok, started} = list |> launch(list, [@ours]) |> Codex.prepare()
    assert started.own_servers.names == ~w(fine my-files)
    assert started.own_servers.note =~ "another's: a-b, a_b, ontic__mail, x__y, _lead, trail_."
    assert ~s(mcp_servers.ontic__mail={command="true",enabled=false}) in started.argv
  end

  @tag spec: "ontic.runtime.own_servers.codex_hook"
  @tag spec: "ontic.runtime.own_servers.off_is_today"
  test "without a hook that stands, the servers stay off, the thread says why and nothing else changes" do
    managed = hook("m", %{"isManaged" => true, "source" => "mdm"})

    for {hooks, opts, why} <- [
          {[%{@ours | "trustStatus" => "modified"}], [], "did not take Ontic's hook"},
          {[], [], "did not take Ontic's hook"},
          {[managed, @ours], [], "administrator"},
          {[@ours], [errors: ["bad"]], "could not read all its hooks"},
          {[@ours], [mounts: ["tickets"]], "add or change tickets, which only Ontic may set"},
          {[@ours], [project: "ontic"], "add or change ontic, which only Ontic may set"}
        ] do
      all = [server("mail"), server(opts[:project] || "tickets")]
      launch = launch([server("mail")], all, hooks, opts)
      assert {:off, kept} = Codex.prepare(launch)
      assert %{on?: false, note: note} = kept.own_servers
      assert note =~ why
      assert %{kept | own_servers: nil} == %{launch | own_servers: nil}
    end

    silent = %{launch([], [], [@ours]) | executable: "/bin/false"}
    assert {:off, %{own_servers: %{on?: false}}} = Codex.prepare(silent)
  end
end
