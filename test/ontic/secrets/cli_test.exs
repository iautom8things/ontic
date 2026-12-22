defmodule Ontic.Secrets.CLITest do
  # Each branch of Ontic.Secrets.CLI against the fake secret-scan in
  # test/support/bin, put first on the PATH it runs with.
  use ExUnit.Case, async: true

  @moduletag :secrets

  import ExUnit.CaptureLog

  alias Ontic.Secrets.CLI

  @fake_bin Path.expand("../../support/bin", __DIR__)

  defp screen(text, mode, extra \\ []) do
    CLI.screen(text,
      timeout: 500,
      env: [{"PATH", @fake_bin <> ":/usr/bin:/bin"}, {"FAKE_SECRET_SCAN", mode} | extra]
    )
  end

  @tag spec: "ontic.ledger.secrets_fail_closed"
  test "a finding comes back as spans, without the text" do
    text = "standup notes\nkey SCREEN-ME moved to 10:00"

    assert {:found, [%{kind: "fake", start: start, length: 9}] = findings} =
             screen(text, "finding")

    assert text |> String.to_charlist() |> Enum.slice(start, 9) |> List.to_string() == "SCREEN-ME"
    assert Ontic.Secrets.redact(text, findings) == "standup notes\nkey [redacted] moved to 10:00"
    refute inspect(findings) =~ "SCREEN-ME"
    assert screen("Zuri owns the poller", "clean") == :clean
  end

  @tag spec: "ontic.ledger.secrets_fail_closed"
  test "output that is not JSON is a failure whose reason never repeats the text" do
    text = "triage standup moved to 10:00"

    assert {:error, reason} = screen(text, "traceback")
    assert reason =~ "not JSON"
    refute reason =~ text

    assert {:error, "secret-scan exited with status 2"} = screen("Zuri owns the poller", "exit2")
  end

  @tag spec: "ontic.ledger.secrets_fail_closed"
  test "no answer within the timeout is unfinished and is never retried" do
    log = Path.join(Ontic.TestTmp.dir!("scan-hang"), "calls")

    {result, _log} =
      with_log(fn -> screen("Zuri owns the poller", "hang", [{"FAKE_SECRET_SCAN_LOG", log}]) end)

    assert {:error, {:unfinished, reason}} = result
    assert reason == "secret-scan did not answer within 500 ms"
    refute reason =~ "Zuri"
    assert File.read!(log) == "scan scan --json\n"
  end
end
