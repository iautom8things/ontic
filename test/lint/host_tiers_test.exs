defmodule Ontic.Lint.HostTiersTest do
  # Runs under make gates-host, which this module also drives on probe files.
  use ExUnit.Case, async: true

  import Ontic.Tiers

  @moduletag :host
  @moduletag timeout: 180_000

  @tag spec: "ontic.platform.make_redirects_home"
  test "make gates-host runs host tests with HOME and the XDG roots in a tmp dir" do
    tmp = Path.expand(System.tmp_dir!())
    real_home = Ontic.TestTripwire.real_home()

    for var <- ["HOME", "XDG_STATE_HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME"] do
      value = var |> System.fetch_env!() |> Path.expand()
      assert String.starts_with?(value, tmp <> "/"), "#{var}=#{value} is outside #{tmp}"
      refute String.starts_with?(value, real_home), "#{var}=#{value} is under the real home"
    end
  end

  @tag spec: "ontic.platform.make_redirects_home"
  test "host-tests removes a locked cache, leaves symlink targets alone and preserves exit status" do
    dir = Ontic.TestTmp.dir!("cache")
    runner = Path.join(dir, "runner")
    outside = Path.join(dir, "outside")
    outside_dir = Path.join(dir, "outside-dir")
    child = Path.join(outside_dir, "child")
    File.mkdir!(outside_dir)
    File.write!(child, "nested")
    File.write!(outside, "untouched")

    on_exit(fn ->
      File.chmod!(outside_dir, 0o755)
      File.chmod!(child, 0o644)
      File.chmod!(outside, 0o644)
    end)

    File.chmod!(child, 0o444)
    File.chmod!(outside_dir, 0o555)
    File.chmod!(outside, 0o444)

    File.write!(runner, """
    set -eu
    cache="$HOME/go/pkg/mod/example"
    mkdir -p "$cache"
    touch "$cache/go.mod"
    chmod 0444 "$cache/go.mod"
    ln -s "$2" "$cache/file-link"
    ln -s "$3" "$cache/dir-link"
    chmod 0555 "$cache"
    chmod 0000 "$HOME/go/pkg/mod"
    echo "probe ran: host HOME=$HOME"
    echo "1 test, 0 failures"
    exit "$1"
    """)

    for code <- [0, 37] do
      command = ~s(bash "#{runner}" #{code} "#{outside}" "#{outside_dir}")
      {output, result} = make("host-tests", TEST_RUNNER: command)

      assert [home] = homes(output)
      refute File.exists?(home)
      assert File.read!(outside) == "untouched"
      assert Bitwise.band(File.stat!(outside).mode, 0o777) == 0o444
      assert File.ls!(outside_dir) == ["child"]
      assert Bitwise.band(File.stat!(outside_dir).mode, 0o777) == 0o555
      assert File.read!(child) == "nested"
      assert Bitwise.band(File.stat!(child).mode, 0o777) == 0o444

      if code == 0 do
        assert result == 0
      else
        assert result != 0
        assert output =~ "Error #{code}"
      end
    end
  end

  @tag spec: "ontic.platform.gates_host_secret_scan"
  test "make gates-host fails and names a fixture that holds a token shape" do
    fixtures = Path.join(Ontic.TestTmp.dir!("fixtures"), "test/fixtures")
    turn = Path.join(fixtures, "claude/turn.jsonl")
    File.mkdir_p!(Path.dirname(turn))
    File.write!(turn, ~s({"type":"text","text":"hello"}\n))

    {clean, 0} = make("scan-fixtures", FIXTURES: fixtures)
    refute clean =~ "provider token"

    dangling = fixtures <> "-dangling"
    File.ln_s!(fixtures <> "-absent", dangling)
    {output, status} = make("scan-fixtures", FIXTURES: dangling)
    assert status != 0
    assert output =~ "Missing fixture directory"

    # A fake GitHub token: ghp_ and 36 letters, built here so no token shape is committed.
    token = "ghp_" <> String.slice(String.duplicate("abcdefghijklmnopqrstuvwxyz", 2), 0, 36)
    File.write!(turn, ~s({"type":"text","text":"#{token}"}\n))

    {output, status} = make("gates-host", FIXTURES: fixtures, TEST_ARGS: probe("tiers"))

    assert status != 0
    assert output =~ "test/fixtures/claude/turn.jsonl:1  provider token"
    refute output =~ token
    assert ran(output) == []
  end

  @tag spec: "ontic.platform.zero_tests_fail"
  test "make gates-host passes with a host test and fails when none ran" do
    {output, 0} = make("gates-host", TEST_ARGS: probe("tiers"))
    assert ran(output) == ["concurrency", "host"]

    {output, status} = make("gates-host", TEST_ARGS: probe("mistagged"))
    assert status != 0
    assert output =~ "gates-host: zero gates-host tests ran, failing"
  end
end
