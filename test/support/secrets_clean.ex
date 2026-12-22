defmodule Ontic.Secrets.Clean do
  @moduledoc """
  Default test-env implementation of `Ontic.Secrets`.

  Returns `:clean` in memory with zero OS forks. Tests that exercise the real
  `secret-scan` CLI or failure branches opt into `Ontic.Secrets.CLI` or a fake
  module via `Ontic.TestEnv.put(Ontic.Secrets, ...)`.
  """
  @behaviour Ontic.Secrets

  @impl Ontic.Secrets
  def screen(_text, _opts), do: :clean
end
