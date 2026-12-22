defmodule Ontic.Bw.DistributionTest do
  use ExUnit.Case, async: true

  @moduletag :bw
  alias Ontic.Bw.Distribution

  @tag spec: "ontic.workers.req.local_board"
  test "configured tool paths survive but cannot restore Git overrides or prompts" do
    overrides = [
      {"PATH", "/tools"},
      {"GIT_TERMINAL_PROMPT", "1"},
      {"GIT_CONFIG_KEY_23", "user.name"},
      {"BW_CONFIG", false}
    ]

    [:clear | env] = Ontic.Bw.GitEnv.for_exec(overrides)
    assert List.keyfind(env, "PATH", 0) == {"PATH", "/tools"}
    refute List.keymember?(env, "BW_CONFIG", 0)
    git = for {"GIT_" <> _ = key, _} <- env, do: key
    assert git == ["GIT_TERMINAL_PROMPT"]
    assert List.keyfind(env, "GIT_TERMINAL_PROMPT", 0) == {"GIT_TERMINAL_PROMPT", "0"}
  end

  @tag spec: "ontic.workers.req.local_board"
  test "a starter resolves only its packaged executable" do
    Ontic.TestEnv.mark_async()
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    dir = Ontic.TestTmp.dir!("starter-bin")
    Ontic.TestEnv.put(Distribution, bundle_dir: dir)
    assert :missing_bundle == Distribution.executable("bw", [])
    assert {:error, message} = Ontic.Bw.CLI.run(["--help"])
    assert message =~ "bundled Beadwork executable"
    exe = Path.join(dir, "bw")
    File.write!(exe, "")
    File.chmod!(exe, 0o600)
    assert :missing_bundle == Distribution.executable("bw", [])
    File.chmod!(exe, 0o700)
    assert Distribution.executable("bw", [{"PATH", "/missing"}]) == exe
    assert Distribution.provisioner([]) == exe
    refute Distribution.executable("bw-url", [])
  end
end
