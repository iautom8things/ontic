defmodule Ontic.Secrets.BuiltinTest do
  use Ontic.DataCase, async: true
  @moduletag :secrets
  alias Ontic.Secrets

  test "redaction covers the entire quoted value, including escaped quotes" do
    for value <- [~s("a longer password"), "'a longer password'", ~S("one \"two\" three")] do
      text = "🔐 password=" <> value <> " end"
      assert {:found, spans} = Secrets.Builtin.screen(text, [])
      assert Secrets.redact(text, spans) == "🔐 [redacted] end"
    end
  end

  test "screens nested credentials and multiline keys at Unicode codepoint offsets" do
    Ontic.TestEnv.put(Secrets, impl: Secrets.Builtin)
    assert :ok = Secrets.Builtin.self_test()
    prefix = "⚙️猫 "

    text =
      prefix <>
        "token=ghp_" <>
        String.duplicate("a", 24) <>
        "\n-----BEGIN RSA PRIVATE KEY-----\nabc\ndef\n-----END RSA PRIVATE KEY----- fin"

    assert {:found, [%{start: 4}, _, _] = spans} = Secrets.screen(text)
    assert Secrets.redact(text, spans) == prefix <> "[redacted]\n[redacted] fin"
    assert {:error, _} = Secrets.screen(<<255>>)
    assert :clean = Secrets.screen("ordinary text")
  end
end
