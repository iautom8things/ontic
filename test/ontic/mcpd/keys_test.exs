defmodule Ontic.Mcpd.KeysTest do
  use ExUnit.Case, async: true

  @moduletag :mcpd

  alias Ontic.Mcpd.Keys
  alias Ontic.ScratchMcpd

  @tag spec: "ontic.outbox.mcpd_auth_derivation"
  @tag spec: "ontic.outbox.goldens_pinned"
  test "MCP credentials match mcpd's pinned golden and refresh when key files rotate or disappear" do
    golden = ScratchMcpd.golden!("ontic_auth")
    opts = [dir: Ontic.TestTmp.dir!("mcpd-auth")]
    key_file = Keys.key_path(opts)
    File.write!(key_file, golden["key"] <> "\n")

    assert Keys.beam_auth(opts) == {:ok, golden["tier_a"]["expected_header_value"]}
    sample = golden["tier_b"]["sample"]
    assert Keys.session_token(sample["claims"], opts) == {:ok, sample["expected_header_value"]}

    File.write!(key_file <> ".new", Ecto.UUID.generate())
    File.rename!(key_file <> ".new", key_file)
    assert {:ok, rotated} = Keys.beam_auth(opts)
    refute rotated == golden["tier_a"]["expected_header_value"]

    File.rm!(key_file)
    assert {:error, reason} = Keys.beam_auth(opts)
    assert reason =~ key_file
    refute :ets.member(Keys, key_file)
  end
end
