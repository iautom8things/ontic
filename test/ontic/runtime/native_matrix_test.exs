defmodule Ontic.Runtime.NativeMatrixTest do
  use Ontic.DataCase, async: true
  @moduletag :runtime

  alias Ontic.Runtime.{Executables, Gate, Launch, Profiles, Session.Core}
  alias Ontic.Harness.{Antigravity, Models}
  alias Ontic.HostCatalog

  @harnesses [:claude, :codex, :antigravity, :grok]

  setup do
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    Ontic.TestEnv.put(Profiles, check_installed: true)
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Builtin)
    dir = Ontic.TestTmp.dir!("native-matrix")
    Ontic.TestEnv.put(Antigravity, home: Path.join(dir, ".gemini"))
    Ontic.TestEnv.put(Profiles.Native, home: Path.join(dir, ".codex"))
    %{dir: dir}
  end

  @tag spec: "ontic.runtime.session.req.launch_executable"
  test "a ready CLI launches in Ask me and Run free, with MCP servers and after an update",
       %{dir: dir} do
    for h <- @harnesses do
      path = Path.join(dir, Atom.to_string(h))
      File.write!(path, "#!/bin/sh\ntouch '#{dir}/ran'\n")
      File.chmod!(path, 0o755)
      Ontic.TestEnv.put(Executables, [{h, path}])
      {:ok, exe, _stat} = Executables.candidate(h)

      HostCatalog.put_for_test(%{
        readiness: %{harnesses: %{h => %{ready: true, modes: [:ask, :run_free]}}},
        profiles: %{h => ["default"]}
      })

      version = %{harness: h, profile: "default", model: Models.default_model(h)}
      session = %{id: Ecto.UUID.generate(), token: "api-secret"}

      for mode <- [:ask, :run_free] do
        version = Map.put(version, :permission, mode)
        assert {:ok, launch} = Launch.build(version, session, nil)
        assert launch.permission == mode
        assert launch.executable == exe
        assert [:clear | pairs] = launch.env
        env = Map.new(pairs)
        assert env["ONTIC_MCP_TOKEN"] == session.token
        assert Map.has_key?(env, "ONTIC_GATE_TOKEN") == (h == :codex)
        assert Map.has_key?(env, "CODEX_HOME") == (h == :codex)
        refute Map.has_key?(env, "CLAUDE_CONFIG_DIR")
        refute Enum.any?(launch.argv, &String.contains?(&1, session.token))

        mounted = Map.put(version, :mcpd_mounts, ["slack"])
        assert {:ok, %{mcpd_mounts: ["slack"]}} = Launch.build(mounted, session, nil)
      end

      assert {:error, {:unknown_profile, ^h, "team"}} = Profiles.fetch(h, "team")
      assert Profiles.installed?(h, "default")
      assert [_ | _] = Models.entries(h, "default")
      refute File.exists?(Path.join(dir, "ran"))

      File.rename!(path, path <> ".old")
      File.cp!(path <> ".old", path)
      assert {:ok, _launch} = Launch.build(version, session, nil)
    end
  end

  @tag spec: "ontic.runtime.session.req.launch_executable"
  test "the catalog finds a signed-in CLI ready on its account alone", %{dir: dir} do
    replies = %{
      claude: {"9.9.9 (Claude Code)", ~s({"loggedIn":true})},
      antigravity:
        {"9.9.9",
         ~s({"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"g"}]}}})}
    }

    for {h, {version, account}} <- replies, signed_in? <- [true, false] do
      path = Path.join(dir, Atom.to_string(h))
      account = if signed_in?, do: account, else: "{}"

      File.write!(path, """
      #!/bin/sh
      [ "$1" = --version ] && { echo '#{version}'; exit; }
      echo '#{account}'
      """)

      File.chmod!(path, 0o755)
      Ontic.TestEnv.put(Executables, [{h, path}])

      assert %{installed: true, version: "9.9.9", ready: ^signed_in?, modes: modes} =
               Profiles.Native.probe(h)

      assert modes == if(signed_in?, do: [:ask, :run_free], else: [])
    end
  end

  @tag spec: "ontic.runtime.floor.live_permission"
  @tag spec: "ontic.web.threads.req.permission_toggle"
  test "native sessions allow toggling between ask and run_free and Gate honors live mode" do
    assert Gate.run_free?(%{native?: true, native_mode: :run_free, mode: :run_free})
    assert Gate.run_free?(%{native?: true, native_mode: :ask, mode: :run_free})
    refute Gate.run_free?(%{native?: true, native_mode: :run_free, mode: :ask})

    state = Core.new(native?: true, native_mode: :run_free, mode: :run_free)
    assert state.mode == :run_free
    {asked, effects} = Core.handle(state, {:command, {:permission, :ask}, DateTime.utc_now()})
    assert asked.mode == :ask
    assert Enum.any?(effects, &match?({:harness, {:permission_mode, :ask}}, &1))

    {freed, free_effects} =
      Core.handle(asked, {:command, {:permission, :run_free}, DateTime.utc_now()})

    assert freed.mode == :gate_answered
    assert Enum.any?(free_effects, &match?({:harness, {:permission_mode, :gate_answered}}, &1))
  end
end
