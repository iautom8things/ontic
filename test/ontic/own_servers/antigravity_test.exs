defmodule Ontic.OwnServers.AntigravityTest do
  # Which of agy's own MCP servers are the owner's, which are the project's, and whether agy
  # still asks before each call. The names and places are those agy 1.6.4 showed with stand-in
  # servers in a home of its own.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.Harness.Antigravity.Hook
  alias Ontic.OwnServers.Antigravity
  alias Ontic.Runtime.Launch

  setup do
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

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "servers of the owner's settings and plugins are theirs, and one of an account has no source",
       ctx do
    old = %{"command" => "true", "disabled" => true}

    put!(
      ctx.home,
      "config/mcp_config.json",
      put_in(servers(["screen"]), ["mcpServers", "old"], old)
    )

    put!(ctx.home, "config/plugins/tools/mcp_config.json", servers(["files"]))
    put!(ctx.home, "config/plugins/suite/mcp_config.json", servers(["mail"]))
    put!(ctx.home, "config/plugins/suite/auth.json", %{})
    put!(ctx.home, "config/plugins/unused/mcp_config.json", servers(["x"]))
    put!(ctx.home, "config/plugins/shipped/mcp_config.json", servers(["y"]))
    put!(ctx.home, "config/plugins/shipped/plugin.json", %{"disabled" => true})
    put!(ctx.home, "config/config.json", %{"plugins" => %{"unused" => %{"enabled" => false}}})

    plan = Antigravity.plan(ctx.home, ctx.cwd, [])
    assert %{on?: true, project: [], note: nil} = plan
    assert source(plan) == %{"screen" => "user", "tools_files" => "user", "suite_mail" => nil}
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

    plan = Antigravity.plan(ctx.home, ctx.cwd, [])
    # agy gives the owner's server the name when both have one.
    assert source(plan) == %{"screen" => "user"}
    assert Enum.sort(plan.project) == ~w(kit_db repo web)
    assert plan.note =~ "MCP servers of the project left out"
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "a server that would take the name of Ontic's or a mount keeps them all off", ctx do
    path = put!(ctx.home, "config/mcp_config.json", servers(["ontic", "screen"]))
    assert %{on?: false, servers: [], note: note} = Antigravity.plan(ctx.home, ctx.cwd, [])
    assert note =~ "Your MCP servers stay off in this session: #{path} has a server called ontic"

    put!(ctx.home, "config/mcp_config.json", servers(["screen"]))
    put!(ctx.repo, ".agents/mcp_config.json", servers(["slack"]))
    assert %{on?: true} = Antigravity.plan(ctx.home, ctx.cwd, [])
    assert %{on?: false} = Antigravity.plan(ctx.home, ctx.cwd, ["slack"])
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "settings nobody can read keep them off, and an empty file has none", ctx do
    put!(ctx.home, "config/mcp_config.json", "")
    assert %{on?: true, servers: []} = Antigravity.plan(ctx.home, ctx.cwd, [])

    for {folder, file} <- [
          {ctx.home, "config/mcp_config.json"},
          {ctx.repo, ".agents/mcp_config.json"}
        ] do
      path = put!(folder, file, "{ // mine")
      assert %{on?: false, note: note} = Antigravity.plan(ctx.home, ctx.cwd, [])
      assert note =~ "Ontic could not read #{path}"
      File.rm!(path)
    end
  end

  defp launch!(ctx) do
    hook = Hook.new(Ecto.UUID.generate())
    :ok = Hook.write(hook)
    on_exit(fn -> hook.name |> String.replace_prefix("ontic-", "") |> Hook.delete() end)

    %Launch{
      session_id: "s",
      harness: :antigravity,
      executable: "/shims/agy",
      argv: [],
      env: [],
      cwd: ctx.cwd,
      hook: hook
    }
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
