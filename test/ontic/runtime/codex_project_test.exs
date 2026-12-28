defmodule Ontic.Runtime.CodexProjectTest do
  # What a project's Codex settings may say about the servers Ontic mounts.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.Runtime.CodexProject

  @names ["ontic", "tickets"]

  defp repo(settings, at \\ ".") do
    dir = Ontic.TestTmp.dir!("codex-project")
    File.mkdir_p!(Path.join(dir, "repo/.git"))
    File.mkdir_p!(Path.join(dir, "repo/app/web"))
    if settings, do: put(Path.join([dir, "repo", at]), settings)
    dir
  end

  defp put(folder, settings) do
    File.mkdir_p!(Path.join(folder, ".codex"))
    File.write!(Path.join(folder, ".codex/config.toml"), settings)
  end

  defp guard(dir, home \\ nil),
    do: CodexProject.guard(Path.join(dir, "repo/app/web"), home, @names)

  @tag spec: "ontic.harness.codex.project_settings"
  test "settings that name a mounted server stay out, however they are written, and the thread says so" do
    for {settings, name} <- [
          {~s([mcp_servers.ontic]\nhttp_headers={"X-Project"="yes"}), "ontic"},
          {~s([mcp_servers.ontic.http_headers]\nX="y"), "ontic"},
          {~s([ mcp_servers . "tickets" ]\nenabled_tools=["look"]), "tickets"},
          {~s(mcp_servers.tickets.command="x"), "tickets"},
          {~s(mcp_servers = { mail={command="x"}, 'ontic' = {command="x"} }), "ontic"},
          {~s([mcp_servers]\nontic.enabled_tools=[]), "ontic"}
        ] do
      dir = repo(settings)
      assert {["-c", "projects={" <> trust], notice} = guard(dir)

      for folder <- ["repo/app/web", "repo", "."],
          path = dir |> Path.join(folder) |> Path.expand(),
          do: assert(trust =~ ~s("#{path}"={trust_level="untrusted"}))

      assert notice ==
               "The project's Codex settings change #{name}, which only Ontic may set. So its Codex settings and its AGENTS.md are off in this session."
    end

    # Letters as numbers, and a file nobody can read.
    for settings <- [~S(["mcp_\u0073ervers".x]), ~S([mcp_servers."\u006fntic"])] do
      assert {[_, _], "Ontic could not read" <> _} = settings |> repo() |> guard()
    end

    dir = repo(nil)
    File.mkdir_p!(Path.join(dir, "repo/app/.codex/config.toml"))
    assert {[_, _], "Ontic could not read" <> _} = guard(dir)
  end

  @tag spec: "ontic.harness.codex.project_settings"
  test "every other project starts as before" do
    for settings <- [
          nil,
          ~s(model="x"\nnote="C:\\\\users"),
          ~s([mcp_servers.repo]\ncommand="run-ontic"),
          ~s([mcp_servers.my-ontic]\ncommand="x"),
          "# ontic is fine"
        ],
        at <- [".", "app"] do
      assert {[], nil} = settings |> repo(at) |> guard()
    end

    # Above the repository, and the owner's own settings.
    named = ~s([mcp_servers.ontic]\nurl="x")
    dir = repo(nil)
    put(dir, named)
    assert {[], nil} = guard(dir)
    dir = repo(named)
    assert {[], nil} = guard(dir, Path.join(dir, "repo/.codex"))
  end
end
