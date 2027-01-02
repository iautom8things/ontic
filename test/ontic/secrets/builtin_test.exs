defmodule Ontic.Secrets.BuiltinTest do
  use Ontic.DataCase, async: true
  @moduletag :secrets
  alias Ontic.Secrets

  # Apart from their values, so the audit of this repository reads no credential here.
  @key "API_KEY"
  @password "password"
  @token "token"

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
        {"a 1Password reference with a query", "op://Harbor/Kite/token?attribute=otp",
         "op://Harbor/Kite/token?fake-value-1"},
        {"a 1Password reference with a variable", "op://$VAULT/${ITEM}/token",
         "op://$VAULT:fake-value-1"},
        {"a placeholder", "${KITE_TOKEN}", "${KITE_TOKEN}fake-value-1"},
        {"a placeholder with a default", "${KITE_TOKEN:-none yet}", "{KITE_TOKEN:-fake-value-1}"},
        {"a variable", "$KITE_TOKEN", "$KITE-fake-value-1"},
        {"a path in the home folder", "~/.config/kite/token", "~fake-value-1"},
        {"a path from $HOME", "$HOME/.config/kite/token", "$HOME:fake-value-1"},
        {"a keychain address", "keychain:kite/robin@example.com", "keychains-fake-value-1"},
        {"a plain word", "refreshed", "refreshed1"},
        {"a word that is too long", "configuration", "correcthorsebattery"},
        {"a word in capitals", "Refreshed", "REFRESHEDXQ"}
      ] do
    test "#{name} is no credential, and a value like it is one" do
      passes = unquote(passes)
      stopped = unquote(stopped)

      for before <- ["#{@token}: ", "#{@token}:", "#{@token} = ", "Bearer ", "bearer\n"],
          # A plain word passes only after `token:` and `bearer`.
          not String.ends_with?(before, "= ") or not (passes =~ ~r/\A[A-Za-z]+\z/) do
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

  test "a command that fetches the secret passes, and a secret in the command does not" do
    for command <- [
          "$(cat /run/kite)",
          "$(security find-generic-password -s kite -w)",
          ~s|$(op read "op://Harbor/Kite/token")|,
          "$(cat $(pwd)/kite)"
        ],
        text <- [command, ~s("#{command}"), "#{command}. Then", "#{command}` is set"],
        do: assert({text, screen("#{@key}=#{text}")} == {text, :clean})

    text = "#{@token}=$(login --#{@password}=correcthorse -q) now"
    assert {:found, [hit]} = screen(text)
    assert Secrets.redact(text, [hit]) == "token=$(login --[redacted] -q) now"
    assert kinds("token=$(cat kite)fake-value-1") == ["credential"]
  end

  test "an empty value does not take the next line" do
    for text <- [
          "#{@key}=\nCOLOR=teal-green",
          "#{@password}:\r\n  robin-hood-1",
          "#{@token}: \n\nkite-list"
        ],
        do: assert({text, screen(text)} == {text, :clean})

    assert kinds("#{@key}=\nDB_#{@password}=Kite4Harbor9") == ["credential"]
    assert screen("Set `#{@token}=$KITE_TOKEN` first") == :clean
  end

  test "a password in a URL, a web token and a PGP key are found" do
    url = &"postgres://kite:#{&1}@#{&2}/garden"
    real = "Kite4Harbor9"

    for host <- ["db.example.com", "db1,db2.example.com", "10.0.0.7", "[2001:db8::7]"] do
      assert {:found, [hit]} = screen(url.(real, host))
      assert Secrets.redact(url.(real, host), [hit]) == url.("[redacted]", host)
    end

    for host <- ~w(localhost 127.0.0.1 0.0.0.0 [::1] host.docker.internal db postgres),
        do: assert({host, screen(url.(real, host))} == {host, :clean})

    assert screen("Use postgres://kite:#{real}@db.") == :clean

    for password <- ~w(changeme example your-password %s {password} {{password}} *** xxx),
        do: assert({password, screen(url.(password, "db.example.com"))} == {password, :clean})

    for text <- [
          "http://a.example.com:4000,robin@example.com",
          "http://a.example.com:80|robin@example.org"
        ],
        do: assert({text, screen(text)} == {text, :clean})

    for {password, host} <- [
          {"[redacted]", "db.example.com"},
          {"password", "db.example.com"},
          {"$DB_PASS", "db.example.com"},
          {"${DB_PASS}", "db.example.com"}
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
