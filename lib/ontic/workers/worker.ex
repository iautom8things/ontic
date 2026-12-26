defmodule Ontic.Workers.Worker do
  @moduledoc """
  One worker (ontic.workers.records_hold_no_text): its ticket ref, title,
  project, board and repo, the harness, model and profile the start
  asked for (nil takes the Worker template's), its status, when it joined
  the queue, who started it and from which session, its session ids, its
  worktree, the track's stage, the PR number, when it merged, who stopped
  it and when, the own-ticket cleanup times, what its worktree's setup said
  went wrong (`setup_log`), and the starter's mark (`icon_shape` and
  `icon_hue`, nil without a parent pick).

  Its `mode` says what it works from (ontic.workers.prompt_workers):
  `ticket`, a bw ticket on a configured board, or `prompt`, an ad-hoc brief
  on a repo, whose ref reads `adhoc-<slug>-<4hex>`, whose board is nil and
  whose `domain` holds the repo's when no project owns it. The brief waits
  in a file (`Ontic.Paths.worker_brief/1`), never in a column. An agent's
  start screens the title through `Ontic.Secrets`, so it is agent-writable.

  Its `permission` is the owner's pick on its Run free switch
  (`Ontic.Workers.set_permission/3`), which each of its sessions starts
  with; nil takes the Worker template's.

  Its `target` says where its code runs (ontic.workers.devbox_target):
  `local`, a git worktree on this Mac, or `devbox`, a lane on the shared
  devbox named `lane/1` of its ref. A devbox worker's `worktree` is an
  empty scratch folder (`Ontic.Paths.worker_scratch/1`) its harness runs in.

  `started_by_remote` and `stopped_by_remote` say which agent on another
  of the owner's machines started or stopped it through its peer key
  (ontic.workers.remote_callers): `peer`, `agent`, `session_id` and
  `domain`. That agent and session live on the other machine, so the
  local `started_by_*` and `stopped_by_agent_id` columns stay nil.

  `notify_starter` tells the starter when a turn leaves the worker idle,
  its session ends or a queued start fails
  (ontic.workers.notify_starter); it is false unless that start asked.

  Statuses: `queued` waits for a slot, `starting` holds a slot while its
  worktree and session come up, `started` has had a session (live or
  ended, as its session row says), `dequeued` left the queue on a stop,
  and `failed` could not start from the queue, with the command and exit
  status in `error`.

  No column holds a tool call's input, output or summary, or a message's
  text. The Last action line of a live worker comes from its session's
  in-memory state (`Ontic.Workers.Server`).
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:title],
    system_only: [
      :pm_instruction_id,
      :policy_peer,
      :ticket_ref,
      :ticket_id,
      :board,
      :repo,
      :harness,
      :model,
      :profile,
      :permission,
      :status,
      :worktree,
      :stage,
      :error,
      :setup_log,
      :icon_shape,
      :icon_hue,
      :mode,
      :domain,
      :target,
      :notify_starter,
      :started_by_remote,
      :stopped_by_remote
    ],
    topics: [:project, "workers"]

  @type t :: %__MODULE__{}

  @stages [:started, :working, :checks, :pr_open, :merged]

  schema "workers" do
    field :pm_instruction_id, Ecto.UUID
    field :policy_peer, :string
    field :ticket_ref, :string
    field :ticket_id, :string
    field :ticket_key_id, Ecto.UUID
    field :title, :string
    field :project_id, Ecto.UUID
    field :board, :string
    field :repo, :string
    field :harness, Ecto.Enum, values: [:claude, :codex, :antigravity, :grok]
    field :model, :string
    field :profile, :string
    field :permission, Ecto.Enum, values: [:run_free, :ask]
    field :status, Ecto.Enum, values: [:queued, :starting, :started, :dequeued, :failed]
    field :queued_at, :utc_datetime_usec
    field :started_by_agent_id, Ecto.UUID
    field :started_by_session_id, Ecto.UUID
    field :started_at, :utc_datetime_usec
    field :session_id, Ecto.UUID
    field :session_ids, {:array, Ecto.UUID}, default: []
    field :worktree, :string
    field :stage, Ecto.Enum, values: @stages
    field :pr_number, :integer
    field :merged_at, :utc_datetime_usec
    field :stopped_at, :utc_datetime_usec
    field :stopped_by_agent_id, Ecto.UUID
    field :worktree_removed_at, :utc_datetime_usec
    field :branch_deleted_at, :utc_datetime_usec
    field :error, :string
    field :setup_log, :string
    field :icon_shape, :string
    field :icon_hue, :string
    field :mode, Ecto.Enum, values: [:ticket, :prompt], default: :ticket
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :target, Ecto.Enum, values: [:local, :devbox], default: :local
    field :notify_starter, :boolean, default: false
    field :started_by_remote, :map
    field :stopped_by_remote, :map
    timestamps()
  end

  @doc "The track's five stops, in order."
  @spec stages() :: [atom()]
  def stages, do: @stages

  @doc "Whether stage `a` comes after stage `b` on the track (nil is before Started)."
  @spec after?(atom(), atom() | nil) :: boolean()
  def after?(_a, nil), do: true
  def after?(a, b), do: index(a) > index(b)

  @doc """
  The devbox lane of a worker's ref, its branch with each `/` made `-`,
  as the devbox command names it.
  """
  @spec lane(String.t()) :: String.t()
  def lane(ref) when is_binary(ref), do: String.replace(ref, "/", "-")

  defp index(stage), do: Enum.find_index(@stages, &(&1 == stage))
end
