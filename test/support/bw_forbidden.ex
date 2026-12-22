defmodule Ontic.Bw.Forbidden do
  @moduledoc """
  Default test-env implementation of `Ontic.Bw`.

  Raises loudly if a non-Beadwork test accidentally triggers a `bw` or `bw-url`
  CLI fork. Tests that exercise Beadwork configure an in-memory stub or
  `Ontic.Bw.CLI` (with `test/support/bin/bw` or under `:host`) via
  `Ontic.TestEnv.put(Ontic.Bw, ...)`.
  """
  @behaviour Ontic.Bw

  @impl Ontic.Bw
  def run(args) do
    raise """
    Unexpected Ontic.Bw.run/1 call in test: #{inspect(args)}
    Non-Beadwork tests must never fork the bw CLI. Configure a fake Ontic.Bw
    impl via Ontic.TestEnv.put(Ontic.Bw, impl: ...) or tag the test with :bw / :host.
    """
  end

  @impl Ontic.Bw
  def url(board, id) do
    raise """
    Unexpected Ontic.Bw.url/2 call in test for #{inspect(id)} on #{inspect(board)}
    Non-Beadwork tests must never fork bw-url. Configure a fake Ontic.Bw
    impl via Ontic.TestEnv.put(Ontic.Bw, impl: ...) or tag the test with :bw / :host.
    """
  end
end
