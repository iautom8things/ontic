defmodule Ontic.Activity.TestsTest do
  use ExUnit.Case, async: true

  alias Ontic.Activity
  alias Ontic.Activity.Tests

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.turn_outcome"

  test "a test command is one that runs a runner, not one that names it" do
    for command <- [
          "mix test",
          "cd /srv/app && MIX_ENV=test mix test test/a_test.exs:12 2>&1 | tail -5",
          "bash -lc 'cd app && cargo test'",
          "mix compile && mix test",
          "npx vitest run",
          "python -m pytest -q",
          "npm run test:unit",
          "bin/rails test",
          "go test ./..."
        ],
        do: assert(Tests.command?(command), command)

    for command <- [
          "git commit -m 'mix test passes'",
          "rg 'mix test' docs",
          "cat test/a_test.exs",
          "mix testament",
          "echo go test"
        ],
        do: refute(Tests.command?(command), command)
  end

  test "only the runner's own summary gives a verdict" do
    for output <- [
          "...\nFinished in 1.2 seconds\n24 tests, 0 failures",
          "3 doctests, 24 tests, 0 failures, 2 excluded",
          "\e[32m24 tests, 0 failures\e[0m",
          "==== 5 passed, 1 warning in 0.12s ====",
          "test result: ok. 5 passed; 0 failed; 0 ignored",
          "Tests:       4 passed, 4 total",
          "ok  \tgithub.com/a/b\t0.01s"
        ],
        do: assert(Tests.verdict(output, :completed) == :passed, output)

    # A pipe hides the exit status, so a completed call can hold a failure.
    for output <- [
          "24 tests, 3 failures",
          "1 test, 0 failures\n==> web\n9 tests, 1 failure",
          "=== 1 failed, 4 passed in 2s ===",
          "test result: FAILED. 4 passed; 1 failed",
          "2 passed, 1 error in 0.1s",
          "FAIL\tgithub.com/a/b\t0.01s"
        ],
        do: assert(Tests.verdict(output, :completed) == :failed, output)

    for {output, status} <- [
          {"", :completed},
          {"0 tests, 0 failures", :completed},
          {"** (CompileError) lib/a.ex", :failed},
          {"24 tests, 0 failures\nexit 1 from the next command", :failed},
          {"worker log: 3 failed jobs", :completed},
          {"Command running in background", :completed}
        ],
        do: assert(Tests.verdict(output, status) == :unread, output)
  end

  test "a shell call carries the verdict of its tests, and any other call none" do
    call = Activity.call("Bash", %{"command" => "mix test | tail -3"})
    assert %{tests: :failed} = Activity.result(call, %{}, "24 tests, 3 failures", :completed)

    other = Activity.call("Bash", %{"command" => "git status"})
    refute Map.has_key?(Activity.result(other, %{}, "24 tests, 0 failures", :completed), :tests)
  end
end
