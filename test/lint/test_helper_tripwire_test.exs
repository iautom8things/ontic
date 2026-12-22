defmodule Ontic.Lint.TestHelperTripwireTest do
  use ExUnit.Case, async: true

  @moduletag :lint

  import Ontic.Tiers

  alias Ontic.TestTripwire

  @tmp_paths [
    lib: "/tmp/ontic-t/lib",
    state: "/tmp/ontic-t/state",
    config: "/tmp/ontic-t/config",
    logs: "/tmp/ontic-t/logs"
  ]

  defp violations(opts) do
    TestTripwire.violations(
      Keyword.merge(
        [roots: Ontic.Paths.roots(@tmp_paths), env: [], real_home: "/Users/example"],
        opts
      )
    )
  end

  @tag spec: "ontic.platform.test_helper_tripwire"
  test "the mcpd URL on 127.0.0.1:7425 stops mix test before any test runs" do
    args = Path.join(Ontic.TestTmp.dir!("tripwire"), "tripwire.args")
    File.write!(args, ~s(-ontic tripwire_probe_url <<\\"http://127.0.0.1:7425\\">>\n))

    {output, status} = mix_test([probe("tiers")], [{"ERL_AFLAGS", "-args_file #{args}"}])

    assert status != 0
    assert output =~ "test_helper: refusing to run tests"
    assert output =~ "http://127.0.0.1:7425"
    assert ran(output) == []
    refute output =~ ~r/^\d+ tests?, /m
  end

  @tag spec: "ontic.platform.test_helper_tripwire"
  test "flags loopback 7425 URLs, URIs, and IP/host pairs while allowing other hosts and ports" do
    assert [m1] = violations(env: [mcpd: [url: "http://127.0.0.1:7425"]])
    assert m1 =~ "http://127.0.0.1:7425"
    assert [_] = violations(env: [mcpd: %{"url" => "http://[::1]:7425/"}])
    assert [_] = violations(env: [mcpd: [base: URI.parse("http://127.0.0.1:7425/mcp")]])
    assert [_] = violations(env: [mcpd: [ip: {127, 0, 0, 1}, port: 7425]])
    assert [_] = violations(env: [mcpd: %{"host" => "LOCALHOST", "port" => 7425}])

    assert violations(
             env: [
               mcpd: [url: "http://127.0.0.1:17425"],
               other: [url: "http://10.0.0.5:7425", host: "localhost", port: 7426],
               plain: "port 7425 is mcpd's"
             ]
           ) == []
  end

  @tag spec: "ontic.platform.test_helper_tripwire"
  test "flags roots under real home and passes this run's config" do
    paths = Keyword.put(@tmp_paths, :state, "/Users/example/.local/state/ontic")
    messages = violations(roots: Ontic.Paths.roots(paths), real_home: "/Users/example")

    assert "Ontic.Paths state root /Users/example/.local/state/ontic sits under the real home /Users/example" in messages
    refute Enum.any?(messages, &(&1 =~ "/tmp/ontic-t"))

    real_home = TestTripwire.real_home()
    assert TestTripwire.real_home([{"HOME", "/tmp/ontic-home-77"}]) == real_home
    assert TestTripwire.violations() == []
  end
end
