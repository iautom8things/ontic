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

  # Each form with what passes, and a value of the same form that is still stopped.
  for {name, passes, stopped} <- [
        {"text that was cleaned", "[redacted]", "[redacted]fake-value-1"},
        {"a 1Password reference", "op://Harbor/Kite/token", "op:/fake-value-12"},
        {"a 1Password reference with a password", "op://Harbor/Kite",
         "op://kite:fake-value@harbor"},
        {"a placeholder", "${KITE_TOKEN}", "${KITE_TOKEN:-fake-value-1}"},
        {"half a placeholder", "${KITE}", "$KITE_fake_value_1"},
        {"a plain word", "refreshed", "refreshed1"},
        {"a word that is too long", "configuration", "correcthorsebattery"},
        {"a word in capitals", "Refreshed", "REFRESHEDXQ"}
      ] do
    test "#{name} is no credential, and a value like it is one" do
      passes = unquote(passes)
      stopped = unquote(stopped)

      for before <- ["token: ", "token:", "token:\n", "token:  \n  ", "Bearer ", "bearer\n"] do
        assert {passes, before, screen(before <> passes)} == {passes, before, :clean}
        assert {passes, before, screen(before <> passes <> ". Then")} == {passes, before, :clean}
        assert {stopped, before, kinds(before <> stopped)} == {stopped, before, ["credential"]}

        for quote <- ["\"", "'"] do
          assert kinds(before <> quote <> stopped <> quote) == ["credential"]
          quoted = screen(before <> quote <> passes <> quote)
          word? = passes =~ ~r/\A[A-Za-z]+\z/
          assert {passes, quoted != :clean} == {passes, word?}
        end
      end
    end
  end

  test "a plain word is a credential after the other names, and where a value stands near it" do
    for text <- [
          "password: refreshed",
          "secret: refreshed",
          "api_key: refreshed",
          "token=refreshed",
          "auth_token: refreshed",
          "\"token\": refreshed",
          "token: refreshed fake-value-1",
          "token: refreshed\nfake-value-1",
          "bearer refreshed: fake-value-1"
        ],
        do: assert({text, kinds(text)} == {text, ["credential"]})

    assert screen("the token: refreshed daily, then the kite flies") == :clean
    assert screen("bearer authentication is used") == :clean
  end

  test "a form that passes hides nothing that stands behind it" do
    for form <- ["[redacted]", "op://Harbor/Kite/token", "${KITE_TOKEN}", "refreshed"] do
      text = "token: #{form}, password: correcthorse"
      assert {:found, [hit]} = screen(text)
      assert Secrets.redact(text, [hit]) == "token: #{form}, [redacted]"
    end

    for text <- [
          "bearer password: correcthorse",
          "bearer password = correcthorse",
          "token: op://Harbor/Kite/password=correcthorse",
          "token: op://Harbor/bearer correcthorse"
        ],
        do: assert({text, kinds(text)} == {text, ["credential"]})

    assert {:found, [_, _]} =
             screen("password: [redacted] secret=correcthorse api_key=correcthorse")
  end

  test "a password in a URL, a web token and a PGP key are found" do
    url = &"postgres://kite:#{&1}@#{&2}/garden"
    assert {:found, [hit]} = screen(url.("fake-value-1", "db.example.com"))

    assert Secrets.redact(url.("fake-value-1", "db.example.com"), [hit]) ==
             url.("[redacted]", "db.example.com")

    for {password, host} <- [
          {"[redacted]", "db.example.com"},
          {"password", "db.example.com"},
          {"$DB_PASS", "db.example.com"},
          {"${DB_PASS}", "db.example.com"},
          {"fake-value-1", "localhost"}
        ],
        do: assert({password, host, screen(url.(password, host))} == {password, host, :clean})

    assert screen("http://localhost:4000/@kite and ssh://git@example.com:22/x") == :clean

    part = String.duplicate("a1", 10)
    assert kinds("sent eyJ#{part}.eyJ#{part}.#{part} there") == ["web token"]
    assert screen("eyJ#{part} alone") == :clean

    label = "PGP PRIVATE KEY BLOCK-----"
    key = "-----BEGIN #{label}\nabc\n-----END #{label}"
    assert {:found, [hit]} = screen(key)
    assert Secrets.redact(key <> " fin", [hit]) == "[redacted] fin"
  end

  defp screen(text), do: Secrets.Builtin.screen(text, [])

  defp kinds(text) do
    case screen(text) do
      {:found, hits} -> hits |> Enum.map(& &1.kind) |> Enum.uniq()
      clean -> clean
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
