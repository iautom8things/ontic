defmodule Ontic.JobModel do
  @moduledoc """
  The owner's model for one kind of job in one domain (ontic.house.req.pick): the harness, the
  model and the profile it runs on. Without a row, or with one that names nothing, the job runs
  on Automatic. Each row is audited, and the ledger never lets one go, so Automatic empties it.

  `from_before` marks a pick that the owner made while there was one for both domains. The
  settings say what became of it until they change something.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [:job, :domain, :harness, :model, :profile, :effort, :off, :from_before],
    topics: ["house"]

  @type t :: %__MODULE__{}

  schema "job_models" do
    field :job, Ecto.Enum, values: [:small, :start, :ask, :pictures]
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :harness, Ecto.Enum, values: [:claude, :codex, :antigravity, :grok]
    field :model, :string
    field :profile, :string
    # Only what starts a session takes one; nil runs at the program's default.
    field :effort, Ecto.Enum, values: [:low, :medium, :high, :xhigh, :max, :ultra, :persistent]
    # Only pictures can be off.
    field :off, :boolean, default: false
    field :from_before, :boolean, default: false
    timestamps()
  end
end
