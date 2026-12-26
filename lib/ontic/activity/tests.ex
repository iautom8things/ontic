defmodule Ontic.Activity.Tests do
  @moduledoc """
  Whether a shell command ran tests, and what the runner's own summary
  says came of them (ontic.web.threads.req.turn_outcome).

  The exit status alone proves nothing: `mix test | tail` exits 0 when
  tests fail, and not every harness reports it. So only a summary line the
  runner printed gives a verdict, and a pass also needs a call that did
  not fail. Anything else is `:unread`.
  """

  @type verdict :: :passed | :failed | :unread

  # What may stand before the runner: a shell, a folder, variables, a wrapper.
  @before ~S"""
  (?:^|&&|\|\||;|\n)\s*
  (?:(?:/\S*/)?(?:ba|z)?sh\s+-l?c\s+['"]\s*(?:cd\s+\S+\s*&&\s*)?)?
  (?:[A-Za-z_]\w*=\S*\s+|(?:sudo|env|time|npx|bunx|uv\ run|poetry\ run|bundle\ exec|timeout\ \S+)\s+)*
  (?:\S*/)?
  """

  @runner ~S"""
  (?:mix\ test|(?:python3?\ -m\ )?pytest|cargo\ (?:test|nextest)|go\ test|rspec|phpunit|vitest|jest
  |playwright\ test|(?:rails|rake|make|swift|dotnet|gradle|gradlew|mvn|deno|bun)\ test
  |(?:npm|pnpm|yarn)\ (?:run\ )?test)(?=[\s:'"]|$)
  """

  @command Regex.compile!(@before <> @runner, "x")

  # A runner's summary: "24 tests, 3 failures", "=== 1 failed, 4 passed in 2s",
  # "test result: ok. 5 passed; 0 failed", "Tests:  1 failed, 4 passed".
  @summary ~r/^[=\s]*(?:Tests:?\s+|Result:\s+|test result: \w+\.\s+)?\d+ (?:tests?|doctests?|propert(?:y|ies)|examples?|runs?|passed|failed|skipped|errors?)(?=[,;]| in | \(| \||\s*$)/
  @failing ~r/\b[1-9]\d* (?:failures?|failed|errors?)\b/
  @ran ~r/\b[1-9]\d* (?:tests?|doctests?|propert(?:y|ies)|examples?|runs?|passed)\b/
  @go_ok ~r/^ok\s+\S+\s/
  @go_fail ~r/^FAIL\b/
  @color ~r/\e\[[\d;]*m/

  @doc "Whether `command` runs a test runner Ontic knows."
  @spec command?(String.t()) :: boolean()
  def command?(command), do: Regex.match?(@command, command)

  @doc "What the summary lines in a test command's `output` say, given how the call ended."
  @spec verdict(String.t(), atom()) :: verdict()
  def verdict(output, status) do
    lines = @color |> Regex.replace(output, "") |> String.split(["\r\n", "\n"])
    summaries = Enum.filter(lines, &(&1 =~ @summary))

    cond do
      Enum.any?(summaries, &(&1 =~ @failing)) or Enum.any?(lines, &(&1 =~ @go_fail)) -> :failed
      status != :completed -> :unread
      Enum.any?(summaries, &(&1 =~ @ran)) or Enum.any?(lines, &(&1 =~ @go_ok)) -> :passed
      true -> :unread
    end
  end
end
