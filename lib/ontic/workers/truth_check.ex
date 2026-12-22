defmodule Ontic.Workers.TruthCheck do
  @moduledoc "A worker patch receipt. Only the digest and decision references survive the call."
  use Ontic, :schema

  schema "truth_checks" do
    field :session_id, Ecto.UUID
    field :agent_id, Ecto.UUID
    field :worktree, :string
    field :base, :string
    field :tree, :string
    field :patch_digest, :string
    field :rule_version, :string
    field :refs, {:array, :string}
    field :mode, Ecto.Enum, values: [:warn, :enforce]
    field :hold_id, Ecto.UUID
    field :expires_at, :utc_datetime_usec
    field :published_at, :utc_datetime_usec
    timestamps()
  end

  def matches?(
        %__MODULE__{published_at: nil, expires_at: %DateTime{} = expiry} = check,
        attrs,
        now
      ) do
    DateTime.before?(now, expiry) and Map.take(check, Map.keys(attrs)) == attrs
  end

  def matches?(_, _, _), do: false
end
