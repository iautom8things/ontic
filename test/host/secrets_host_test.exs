defmodule Ontic.Host.SecretsHostTest do
  # Ontic.Secrets.CLI against the real secret-scan, with its known-values
  # store in a tmp XDG_STATE_HOME. Test values are made at runtime, so no
  # token-shaped literal sits in the source.
  use ExUnit.Case, async: false

  alias Ontic.Secrets
  alias Ontic.Secrets.CLI

  @moduletag :host

  setup do
    %{env: [{"XDG_STATE_HOME", Ontic.TestTmp.dir!("secret-scan-state")}]}
  end

  @tag spec: "ontic.ledger.secrets_fail_closed"
  test "a remembered test value is found by its span, and clean text passes", %{env: env} do
    known = "ontic-known-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

    {_, 0} =
      System.cmd("sh", ["-c", ~s(printf '%s\\n' "$KNOWN" | secret-scan remember)],
        env: [{"KNOWN", known} | env],
        stderr_to_stdout: true
      )

    text = "Café standup: the key is #{known}, the rest is fine"

    assert {:found, [%{kind: "known-value"} = finding]} = CLI.screen(text, env: env)

    assert Secrets.redact(text, [finding]) ==
             "Café standup: the key is [redacted], the rest is fine"

    refute inspect(finding) =~ known

    assert CLI.screen("Zuri owns the poller", env: env) == :clean
  end

  @tag spec: "ontic.ledger.secrets_fail_closed"
  test "an unknown token shape is found", %{env: env} do
    token = "AKIA" <> for(_ <- 1..16, into: "", do: <<Enum.random(Enum.concat(?A..?Z, ?2..?7))>>)
    text = "rotate the aws key #{token} today"

    assert {:found, [%{start: 19, length: 20} = finding]} = CLI.screen(text, env: env)
    refute inspect(finding) =~ token
  end
end
