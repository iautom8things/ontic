defmodule Ontic.Sources.List do
  @moduledoc """
  The source list a project's PM proposes for the backfill and the owner
  approves (ontic.backfill.source_list_approved_by_owner). Each source is
  `%{"kind" => slack | jira | bw | artifacts, "name" => ..., "reason" => ...}`,
  plus `"id"` for a Slack channel's id. A list is proposed until the owner
  approves it, or replaced when the PM proposes a newer one first.
  `item_id` is its handover_step pending item.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:sources],
    system_only: [:status],
    topics: [:project]

  @type t :: %__MODULE__{}

  schema "source_lists" do
    field :project_id, Ecto.UUID
    field :status, Ecto.Enum, values: [:proposed, :approved, :replaced], default: :proposed
    field :sources, {:array, :map}, default: []
    field :item_id, Ecto.UUID
    field :approved_at, :utc_datetime_usec
    timestamps()
  end

  @doc "How the Proposed sources item lists one source: its kind, name and reason."
  @spec line(map()) :: String.t()
  def line(%{"kind" => kind, "name" => name, "reason" => reason}),
    do: "#{label(kind)} #{name} (#{reason})"

  defp label("slack"), do: "Slack"
  defp label("jira"), do: "Jira filter"
  defp label("bw"), do: "bw board"
  defp label("artifacts"), do: "files at"
end
