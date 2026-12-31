defmodule Ontic.Lint.TestsLintTest do
  use ExUnit.Case, async: true

  @moduletag :lint

  import ExUnit.CaptureIO

  alias Mix.Tasks.Ontic.Lint.Tests

  defp run_lint(dir, extra \\ []) do
    capture_io(fn -> Tests.run(["--root", dir | extra]) end)
  end

  defp write_test!(dir, rel, body) do
    path = Path.join(dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
  end

  @tag spec: "ontic.platform.test_hygiene_lint"
  test "accepts tagged async tests, explained sync tests above the floor, and tier-tagged host tests" do
    dir = Ontic.TestTmp.dir!("tests-lint-ok")

    for i <- 1..3 do
      write_test!(dir, "test/ontic/ops/ok_#{i}_test.exs", """
      defmodule Ok#{i}Test do
        use ExUnit.Case, async: true
        @moduletag :ops
        test "passes", do: assert true
      end
      """)
    end

    write_test!(dir, "test/ontic/ops/sync_test.exs", """
    defmodule SyncTest do
      # async: false -- mutates OS HOME to read runtime.exs
      use ExUnit.Case, async: false
      @moduletag :ops
      test "passes", do: assert true
    end
    """)

    write_test!(dir, "test/host/real_host_test.exs", """
    defmodule RealHostTest do
      use ExUnit.Case, async: false
      @moduletag :host
      test "runs on host", do: assert true
    end
    """)

    output = run_lint(dir)
    assert output =~ "3/4 precommit async = 75.0%"
  end

  @tag spec: "ontic.platform.test_hygiene_lint"
  test "refuses missing subsystem tag, tier+subsystem collision, and unexplained async: false" do
    dir = Ontic.TestTmp.dir!("tests-lint-tags")

    write_test!(dir, "test/ontic/ops/untagged_test.exs", """
    defmodule UntaggedTest do
      use ExUnit.Case, async: false
      test "missing tag and reason", do: assert true
    end
    """)

    write_test!(dir, "test/host/bad_host_test.exs", """
    defmodule BadHostTest do
      use ExUnit.Case, async: false
      @moduletag :host
      @moduletag :ops
      test "host with subsystem", do: assert true
    end
    """)

    error = assert_raise Mix.Error, fn -> run_lint(dir) end
    assert error.message =~ "untagged_test.exs: missing subsystem @moduletag"

    assert error.message =~
             "untagged_test.exs: async: false file needs a `# async: false -- <reason>`"

    assert error.message =~ "bad_host_test.exs: tier-tagged file"
    assert error.message =~ "below the 75% floor"
  end

  @tag spec: "ontic.platform.test_hygiene_lint"
  test "refuses raw Application.put_env, sleep, global stop_sessions in async, and stray CLI forks" do
    dir = Ontic.TestTmp.dir!("tests-lint-hygiene")

    body =
      Enum.join(
        [
          "defmodule BadAsyncTest do",
          "  use ExUnit.Case, async: true",
          "  @moduletag :ops",
          "  test \"violates every hygiene rule\" do",
          "    " <> "Application." <> "put_env(:ontic, Ontic.Foo, bar: 1)",
          "    " <> "Ontic.TestEnv." <> "put(Ontic.Foo, bar: 1)",
          "    " <> "Ontic.DataCase.stop_sessions" <> "()",
          "    " <> "Process." <> "sleep(10)",
          "    _ = " <> "Ontic.Secrets." <> "CLI",
          "    _ = " <> "Ontic.Bw." <> "CLI",
          "  end",
          "end"
        ],
        "\n"
      )

    write_test!(dir, "test/ontic/ops/bad_async_test.exs", body)

    error = assert_raise Mix.Error, fn -> run_lint(dir) end
    assert error.message =~ "mutates global :ontic app env"
    assert error.message =~ "bad_async_test.exs:6: changes config for every test"
    assert error.message =~ "async: true test calls global"
    assert error.message =~ "calls sleep/1"
    assert error.message =~ "Secrets"
    assert error.message =~ "Bw"
  end
end
