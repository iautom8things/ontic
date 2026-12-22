defmodule Ontic.People.Account do
  @moduledoc "An external account observed in a source."
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [],
    system_only: [:system, :workspace, :external_id],
    topics: ["accounts"]

  @type t :: %__MODULE__{}

  schema "accounts" do
    field :system, Ecto.Enum, values: [:slack_user, :slack_bot, :jira_user, :github_user]
    field :workspace, :string
    field :external_id, :string
    field :is_bot, :boolean, default: false
    field :node_id, Ecto.UUID
    field :first_seen, :utc_datetime_usec
    field :last_seen, :utc_datetime_usec
    timestamps()
  end

  @doc "The system a raw Slack id identifies, or nil for a username."
  @spec slack_system(String.t()) :: :slack_user | :slack_bot | nil
  def slack_system(raw) do
    cond do
      Regex.match?(~r/\A[UW][A-Z0-9]{8,}\z/, raw) -> :slack_user
      Regex.match?(~r/\AB[A-Z0-9]{8,}\z/, raw) -> :slack_bot
      true -> nil
    end
  end
end
