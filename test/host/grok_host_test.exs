defmodule Ontic.Host.GrokHostTest do
  # Stage H on homebox, against the installed grok 1.0.x and no model
  # call: the initialize-only canary under a tmp GROK_HOME, and the launch
  # on the real binary path, where each permission's argv is started and
  # answers initialize. HOME is a tmp dir (make gates-host); the real home
  # is only where the binary lives, and no Grok profile home is opened.
  use ExUnit.Case, async: false

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Harness.ACP.Canary
  alias Ontic.Harness.Grok
  alias Ontic.Runtime.Launch

  @moduletag :host
  @moduletag timeout: 120_000

  defp grok, do: Path.join(Ontic.TestTripwire.real_home(), ".local/bin/grok")

  @tag spec: "ontic.harness.acp.req.canary_model_free"
  @tag spec: "ontic.harness.acp.scn.canary_initialize_only"
  test "the installed grok answers the initialize-only canary the way the recording does" do
    home = Ontic.TestTmp.dir!("grok-canary-home")

    assert %{status: :match, differences: []} = Grok.canary(executable: grok(), home: home)
    assert Path.wildcard(Path.join(home, "sessions/*/*/updates.jsonl")) == []
  end

  @tag spec: "ontic.harness.acp.req.grok_launch"
  @tag spec: "ontic.harness.acp.scn.grok_env_scrubbed"
  test "the launch runs the real grok 1.0.x by absolute path, on the registry's GROK_HOME, and each permission's argv starts and answers initialize" do
    {version, 0} = System.cmd(grok(), ["--version"])
    assert version =~ ~r/\Agrok 1\.0\.\d+ /

    registry = Ontic.TestTmp.dir!("grok-registry")
    home = Ontic.TestTmp.dir!("grok-profile-home")
    config = Path.join([registry, "grok-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(config))
    File.write!(config, Jason.encode!(%{"profiles" => %{"personal" => %{"config_dir" => home}}}))
    put_env(Ontic.Runtime.Profiles, root: registry)
    put_env(Launch, grok: grok())

    for permission <- [:run_free, :ask] do
      definition = %{
        harness: :grok,
        model: "grok-4.5-low",
        profile: "personal",
        permission: permission
      }

      session = %{id: Ecto.UUID.generate(), kind: :chat, token: "t"}
      {:ok, launch} = Launch.build(definition, session, nil)

      assert launch.executable == grok()
      assert Grok.argv(launch) == ["agent", "--no-leader", "stdio"]
      assert Map.new(launch.env)["GROK_HOME"] == home

      result =
        Canary.run(:grok,
          executable: launch.executable,
          argv: Grok.argv(launch),
          env: [{"GROK_HOME", home}],
          recording: Grok.recording()
        )

      assert %{status: :match} = result, "#{permission}: #{inspect(result.differences)}"
    end
  end
end
