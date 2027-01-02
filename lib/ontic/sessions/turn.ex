defmodule Ontic.Sessions.Turn do
  @moduledoc """
  The record of one turn: its seq, who started it (for an agent on another
  machine, that machine and the agent's name too), when it started and
  ended, why it stopped and the usage the harness reported, and, from
  `Ontic.Turns`, the fact refs its answer cited and whether it was served
  refs and cited none (uncited). No text of the conversation.

  `stop_detail` holds the words a turn that failed ended with, as the thread
  showed them, screened for secrets and then cut (`Ontic.Runtime.Records`).
  It is the thread's to show, under the rule its messages have: no list, count
  or log line reads it.

  `plan` holds the last step list the agent kept in the turn, each step as its `content`
  and `status`, as `Ontic.Activity.plan_steps/1` reads them. The program's own transcript
  cannot always give it back. It is under the same rules: screened, cut, and shown by
  the thread and the card of an idle worker alone. A step that was open when the turn ended stays open. It is nil on a turn
  that kept no list, on one from before it was kept and on one that a restart cut.

  `tools` holds counts per tool, by the tool's name: `calls` that ended, `failed`,
  `denied`, the `ms` they ran, how often one stopped for the owner (`asked`) and how long
  that took (`waited_ms`). It is nil on a turn from before it was kept and on one that a
  restart cut. Such a turn has usage only where Claude's transcript gave it back, and then
  without a cost.

  Beside its numbers, `usage` names what answered. A session's usage adds up
  the numbers alone, and turns from before these keys have none of them:

    * `model` is one name. When several answered it is the session's own
      model, or the one with the most output tokens where the program does
      not list that. When Codex moves a turn to another model it is the last.
      It is picked once, as the turn runs, so every read gives the same.
    * `models` lists every name, the main one too, and is there only when
      more than one answered.
    * `model_confirmed` is true when the program named the model itself, and
      false when it is only the one Ontic asked for.
    * `binary_version` is the program's version in that turn.
    * `service_tier` is the tier Codex said it ran at, such as `priority`, whoever
      picked it. A session's own `service_tier` is only what its thread picked.

    * `parts` is there where the program told its use apart by model: a list with the
      numbers of each `model`, `service_tier` and prompt length (`band`), subagents
      included. They add up to the turn's own numbers.

  `usage_counted` says how `Ontic.Usage.Entries` counted the turn: `live` as it ended or
  `filled` from an older one. It is nil on one that it has not counted yet.

  `ran` holds the `model`, `effort` and `access_program` a helper's turn ran on once the owner
  picked others for its next turns. It is nil where the session's row still says it.

  Some numbers are parts of another, and no total adds them: `thinking` of `output`,
  `cache_write_5m` and `cache_write_1h` of `cache_write`.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "turns" do
    field :session_id, Ecto.UUID
    field :sender_session_id, Ecto.UUID
    field :sender_instance, :string
    field :sender_name, :string
    field :watch_id, Ecto.UUID
    field :watch_run, :integer
    field :via, :string
    field :project_id, Ecto.UUID
    field :seq, :integer
    field :by, Ontic.Compat.LegacyOwner, values: [:owner, :agent, :system, :peer]
    field :started_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :stop_reason, Ontic.Compat.LegacyOwner, current: "ended_by_owner"
    field :stop_detail, :string
    field :plan, {:array, :map}
    field :usage, :map, default: %{}
    field :tools, :map
    field :usage_counted, :string
    field :ran, :map
    field :cited_refs, {:array, :string}, default: []
    field :uncited, :boolean, default: false
    timestamps()
  end

  # What an agent wrote to the thread. The rest that comes from a peer is Ontic's own note, such
  # as a watch, a pull request's news or a worker's end.
  @agent_vias ~w(messages.send messages.reply messages.passed_on workers.message thread.open
                 helpers.ask)

  @doc "The ways an agent's own message comes to a session."
  @spec agent_vias() :: [String.t()]
  def agent_vias, do: @agent_vias

  @doc "Whether what came `by` this writer `via` this way is an agent's own message."
  @spec agent?(atom(), String.t() | nil) :: boolean()
  def agent?(by, via), do: by == :peer and (is_nil(via) or via in @agent_vias)

  # The largest number the column holds. Postgres raises on a larger one.
  @last_seq 2_147_483_647

  @doc "The seq a link names, or `:error` for text that no turn can have."
  @spec parse_seq(String.t()) :: {:ok, pos_integer()} | :error
  def parse_seq(text) do
    case Integer.parse(text) do
      {seq, ""} when seq in 1..@last_seq//1 -> {:ok, seq}
      _other -> :error
    end
  end
end
