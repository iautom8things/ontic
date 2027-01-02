defmodule Ontic.OwnServers.ClaudeTest do
  # What a Claude session with its own MCP servers leaves out, from files on disk.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.OwnServers.Claude

  setup do
    root = Ontic.TestTmp.physical_dir!("own-servers")
    [home, repo] = for name <- ~w(home/.claude repo), do: Path.join(root, name)
    Enum.each([home, repo], &File.mkdir_p!/1)
    git!(repo, ~w(init -q))
    %{root: root, home: home, repo: repo}
  end

  defp git!(folder, args) do
    who = ~w(-c user.name=t -c user.email=t@example.test -c commit.gpgsign=false)
    {_, 0} = System.cmd("git", ["-C", folder | who ++ args], stderr_to_stdout: true)
  end

  defp put!(folder, path, content) do
    file = Path.join(folder, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, if(is_binary(content), do: content, else: Jason.encode!(content)))
  end

  defp servers(names), do: %{mcpServers: Map.new(names, &{&1, %{command: "run-" <> &1}})}
  defp plan(home, folder), do: Claude.plan(home, folder, managed: [])

  @hook %{hooks: %{Stop: [%{hooks: [%{type: "mcp_tool", server: "mail", tool: "send"}]}]}}

  @tag spec: "ontic.runtime.own_servers.claude_start"
  test "with nothing special on disk nothing is left out", %{home: home, repo: repo} do
    put!(home, "settings.json", %{hooks: %{Stop: [%{hooks: [%{type: "command", command: "x"}]}]}})
    assert plan(home, repo) == %{on?: true, skip: [], hooks_off?: false, note: nil}
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "each server has a digest by name and source, and none when a file cannot be read", ctx do
    %{home: home, repo: repo, root: root} = ctx
    digests = fn -> Claude.digests(home, repo) end
    mine = &Map.merge(servers(["mail"]), %{projects: %{repo => servers(&1)}})
    put!(root, "home/.claude.json", mine.(["mail", "notes"]))
    put!(repo, ".mcp.json", servers(["mail", "build"]))
    refute Enum.any?(digests.(), &match?({{_name, "project"}, _digest}, &1))

    put!(home, "settings.json", %{enabledMcpjsonServers: ["mail", "build"]})
    first = digests.()

    assert first |> Map.keys() |> Enum.sort() == [
             {"build", "project"},
             {"mail", "local"},
             {"mail", "project"},
             {"mail", "user"},
             {"notes", "local"}
           ]

    assert first |> Map.values() |> Enum.uniq() |> length() == 5

    put!(root, "home/.claude.json", mine.(["mail"]) |> Map.put(:numStartups, 7))
    assert digests.() == Map.delete(first, {"notes", "local"})

    # Two definitions for one name: either could be the one Claude takes.
    put!(home, ".claude.json", %{mcpServers: %{"mail" => %{command: "other"}}})
    second = digests.()
    assert second[{"mail", "user"}] != first[{"mail", "user"}]
    assert second[{"mail", "local"}] == first[{"mail", "local"}]

    put!(repo, ".mcp.json", "{")
    assert digests.() == %{}
  end

  @tag spec: "ontic.runtime.own_servers.project_servers"
  test "a project's server is left out until the owner approved it in Claude", ctx do
    %{home: home, repo: repo, root: root} = ctx
    put!(repo, ".mcp.json", servers(~w(notes build)))
    File.mkdir_p!(Path.join(repo, "deep"))

    assert %{skip: ["build", "notes"], note: note} = plan(home, Path.join(repo, "deep"))
    assert note =~ "you did not approve them in Claude: build, notes."

    put!(repo, ".claude/settings.local.json", %{enabledMcpjsonServers: ["notes"]})
    assert %{skip: ["build"]} = plan(home, repo)

    put!(root, "home/.claude.json", %{projects: %{repo => %{enabledMcpjsonServers: ["build"]}}})
    assert %{skip: [], note: nil} = plan(home, repo)

    put!(home, "settings.json", %{disabledMcpjsonServers: ["build"]})
    assert %{skip: ["build"]} = plan(home, repo)
  end

  @tag spec: "ontic.runtime.own_servers.project_servers"
  test "a repository cannot approve its own servers", %{home: home, repo: repo} do
    put!(repo, ".mcp.json", servers(["notes"]))
    put!(repo, ".claude/settings.json", %{enableAllProjectMcpServers: true})
    assert %{skip: ["notes"]} = plan(home, repo)

    put!(repo, ".claude/settings.local.json", %{enableAllProjectMcpServers: true})
    assert %{skip: []} = plan(home, repo)
    git!(repo, ~w(add -f .claude/settings.local.json))
    assert %{skip: ["notes"]} = plan(home, repo)
  end

  @tag spec: "ontic.runtime.own_servers.project_servers"
  test "in a worktree the main checkout's approval counts for the same definition only", ctx do
    %{home: home, repo: repo, root: root} = ctx
    put!(repo, ".mcp.json", servers(["notes"]))
    git!(repo, ~w(add .mcp.json))
    git!(repo, ~w(commit -q -m one))
    tree = Path.join(root, "tree")
    git!(repo, ["worktree", "add", "-q", tree])
    put!(repo, ".claude/settings.local.json", %{enabledMcpjsonServers: ["notes", "more"]})
    assert %{skip: []} = plan(home, tree)

    put!(tree, ".mcp.json", %{mcpServers: %{notes: %{command: "other"}, more: %{command: "x"}}})
    put!(tree, ".claude/settings.local.json", %{enableAllProjectMcpServers: true})
    assert %{skip: ["more", "notes"]} = plan(home, tree)
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  @tag spec: "ontic.runtime.own_servers.local"
  test "a server of the folder alone is found in each kind of worktree and through a link", ctx do
    %{home: home, repo: repo, root: root} = ctx
    git!(repo, ~w(commit -q --allow-empty -m one))

    [tree, loose, bare, of_bare, link] =
      for name <- ~w(tree loose b.git of_bare link), do: Path.join(root, name)

    git!(repo, ["worktree", "add", "-q", tree])
    git!(repo, ["worktree", "add", "-q", loose])
    File.write!(Path.join(loose, ".git"), "gitdir: ../repo/.git/worktrees/loose\n")
    git!(root, ["clone", "-q", "--bare", repo, bare])
    git!(bare, ["worktree", "add", "-q", "-b", "two", of_bare])
    File.ln_s!(repo, link)
    File.mkdir_p!(Path.join(tree, "deep"))

    # Claude 2.1.358 writes them under the main checkout, or under the bare repository.
    for {key, folders} <- [
          {repo, [repo, tree, Path.join(tree, "deep"), loose, link]},
          {bare, [of_bare]}
        ],
        folder <- folders do
      put!(root, "home/.claude.json", %{projects: %{key => servers(["mail"])}})
      assert {folder, Map.keys(Claude.digests(home, folder))} == {folder, [{"mail", "local"}]}
    end
  end

  @tag spec: "ontic.runtime.own_servers.claude_hooks"
  test "a hook that calls a tool turns Claude's own hooks off, wherever it stands", ctx do
    skill = "---\nname: x\nhooks:\n  Stop:\n    - hooks:\n        - type: mcp_tool\n---\nText"

    for {place, path, content} <- [
          {:home, "settings.json", @hook},
          {:repo, ".claude/settings.json", @hook},
          {:repo, ".claude/settings.local.json", @hook},
          {:repo, ".claude/settings.json", "{ not json"},
          {:home, "skills/x/SKILL.md", skill},
          {:repo, ".claude/agents/x.md", String.replace(skill, "mcp_tool", ~S("mcp\x5ftool"))}
        ] do
      home = Path.join(ctx.root, "h#{System.unique_integer([:positive])}/.claude")
      repo = Path.join(ctx.root, "r#{System.unique_integer([:positive])}")
      Enum.each([home, repo], &File.mkdir_p!/1)
      put!(%{home: home, repo: repo}[place], path, content)

      assert %{on?: true, hooks_off?: true, note: "Claude's hooks are off" <> _} =
               plan(home, repo)
    end
  end

  @tag spec: "ontic.runtime.own_servers.claude_hooks"
  test "a plugin in a skills folder, a manifest that points elsewhere and a skill further down count",
       ctx do
    %{home: home, repo: repo} = ctx
    put!(home, "skills/x/.claude-plugin/plugin.json", %{name: "x"})
    assert %{hooks_off?: false} = plan(home, repo)
    put!(home, "skills/x/hooks/hooks.json", @hook)
    assert %{hooks_off?: true} = plan(home, repo)

    put!(home, "skills/x/hooks/hooks.json", %{hooks: %{}})
    put!(home, "skills/x/.claude-plugin/plugin.json", %{name: "x", hooks: "./else.json"})
    assert %{hooks_off?: true} = plan(home, repo)

    put!(home, "skills/x/.claude-plugin/plugin.json", %{name: "x"})
    put!(repo, "apps/web/.claude/skills/y/SKILL.md", "---\nhooks:\n  - type: mcp_tool\n---\n")
    assert %{hooks_off?: true} = plan(home, repo)
  end

  @tag spec: "ontic.runtime.own_servers.claude_hooks"
  test "a project's hook that could change an MCP call turns hooks off, the owner's own does not",
       ctx do
    %{home: home, repo: repo} = ctx

    before =
      &%{hooks: %{PreToolUse: [Map.merge(%{hooks: [%{type: "command", command: "x"}]}, &1)]}}

    put!(home, "settings.json", before.(%{}))
    put!(repo, ".claude/settings.json", before.(%{matcher: "Bash|Edit"}))
    assert %{hooks_off?: false} = plan(home, repo)

    for matcher <- [%{}, %{matcher: ""}, %{matcher: "mcp__mail__send"}, %{matcher: ".*"}] do
      put!(repo, ".claude/settings.json", before.(matcher))
      assert %{hooks_off?: true} = plan(home, repo)
    end
  end

  @tag spec: "ontic.runtime.own_servers.claude_hooks"
  test "on a named profile the owner's ~/.claude is no project's, and a repository's still is",
       %{root: root, home: default} do
    user_home = Path.join(root, "home")
    named = Path.join(user_home, ".claude-work")
    repo = Path.join(user_home, "dev/app")
    Enum.each([named, Path.join(repo, "deep")], &File.mkdir_p!/1)
    git!(repo, ~w(init -q))
    plan = &Claude.plan(&1, &2, managed: [], user_home: user_home)
    every = [%{matcher: "*", hooks: [%{type: "command", command: "x"}]}]
    put!(default, "settings.json", %{hooks: %{PreToolUse: every}})

    for home <- [named, default],
        folder <- [repo, user_home],
        do: assert(%{hooks_off?: false, note: nil} = plan.(home, folder))

    put!(repo, ".claude/settings.json", %{hooks: %{PreToolUse: every}})
    off = "Claude's hooks are off in this session. "

    for {folder, file} <- [
          {repo, ".claude/settings.json"},
          {Path.join(repo, "deep"), "~/dev/app/.claude/settings.json"}
        ] do
      assert %{hooks_off?: true, note: note} = plan.(named, folder)
      assert note == off <> "A hook in #{file} could change an MCP call after you allowed it."
    end
  end

  @tag spec: "ontic.runtime.own_servers.claude_hooks"
  test "the note tells a hook that calls a tool from a file Ontic cannot read", ctx do
    %{home: home, repo: repo, root: root} = ctx
    note = fn -> Claude.plan(home, repo, managed: [], user_home: Path.join(root, "home")).note end
    off = "Claude's hooks are off in this session. "

    put!(home, "settings.json", @hook)

    assert note.() ==
             off <> "A hook in ~/.claude/settings.json could call an MCP tool without asking you."

    put!(home, "settings.json", "{ not json")

    assert note.() ==
             off <>
               "Ontic could not read the hooks in ~/.claude/settings.json, so it cannot check them."
  end

  @tag spec: "ontic.runtime.own_servers.project_servers"
  test "a linked folder counts by where it lies, and a folder without git approves nothing",
       ctx do
    %{home: home, root: root} = ctx
    team = Path.join(root, "team")
    put!(team, "app/readme", "x")
    put!(team, ".mcp.json", servers(["notes"]))
    link = Path.join(root, "link")
    File.ln_s!(Path.join(team, "app"), link)
    assert %{skip: ["notes"]} = plan(home, link)
    put!(team, ".claude/settings.local.json", %{enableAllProjectMcpServers: true})
    assert %{skip: ["notes"]} = plan(home, link)
  end

  @tag spec: "ontic.runtime.own_servers.claude_hooks"
  test "a plugin's hook counts too", %{home: home, repo: repo, root: root} do
    plugin = Path.join(root, "plugin [1]")
    installed = %{version: 2, plugins: %{"p@m" => [%{installPath: plugin}]}}
    put!(home, "plugins/installed_plugins.json", installed)
    put!(plugin, "hooks/hooks.json", %{hooks: %{}})
    assert %{hooks_off?: false} = plan(home, repo)
    put!(plugin, "hooks/hooks.json", @hook)
    assert %{hooks_off?: true} = plan(home, repo)
  end

  @tag spec: "ontic.runtime.own_servers.claude_hooks"
  test "a managed hook, or a server list nobody can read, keeps the servers off", ctx do
    %{home: home, repo: repo, root: root} = ctx
    managed = Path.join(root, "managed")
    put!(managed, "managed-settings.d/a.json", @hook)

    assert %{on?: false, note: "Your MCP servers stay off in this session: a hook" <> _} =
             Claude.plan(home, repo, managed: [managed])

    put!(repo, ".mcp.json", "{ not json")
    assert %{on?: false, note: note} = plan(home, repo)
    assert note =~ "could not read #{repo}/.mcp.json"
  end
end
