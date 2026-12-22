defmodule Ontic.FoundSecrets do
  @moduledoc """
  Stands in for a secret-scan that finds a token: any text holding
  `ghp_` answers one finding over it, the rest answers clean.
  `Ontic.ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)` puts it in
  place for a test.
  """
  @behaviour Ontic.Secrets

  @impl Ontic.Secrets
  def screen(text, _opts) do
    case :binary.match(text, "ghp_") do
      {start, _} -> {:found, [%{kind: "github-token", start: start, length: 4}]}
      :nomatch -> :clean
    end
  end
end
