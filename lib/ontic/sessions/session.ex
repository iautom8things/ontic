defmodule Ontic.Sessions.Session do
  @moduledoc """
  The record of one session: which agent and version ran, on which harness,
  model, profile and domain, for which project, and the pointer to the
  harness's own session store. Records only: C1's runtime writes them, and
  no column holds prompt, reply, thinking or tool text.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "sessions" do
    field :agent_id, Ecto.UUID
    field :agent_version_id, Ecto.UUID
    field :kind, Ecto.Enum, values: [:chat, :worker, :extractor, :eval, :helper, :side_chat]
    field :harness, Ecto.Enum, values: [:claude, :codex, :antigravity, :grok]
    field :title, :string
    field :model, :string
    # The effort level the session runs at, when its starter named one
    # (helpers.ask); nil runs at the harness's own default.
    field :effort, Ecto.Enum, values: [:low, :medium, :high, :xhigh, :max, :ultra, :persistent]
    field :service_tier, :string
    field :access_program, :string
    field :profile, :string
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :project_id, Ecto.UUID
    # The project thread the chat runs for (Ontic.Threads), nil for the
    # PM's canonical chat and every other kind.
    field :thread_id, Ecto.UUID
    field :ticket_ref, :string
    field :worktree, :string
    field :cwd, :string
    field :binary_version, :string
    # Whether Claude listed its plan tool at the start, nil where it was not asked for.
    field :plan_tool, :boolean
    field :harness_session_id, :string
    field :pointer, :map
    field :status, Ecto.Enum, values: [:starting, :running, :waiting, :idle, :ended]
    field :started_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec

    field :end_reason, Ontic.Compat.LegacyOwner,
      values: [
        :finished,
        :ended_by_owner,
        :idle,
        :crashed,
        :hung,
        :host_restarted,
        :quota,
        :login_expired,
        :harness_switched,
        :restarted,
        :handed_off,
        :error
      ]

    field :reset_at, :utc_datetime_usec
    field :usage, :map, default: %{}
    # How full the context window was at the last reply (`Ontic.Sessions.Fill`), nil before one.
    field :fill, :map
    # The newest 50 compactions of the conversation, newest first: `id`, `at`, `trigger`,
    # `pre_tokens`, `post_tokens` and `session_id`, never the summary. nil and [] both say that
    # no row is kept. Whether the transcript was read for older ones says the time below.
    field :compactions, {:array, :map}
    field :compactions_total, :integer
    field :compactions_backfilled_at, :utc_datetime_usec
    # A trial's answers for Ontic's tools (`Ontic.Evals.StandIns`), written for the
    # scenario. No real tool runs for a session that holds a map here.
    field :stand_ins, :map
    field :parent_session_id, Ecto.UUID
    # The session at the top of a line of helpers, for a helper that a helper asked.
    field :root_session_id, Ecto.UUID
    field :handoff_from_id, Ecto.UUID
    field :last_seq, :integer, default: 0
    field :last_visit_at, :utc_datetime_usec
    # the owner marked the thread unread (`Ontic.Sessions.mark_unread/3`); the
    # next visit clears it.
    field :unread_mark_at, :utc_datetime_usec
    # MCP servers the harness loaded that the definition does not mount.
    field :foreign_servers, {:array, :string}, default: []
    # The mode the floor or the owner moved the session to, nil while it runs as
    # its definition says: gate-answered after an MCP tool ran without a gate
    # check or they picked Run free, ask-first after they picked Ask me
    # (ontic.runtime.floor).
    field :mode, Ecto.Enum, values: [:run_free, :ask, :gate_answered]
    # A council member's seat (helpers.council, ontic.helpers): the council
    # it sits on, its screened topic and role labels, its seat 0..4 and how
    # its part ended. Nil on every other session.
    field :council_id, Ecto.UUID
    field :council_topic, :string
    field :council_role, :string
    field :council_position, :integer
    field :council_outcome, Ecto.Enum, values: [:running, :answered, :ended]
    field :council_answer_text, :string
    # Secret-screened last 2 KiB of harness stderr persisted when a session
    # ends on crash, error or hang so PMs and Diagnose see the real failure.
    field :stderr_tail, :string
    # Origin of the session: "ontic" for native sessions, "external" for
    # external CLI sessions attached zero-copy from disk.
    field :source, :string, default: "ontic"
    # When an external session first received its one-time :takeover
    # <ontic-context> priming block on native resume.
    field :context_primed_at, :utc_datetime_usec
    # Validated disk transcript path for externally attached sessions.
    field :external_path, :string
    timestamps()
  end

  @doc """
  The session whose thread shows helper `session` and its holds: the one that
  asked for it, or the top of the line when that is a helper itself.
  """
  @spec shown_in(map()) :: String.t() | nil
  def shown_in(session), do: session.root_session_id || session.parent_session_id

  @doc "Whether the session has ended."
  @spec ended?(t()) :: boolean()
  def ended?(%__MODULE__{status: status}), do: status == :ended

  @doc "Whether the session was attached from an external CLI transcript."
  @spec external?(t()) :: boolean()
  def external?(%__MODULE__{source: "external"}), do: true
  def external?(%__MODULE__{}), do: false

  @doc "Whether an external session still needs its one-time Ontic takeover context block."
  @spec needs_takeover_priming?(t()) :: boolean()
  def needs_takeover_priming?(%__MODULE__{source: "external", context_primed_at: nil}), do: true
  def needs_takeover_priming?(%__MODULE__{}), do: false

  @doc """
  Whether `next` resumed `previous` by id: it names `previous` as its
  parent and runs for the same agent, kind, ticket and project thread (nil
  for the canonical chat), so a thread never continues a sibling's
  conversation. A worker also names
  the session that started it, such as its PM's, as its parent
  (ontic.workers), and that is no resume. A helper always resumes in its own
  row, so a helper's parent is the agent that asked it, also when that is a
  helper too.
  """
  @spec resumed?(t(), t()) :: boolean()
  def resumed?(%__MODULE__{}, %__MODULE__{kind: :helper}), do: false

  def resumed?(%__MODULE__{} = previous, %__MODULE__{} = next) do
    next.parent_session_id == previous.id and next.agent_id == previous.agent_id and
      next.kind == previous.kind and next.ticket_ref == previous.ticket_ref and
      next.thread_id == previous.thread_id
  end
end
