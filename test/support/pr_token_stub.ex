defmodule Ontic.PrTokenStub do
  @moduledoc """
  The PR watcher's token source in test: a fixed token for any account,
  or `{:error, :no_token}` for an account named "no-token". It runs no
  command, so no test reaches gh.
  """
  @behaviour Ontic.PrWatcher.Token

  @impl Ontic.PrWatcher.Token
  def fetch("no-token"), do: {:error, :no_token}
  def fetch(account), do: {:ok, "test-token-" <> account}
end
