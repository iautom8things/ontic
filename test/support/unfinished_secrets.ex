defmodule Ontic.UnfinishedSecrets do
  @moduledoc """
  Stands in for a secret-scan cut short twice: every screen answers
  unfinished, as `Ontic.Secrets.CLI` does after a second timeout or kill.
  `Ontic.ToolsHelpers.unfinished_secrets/0` puts it in place for a test.
  """
  @behaviour Ontic.Secrets

  @impl Ontic.Secrets
  def screen(_text, _opts),
    do: {:error, {:unfinished, "secret-scan did not answer within 5000 ms"}}
end
