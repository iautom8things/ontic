defmodule Ontic.Host.AgyHostTest do
  # Stage G2 on homebox, against the installed agy and no model call: the
  # initialize-only canary through the real agy shim, the shim's one realm
  # profile, and the secret scan of the ACP fixtures. agy runs under a tmp
  # HOME, so it answers initialize from an empty home and never opens
  # the owner's ~/.gemini.
  use ExUnit.Case, async: false

  alias Ontic.Harness.Antigravity

  @moduletag :host
  @moduletag timeout: 120_000

  @fixtures Path.expand("../fixtures/acp", __DIR__)

  defp shims,
    do: Ontic.TestHost.shim_dir()

  defp fake_token, do: "ghp_" <> for(_ <- 1..36, into: "", do: <<Enum.random(?a..?z)>>)

  @tag spec: "ontic.harness.acp.req.canary_model_free"
  @tag spec: "ontic.harness.acp.scn.canary_initialize_only"
  @tag spec: "ontic.harness.acp.req.agy_unmodified"
  @tag spec: "ontic.harness.acp.scn.agy_argv_clean"
  test "the agy shim preserves argv/profile and the installed agy answers the initialize-only canary" do
    home = Ontic.TestTmp.dir!("agy-canary-home")
    result = Antigravity.canary(executable: Path.join(shims(), "agy"), env: [{"HOME", home}])

    assert %{status: :match, differences: [], version: version} = result
    assert version =~ ~r/\A\d+\.\d+\.\d+\z/

    dir = Ontic.TestTmp.dir!("next-agy")
    out = Path.join(dir, "seen")
    next = Path.join(dir, "agy")

    File.write!(next, """
    #!/bin/sh
    printf '%s\\n' "$AGENT_REALM_PROFILE" "$@" > '#{out}'
    """)

    File.chmod!(next, 0o755)

    {_, 0} =
      System.cmd(Path.join(shims(), "agy"), ["acp"],
        env: [
          {"PATH", shims() <> ":" <> dir <> ":/usr/bin:/bin"},
          {"HOME", Ontic.TestTmp.dir!("agy-shim-home")}
        ]
      )

    assert File.read!(out) == "antigravity-default\nacp\n"
  end

  @tag spec: "ontic.harness.acp.req.agy_no_tokens"
  test "the committed ACP fixtures scan clean, and a planted key fails the scan naming its file" do
    assert {_output, 0} = Ontic.Tiers.make("scan-fixtures", FIXTURES: @fixtures)

    copy = Ontic.TestTmp.dir!("acp-fixtures-copy")
    File.cp_r!(@fixtures, copy)
    File.write!(Path.join(copy, "planted.jsonl"), Jason.encode!(%{"key" => fake_token()}) <> "\n")

    assert {output, status} = Ontic.Tiers.make("scan-fixtures", FIXTURES: copy)
    assert status != 0
    assert output =~ "planted.jsonl"
  end
end
