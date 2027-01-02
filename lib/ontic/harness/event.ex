defmodule Ontic.Harness.Event do
  @moduledoc """
  The one event shape every harness module emits (03 section 5.1). Events
  from an assistant message carry the harness's own message id where the
  harness gives one, so a page that reattaches shows each message once.

  Events broadcast on `session:<id>` carry a per-session `seq` and an `at`
  (`t:stamped/0`). Background commands, monitors,
  timers and loops of the program arrive as `job_started`, `job_updated` and
  `job_done`; `shows` says which of them a job is.

  What a harness reports about itself rides two events the session
  publishes rather than stamps (ontic.runtime.session.req.live_catalogs):
  `commands`, its command and skill catalog as the wire gave it, and
  `mcp_status`, every MCP server it runs with a status, a tool count where
  it gives one and its error.

  Work a harness runs beside the turn, a subagent or a workflow that can
  outlive it, arrives as `work_started`, `work_updated` and `work_done`,
  keyed by the harness's own id for it (Claude's task id, Codex's child
  thread id), with the model and effort it runs on where the harness names
  them. An approval request that work raises carries that id as
  `work_id`.

  `compacted` marks where the harness compacted the context, keyed by its
  own id for the compaction, with what caused it and the tokens before and
  after it when the harness says.

  `fill` is apart from `usage`: usage adds up over a turn, and a newer fill takes the place of
  the one before. A subagent's requests give none.
  """

  @type stop ::
          :end_turn
          | :cancelled
          | :hung
          | :max_tokens
          | :max_turn_requests
          | :refusal
          | :turn_error
          | :context_exhausted
  @type failure :: :quota | :login_expired | :crashed | :hung | :host_restarted | :error
  @type server_status :: :connected | :pending | :needs_auth | :failed | :disabled | :configured
  @type server :: %{
          required(:name) => String.t(),
          required(:status) => server_status(),
          optional(:tools) => non_neg_integer() | nil,
          optional(:error) => String.t() | nil,
          optional(:foreign?) => boolean()
        }

  @type t ::
          {:session_started,
           %{
             required(:harness_session_id) => String.t(),
             optional(:model) => String.t(),
             optional(:version) => String.t(),
             optional(:store) => String.t(),
             optional(:plan_tool) => boolean() | nil,
             optional(:mcp) => map()
           }}
          | {:turn_started, %{optional(:turn) => pos_integer(), by: :owner | :agent | :system}}
          | {:text_delta, %{message_id: String.t(), text: String.t()}}
          | {:message_done, %{message_id: String.t(), role: :assistant | :user}}
          # In place of message_done: the harness stopped this reply and tries again.
          | {:message_dropped, %{message_id: String.t()}}
          # Messages the model made up after its reply's text: never a word of the reply.
          | {:made_up_delta, %{message_id: String.t(), text: String.t()}}
          | {:thinking_delta, %{message_id: String.t() | nil, text: String.t()}}
          | {:thinking, %{message_id: String.t(), on: boolean()}}
          | {:tool_started,
             %{
               required(:call_id) => String.t(),
               required(:name) => String.t(),
               required(:kind) => atom(),
               required(:summary) => String.t(),
               optional(:path) => String.t(),
               optional(:action) => String.t()
             }}
          | {:tool_updated,
             %{
               required(:call_id) => String.t(),
               required(:status) => :running | :completed | :failed,
               required(:summary) => String.t(),
               optional(:output) => String.t(),
               optional(:truncated?) => boolean()
             }}
          | {:approval_requested,
             %{
               required(:request_id) => term(),
               required(:call_id) => String.t(),
               required(:tool) => String.t(),
               required(:input_summary) => String.t(),
               optional(:work_id) => String.t(),
               optional(:kind) => :question,
               optional(:questions) => [map()]
             }}
          | {:approval_resolved, %{request_id: term(), decision: :allow | :deny, by: atom()}}
          | {:usage,
             %{
               optional(:model) => String.t() | nil,
               optional(:models) => [String.t()],
               optional(:model_confirmed) => boolean(),
               optional(:binary_version) => String.t() | nil,
               optional(:service_tier) => String.t() | nil,
               # The same numbers told apart by model, tier and prompt length, subagents included.
               optional(:parts) => [map()],
               optional(atom()) => number() | nil
             }}
          # How full the context window is after the last request of the main conversation. A key
          # left out stands as it was (`Ontic.Sessions.Fill`).
          | {:fill,
             %{
               optional(:used) => pos_integer() | nil,
               optional(:window) => pos_integer(),
               optional(:input) => non_neg_integer() | nil,
               optional(:cached) => non_neg_integer() | nil,
               optional(:output) => non_neg_integer() | nil,
               optional(:auto_compact_at) => pos_integer() | nil
             }}
          | {:steer_result, %{message_id: String.t(), accepted: boolean()}}
          | {:next_step, %{open: boolean()}}
          | {:turn_done,
             %{
               optional(:turn) => pos_integer(),
               optional(:prompt_sent?) => boolean(),
               stop: stop()
             }}
          | {:turn_failed,
             %{
               optional(:turn) => pos_integer(),
               reason: failure(),
               reset_at: DateTime.t() | nil,
               detail: String.t()
             }}
          | {:session_ended, %{reason: atom()}}
          | {:notice, %{text: String.t()}}
          | {:foreign_servers, %{servers: [String.t()]}}
          # Only for the session: a call to one of the program's own servers ran and never asked.
          | {:unasked_call, %{call_id: String.t(), name: String.t()}}
          | {:commands, %{entries: [map()]}}
          # The whole step list of the running turn, from a program that sends it beside its calls.
          | {:plan, %{steps: [Ontic.Activity.plan_step()]}}
          | {:mcp_status, %{required(:servers) => [server()], optional(:error) => String.t()}}
          | {:work_started,
             %{
               required(:work_id) => String.t(),
               optional(:name) => String.t(),
               optional(:agent_type) => String.t(),
               optional(:call_id) => String.t(),
               optional(:background?) => boolean(),
               optional(:model) => String.t(),
               optional(:effort) => String.t(),
               optional(:workflow) => Ontic.Harness.Workflow.t()
             }}
          | {:work_updated,
             %{
               required(:work_id) => String.t(),
               optional(:model) => String.t(),
               optional(:effort) => String.t(),
               optional(:tokens) => non_neg_integer(),
               optional(:tool_uses) => non_neg_integer(),
               optional(:last_action) => String.t(),
               optional(:workflow) => Ontic.Harness.Workflow.t()
             }}
          | {:work_done,
             %{
               required(:work_id) => String.t(),
               required(:status) => :completed | :failed | :stopped,
               optional(:summary) => String.t(),
               optional(:tokens) => non_neg_integer(),
               optional(:tool_uses) => non_neg_integer(),
               optional(:duration_ms) => non_neg_integer(),
               optional(:workflow) => Ontic.Harness.Workflow.t()
             }}
          | {:compacted,
             %{
               required(:message_id) => String.t(),
               optional(:trigger) => :auto | :manual,
               optional(:pre_tokens) => non_neg_integer(),
               optional(:post_tokens) => non_neg_integer(),
               # When it was, where its harness tells it only later.
               optional(:at) => String.t(),
               # Whether the harness keeps a summary that opens by this id.
               optional(:summary?) => boolean(),
               # The conversation an id belongs to, where it can stand in another one too.
               optional(:conversation) => String.t(),
               # Its harness gave no id, so no later read knows this one.
               optional(:made_up_id?) => true
             }}
          | {:job_started,
             %{
               required(:job_id) => String.t(),
               required(:kind) => String.t(),
               optional(:name) => String.t(),
               optional(:shows) => :command | :monitor | :timer | :loop,
               optional(:call_id) => String.t(),
               optional(:command) => String.t(),
               optional(:cron) => String.t(),
               optional(:every) => String.t(),
               optional(:next_at) => DateTime.t()
             }}
          | {:job_output, %{job_id: String.t(), text: String.t()}}
          | {:job_updated, %{required(:job_id) => String.t(), optional(atom()) => term()}}
          | {:job_done,
             %{
               required(:job_id) => String.t(),
               optional(:status) => :completed | :failed | :stopped,
               optional(:summary) => String.t(),
               optional(:duration_ms) => non_neg_integer()
             }}

  @type stamped :: %{
          required(:seq) => pos_integer(),
          required(:at) => DateTime.t(),
          required(:event) => t(),
          optional(:session_id) => String.t(),
          optional(:turn_seq) => pos_integer()
        }

  @doc """
  The model keys of a `usage` event, from `used`, a turn's usage by model
  name as the program counted it, and `model`, the session's own. The main
  one is the session's own if it answered, else the one with the most output
  tokens. When the program counted none it is `model`, unconfirmed.
  """
  @spec answered_by(map() | nil, String.t() | nil) :: map()
  def answered_by(used, model) when is_map(used) and map_size(used) > 0 do
    main = if is_map_key(used, model), do: model, else: most_output(used)
    others = used |> Map.delete(main) |> Map.keys() |> Enum.sort()
    %{model: main, models: [main | others], model_confirmed: true}
  end

  def answered_by(_none, model), do: %{model: model, model_confirmed: false}

  defp most_output(used) do
    {model, _usage} = used |> Enum.sort() |> Enum.max_by(fn {_, u} -> u["outputTokens"] || 0 end)
    model
  end

  @doc "An event stamped with its seq and time."
  @spec stamp(t(), pos_integer(), DateTime.t()) :: stamped()
  def stamp(event, seq, at), do: %{seq: seq, at: at, event: event}
end
