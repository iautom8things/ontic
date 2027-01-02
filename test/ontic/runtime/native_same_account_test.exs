defmodule Ontic.Runtime.NativeSameAccountTest do
  use Ontic.RuntimeCase, async: true
  @moduletag :runtime

  alias Ontic.{Domains, HostCatalog, Messages, Repo, ToolsHelpers}
  alias Ontic.Runtime.{Executables, Launch, Profiles}
  alias Ontic.Tools.Context

  @token "example"
  @unknown {:error, {:unknown_profile, :codex, "team"}}

  setup do
    dir = Ontic.TestTmp.dir!("same-account")
    home = Path.join(dir, ".codex")
    team = Path.join(dir, ".codex-team")
    File.mkdir_p!(team)

    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    Ontic.TestEnv.put(Profiles, check_installed: true)
    Ontic.TestEnv.put(Profiles.Native, home: home)
    paths = Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :config, Path.join(dir, "config/ontic"))
    Ontic.TestEnv.put(Ontic.Paths, paths)

    codex = Path.join(dir, "codex")

    # It lists no MCP servers and no hooks, and runs a session on the fake harness.
    File.write!(codex, """
    #!/bin/sh
    case "$*" in *"mcp list --json") echo '[]'; exit;; esac
    [ -n "$ONTIC_SESSION" ] || exit 1
    exec '#{Ontic.FakeHarness.executable()}' "$@"
    """)

    File.chmod!(codex, 0o755)
    Ontic.TestEnv.put(Executables, codex: codex)

    HostCatalog.put_for_test(%{
      readiness: %{harnesses: %{codex: %{ready: true, modes: [:ask, :run_free]}}},
      profiles: %{codex: ["default"]}
    })

    %{dir: dir, home: home, team: team}
  end

  @tag spec: "ontic.runtime.session.req.native_same_account"
  test "a name whose folder the default home links to launches on the default account",
       %{home: home, team: team} do
    File.ln_s!(team, home)

    assert Profiles.fetch(:codex, "team") == Profiles.fetch(:codex, "default")
    assert Profiles.installed?(:codex, "team")
    assert HostCatalog.installed?(HostCatalog.snapshot(), :codex, "team")
    refute Profiles.installed?(:codex, "other")

    version = %{harness: :codex, profile: "team", model: "gpt-6-sol", permission: :ask}
    session = %{id: Ecto.UUID.generate(), token: @token}
    assert {:ok, launch} = Launch.build(version, session, nil)
    assert launch.profile_home == home
    assert {"CODEX_HOME", home} in launch.env
  end

  @tag spec: "ontic.runtime.session.req.native_same_account"
  test "a registry entry decides where the name lives", %{dir: dir, home: home, team: team} do
    File.mkdir_p!(home)
    register!(%{"config_dir" => home})
    assert Profiles.fetch(:codex, "team") == Profiles.fetch(:codex, "default")

    # Its own variables can name another account.
    register!(%{"config_dir" => home, "env" => %{"OPENAI_BASE_URL" => "https://example.com"}})
    assert Profiles.fetch(:codex, "team") == @unknown

    # Another folder wins over the link beside the default home.
    File.rmdir!(home)
    File.ln_s!(team, home)
    other = Path.join(dir, "other")
    File.mkdir_p!(other)
    register!(%{"config_dir" => other})
    assert Profiles.fetch(:codex, "team") == @unknown
  end

  @tag spec: "ontic.runtime.session.req.native_same_account"
  test "a name that is not proven to be the default account is refused",
       %{dir: dir, home: home, team: team} do
    # No default home, a plain one, and links to another and to a missing folder.
    assert Profiles.fetch(:codex, "team") == @unknown

    File.mkdir_p!(home)
    assert Profiles.fetch(:codex, "team") == @unknown
    refute Profiles.installed?(:codex, "team")

    File.rmdir!(home)
    other = Path.join(dir, ".codex-other")
    File.mkdir_p!(other)
    File.ln_s!(other, home)
    assert Profiles.fetch(:codex, "team") == @unknown

    File.rm!(home)
    File.ln_s!(team, home)
    File.rmdir!(team)
    assert Profiles.fetch(:codex, "team") == @unknown
  end

  @tag spec: "ontic.runtime.session.req.native_same_account"
  test "a name that is no single safe segment is refused", %{dir: dir, home: home} do
    # Each of these would name the folder behind the link.
    File.mkdir_p!(Path.join(dir, ".codex-a/b"))
    File.ln_s!(Path.join(dir, ".codex-a/b"), home)

    for name <- ["a/b", "a/../.codex-a/b", "../other", "..", "", "a/b\n"] do
      assert {:error, {:unknown_profile, :codex, ^name}} = Profiles.fetch(:codex, name)
    end
  end

  @tag spec: "ontic.runtime.session.req.native_same_account"
  test "the name is off when the owner turned the default account off", %{home: home, team: team} do
    {:ok, _} = Domains.set_profile_disabled(:owner, {:codex, "default"}, true)
    assert Domains.refusal({:codex, "team"}) == nil

    File.ln_s!(team, home)
    assert Domains.refusal({:codex, "team"}) =~ "Codex default is disabled."
    refute Domains.enabled?({:codex, "team"})
  end

  @tag spec: "ontic.runtime.session.req.native_same_account"
  test "a message wakes an agent on the linked name, and else says which login is missing",
       %{seeded: s, home: home, team: team} do
    {:ok, _} =
      Ontic.Agents.update(
        :owner,
        s.pm,
        %{harness: :codex, profile: "team", model: "gpt-6-sol"},
        s.pm.version
      )

    caller = s.pm |> sender!() |> Context.for_session()

    assert {:error, why} = Messages.send(caller, s.pm.id, "Hello", "messages.send")
    assert why =~ "has no Codex profile named team."
    assert why =~ "can pick another one in the agent's settings, under Agents"
    refute why =~ "the harness did not start"

    File.ln_s!(team, home)
    assert {:ok, %{to: %{session: id}}} = Messages.send(caller, s.pm.id, "Hello", "messages.send")
    assert %{harness: :codex, profile: "team"} = Repo.get!(Ontic.Sessions.Session, id)
  end

  # A worker of the same project, so nothing crosses a domain.
  defp sender!(pm), do: ToolsHelpers.session!(pm, kind: :worker, ticket_ref: "app-1")

  defp register!(entry) do
    path = Profiles.registry_path(:codex)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(%{"profiles" => %{"team" => entry}}))
  end
end
