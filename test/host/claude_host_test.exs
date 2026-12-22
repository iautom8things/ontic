defmodule Ontic.Host.ClaudeHostTest do
  # Stage C2 on homebox, against the real tools and no model call: the
  # protocol canary on the installed claude through the agent shim, the
  # secret scan of the Claude fixtures, and Ontic.Usage against the real
  # agent-usage. HOME is a tmp dir (make gates-host); the real home is only
  # where the agent shims and agent-usage's caches live, and nothing here
  # writes there.
  use OnticWeb.ConnCase, async: false

  alias Ontic.Canary

  @moduletag :host
  @moduletag timeout: 120_000

  @fixtures Path.expand("../fixtures/claude", __DIR__)

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))

  defp fake_token, do: "ghp_" <> for(_ <- 1..36, into: "", do: <<Enum.random(?a..?z)>>)

  @tag spec: "ontic.harness.claude.req.canary_model_free"
  @tag spec: "ontic.harness.claude.req.canary_matches_recording"
  @tag spec: "ontic.harness.claude.req.usage_failure"
  @tag spec: "ontic.harness.claude.req.limit_ends_turn"
  test "the installed claude matches the canary through the shim and Ontic.Usage reads real agent-usage rows" do
    shim =
      Path.join(Ontic.TestHost.shim_dir(), "claude")

    result = Canary.run(:claude, executable: shim, home: Ontic.TestTmp.dir!("canary-home"))

    assert %{status: :match, differences: [], version: version, pid: pid} = result
    assert version =~ ~r/\A\d+\.\d+\.\d+\z/
    refute alive?(pid)

    env = [{"HOME", Ontic.TestTripwire.real_home()}]

    for profile <- ["personal", Ontic.TestHost.work_profile()] do
      case Ontic.Usage.reset_at(:claude, profile, env: env) do
        {:ok, %DateTime{}} -> :ok
        {:error, why} -> assert why =~ "no reset time"
      end
    end

    assert {:error, "agent-usage reports no reset time for no-such-profile"} =
             Ontic.Usage.reset_at(:claude, "no-such-profile", env: env)
  end

  @tag spec: "ontic.harness.claude.req.fixtures_scanned"
  @tag spec: "ontic.harness.claude.scn.fixtures_clean"
  test "the committed Claude fixtures scan clean, and a planted key fails the scan naming its file" do
    assert {_output, 0} = Ontic.Tiers.make("scan-fixtures", FIXTURES: @fixtures)

    copy = Ontic.TestTmp.dir!("fixtures-copy")
    File.cp_r!(@fixtures, copy)
    File.write!(Path.join(copy, "planted.jsonl"), Jason.encode!(%{"key" => fake_token()}) <> "\n")

    assert {output, status} = Ontic.Tiers.make("scan-fixtures", FIXTURES: copy)
    assert status != 0
    assert output =~ "planted.jsonl"
  end
end
