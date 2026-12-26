defmodule Ontic.Lint.TiersTest do
  # Core tier-tag and zero-test-guard checks over test/lint/probes.
  use ExUnit.Case, async: true

  @moduletag :lint

  import Ontic.Tiers

  @tiers_probe probe("tiers")
  @mistagged probe("mistagged")

  describe "tier tags" do
    @tag spec: "ontic.platform.tier_tags"
    test "mix precommit's test step runs only untagged tests" do
      precommit = Mix.Project.config()[:aliases][:precommit]
      assert "test" in precommit
      refute Enum.any?(precommit, &String.contains?(&1, ["--include", "--only"]))

      {output, 0} = mix_test([@tiers_probe])
      assert ran(output) == ["untagged"]
    end
  end

  describe "toolchain" do
    @tag spec: "ontic.platform.make_redirects_home"
    test "make works out MIX_HOME once per run, however many recipes it runs" do
      dir = Ontic.TestTmp.dir!("mix-home")
      calls = Path.join(dir, "elixir.calls")
      elixir = Path.join(dir, "elixir")
      File.write!(elixir, "#!/bin/sh\necho call >>'#{calls}'\nprintf '#{dir}/mix'\n")
      File.chmod!(elixir, 0o755)

      {output, 0} =
        System.cmd(
          "make",
          ["--no-print-directory", "help", "scan-fixtures", "FIXTURES=#{dir}/none"],
          env: [{"PATH", dir <> ":" <> System.get_env("PATH")}, {"MIX_HOME", nil}],
          stderr_to_stdout: true
        )

      assert output =~ "nothing to scan"
      assert File.read!(calls) == "call\n"
    end

    @tag spec: "ontic.platform.make_redirects_home"
    test "the tmp HOME holds a copy of the user's .tool-versions, never a link to it" do
      home = Ontic.TestTmp.dir!("tool-versions")
      pins = Path.join(home, "pins")
      runner = Path.join(home, "runner")
      File.write!(pins, "python 9.9.9\n")
      File.ln_s!(pins, Path.join(home, ".tool-versions"))

      File.write!(runner, """
      set -eu
      cat "$HOME/.tool-versions"
      echo changed >"$HOME/.tool-versions"
      echo "1 test, 0 failures"
      """)

      {output, status} =
        System.cmd(
          "make",
          ["--no-print-directory", "host-tests", "TEST_RUNNER=bash '#{runner}'"],
          env: [{"HOME", home}, {"MIX_HOME", Path.join(home, "mix")}],
          stderr_to_stdout: true
        )

      assert status == 0, output
      assert output =~ "python 9.9.9"
      assert File.read!(pins) == "python 9.9.9\n"
    end
  end

  describe "gate load" do
    @tag spec: "ontic.platform.test_hygiene_lint"
    test "the partitioned suite fits its load to the cores unless told otherwise" do
      dir = Ontic.TestTmp.dir!("gate-load")
      calls = Path.join(dir, "mix.calls")
      mix = Path.join(dir, "mix")

      File.write!(mix, """
      #!/bin/sh
      [ "$1" != test.run ] || echo "$MIX_TEST_PARTITION: $*" >>'#{calls}'
      echo "1 test, 0 failures"
      """)

      File.chmod!(mix, 0o755)

      cores = fn count ->
        File.write!(Path.join(dir, "getconf"), "#!/bin/sh\necho #{count}\n")
        File.chmod!(Path.join(dir, "getconf"), 0o755)
      end

      unset =
        for var <- ~w(PARTITIONS MAX_CASES TEST_ARGS ONTIC_LANE ONTIC_GATE_NOTES MAKEFLAGS),
            do: {var, nil}

      base = Map.new([{"PATH", dir <> ":" <> System.get_env("PATH")}, {"MIX_HOME", dir} | unset])

      suite = fn vars, env ->
        File.rm(calls)

        {output, status} =
          System.cmd("make", ["--no-print-directory", "test-partitioned" | vars],
            env: Map.merge(base, env),
            stderr_to_stdout: true
          )

        assert status == 0, output
        calls |> File.read!() |> String.split("\n", trim: true) |> Enum.sort()
      end

      cores.(10)
      args = "test.run --partitions 2 --no-compile --no-deps-check --max-cases 5"
      assert suite.([], %{}) == ["1: #{args}", "2: #{args}"]

      cores.(16)
      args = "test.run --partitions 8 --no-compile --no-deps-check --max-cases 2"
      assert suite.([], %{}) == for(part <- 1..8, do: "#{part}: #{args}")

      args = "test.run --partitions 1 --no-compile --no-deps-check --max-cases 3"
      assert suite.(["PARTITIONS=1", "MAX_CASES=3"], %{}) == ["1: #{args}"]
      # bin/ontic-ship hands both to make through the environment.
      assert suite.([], %{"PARTITIONS" => "1", "MAX_CASES" => "3"}) == ["1: #{args}"]
    end
  end

  describe "zero tests" do
    @tag spec: "ontic.platform.zero_tests_fail"
    test "gates-host fails when zero matching tests run and ignores bare failure lines" do
      {output, status} = make("host-tests", TEST_ARGS: @mistagged)
      assert status != 0, output
      assert output =~ "gates-host: zero gates-host tests ran, failing"
      assert ran(output) == []

      dir = Ontic.TestTmp.dir!("bare-failures")
      mix = Path.join(dir, "mix")
      File.write!(mix, "#!/bin/sh\nprintf '1 test, 0 failures\\n\\n2 failures\\n'\n")
      File.chmod!(mix, 0o755)

      {stub_output, stub_status} =
        System.cmd("make", ["--no-print-directory", "host-tests"],
          env: [{"PATH", dir <> ":" <> System.get_env("PATH")}],
          stderr_to_stdout: true
        )

      assert stub_status == 0, stub_output
      refute stub_output =~ "zero gates-host tests ran"
    end
  end
end
