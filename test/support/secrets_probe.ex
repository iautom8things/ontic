defmodule Ontic.SecretsProbe do
  @moduledoc """
  Stands in for a secret-scan and answers with the calling test's own
  function, which can change a row or a file while the scan runs.
  `Ontic.SecretsProbe.use!/1` puts it in place for a test. Each scan sends
  the test `{:scanned, text, in_transaction?}`.
  """
  @behaviour Ontic.Secrets

  def use!(answer \\ fn _text -> :clean end) do
    Ontic.TestEnv.put(__MODULE__, {self(), answer})
    Ontic.TestEnv.put(Ontic.Secrets, impl: __MODULE__)
  end

  @impl Ontic.Secrets
  def screen(text, _opts) do
    {test, answer} = Ontic.Env.fetch!(__MODULE__)
    send(test, {:scanned, text, Ontic.Repo.in_transaction?()})
    answer.(text)
  end
end
