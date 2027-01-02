defmodule Ontic.Runtime.Session.Core do
  @moduledoc """
  The session logic as a pure reducer: `handle/2` maps a state and one
  input to a new state and a list of effects (ontic.decision.one_launch_path).
  It reads no clock and touches no process, file or database. The time
  arrives in the input, and timer arming, harness writes, record writes and
  broadcasts leave as effects that `Ontic.Runtime.Session` carries out. So
  equal arguments give equal results, and every rule here is a table or a
  property test.

  The core owns:

    * the status: `:starting` from launch to the first turn, `:running`
      while a turn runs, `:waiting` while it waits on an approval request,
      `:idle` between turns and `:ended` after the end. Each change emits
      one `{:record, {:status, status, attrs}}`. Ended is final.
    * exactly one end reason per session, with `ended_at` and, for a quota,
      `reset_at`. No input after the end changes them or emits a record.
    * seq stamps: every harness event gets the next `seq` and the input's
      time before it is broadcast, continuing from `last_seq` after a resume.
      Before it broadcasts a seq past the last one saved, it saves the next
      block of seqs as the row's `last_seq` (`{:record, {:last_seq, n}}`),
      so a resume after any stop, SIGKILL included, starts past every seq a
      page saw. A resume can skip seqs; it never repeats one.
    * the row before the broadcast: what the harness reports about its
      session (`session_started`'s pointer and version, `foreign_servers`)
      is recorded before its event is broadcast, so a reader that acts on
      the event finds it on the row.
    * the ring: the stamped events of the running turn, empty between turns.
    * approval bookkeeping and the queue of waiting messages. A request
      still open when its turn ends, or one the harness withdraws, leaves as
      `{:withdraw_asks, request_ids}`, so its ask hold never waits for an
      answer nothing would receive. A request from work outside the turn
      (`work_id`) is the exception: it stays open past the turn's end and
      is withdrawn when its work ends. A message that arrives during a turn
      waits and starts the next turn when this one ends; a message id seen
      before is dropped. Stop cancels the turn and leaves the session idle;
      Send now does the same and puts that message first.
    * the floor's mode (ontic.runtime.floor): a session runs as its
      definition says (`:run_free` or `:ask`) until the owner picks another
      permission. Each change tells the harness (`{:permission_mode, mode}`),
      records the mode, broadcasts it and says why on the page.
    * the first prompt's wait for the harness's MCP report
      (ontic.runtime.session.req.mcp_before_first_turn). A harness that
      reports its MCP servers in its handshake (`:mcp_wait_ms`, Claude's
      3,000) holds the first prompt until its `mcp_status` arrives or the
      wait runs out, whichever comes first.
    * what the harness reports about itself
      (ontic.runtime.session.req.live_catalogs): `commands` and
      `mcp_status` events are neither stamped nor kept in the ring. They
      leave as `{:publish, ...}` effects, the status with the input's
      time, for the session to publish.
    * leading commands (ontic.runtime.session.req.command_turns). A prompt
      whose text starts with a command or skill (`Ontic.Commands.route/3`)
      goes out as typed, with no context block, from the owner, a peer or
      Ontic alike, and the block waits for the first prompt that is not a
      command. One of Ontic's own commands expands into a plain prompt,
      which takes the block. Either way the turn records the command's
      name (`command_name`) and leaves it in a `{:publish, {:command,
      %{turn, name}}}` effect, which the session keeps for its life.
      Ontic refuses one command only: a `/btw` side question
      (ontic.runtime.session.req.side_chat) starts no turn, whoever sent
      it; the message is marked delivered and the page reads why.
    * the owner's permission pick (`{:command, {:permission, permission}}`,
      ontic.runtime.floor.live_permission). Ask me drops the session to
      `:ask`. Run free takes an ask-first session to `:gate_answered`, never to
      `:run_free`, so a session the floor narrowed never runs unchecked;
      the requests still waiting leave as `{:answer_asks, request_ids}`
      for the gate to answer, and its answers come back as
      `{:command, {:gate_answers, answers}}`. Either pick reads one line on
      the page.
    * tool events as words (ontic.runtime.session.req.derived_tool_events):
      before it stamps a `tool_started` or `tool_updated`, `Ontic.Activity`
      turns the raw input and output the harness handed over into the
      call's words (`call`) and its result's words (`result`), and the
      raw payloads leave the event. So the ring, every broadcast and the
      turn checks carry labels, hints, error lines, refs and times, never
      tool output. A started event keeps a shell call's command or a file
      call's path as its `summary`, else the call's target, and an updated one
      the first URL its output names, for the turn checks and the worker
      track. The harness's own summary of any other input, and of the
      output, never rides an event.
    * the call cache: the raw input and output (64 KB each at most) of the
      last 50 calls, across turns, for `call_detail/2`, with `truncated?`
      when the core or the harness cut the output. It lives as long as the
      session.
    * work outside the turn (ontic.runtime.session.req.work_outside_turn).
      A subagent or workflow the harness reports (`work_started` to
      `work_done`) is live until it ends, and events keep flowing after the
      turn that started it ends. A `turn_started` with no turn running is a
      turn the agent started on its own and runs like any other. A request
      open between turns leaves the session waiting rather than idle. A
      helper the session asked for (`helpers.ask`) opens a work item the
      same way, through `{:command, {:work, event}}` from `Ontic.Helpers`,
      so the idle reap waits for its answer; it adds no row to the page.
      A subagent's item keeps its name, type, call, start, model and effort
      and the latest model, tokens, tool count and last action
      `work_updated` brings; its
      `work_done` moves it, with its status, summary and usage, to the
      newest 20 finished subagents. `live_subagents/1` and
      `finished_subagents/1` read them, helpers left out. A workflow's item
      also keeps its phases and agents (`Ontic.Harness.Workflow`).
    * the program's own background commands, monitors, timers and loops
      (`job_started` to `job_done`), stamped like any other event.
      `live_jobs/1` and `finished_jobs/1` read them. A timer that was due when
      the agent starts a turn by itself is the one that rang
      (`Ontic.Runtime.Session.Schedule`).
    * the pace of the turn's text (ontic.runtime.session.req.paced_text).
      While a turn runs, `Ontic.Runtime.Session.Pace` holds each message's
      deltas and stamps finished blocks and sentences, so the ring,
      every broadcast and every page carry the same chunks: the first as
      soon as the message has one, the next no sooner than `pace_ms` (700)
      after it. Text held `pace_hold_ms` (2,000) with no such end goes out to
      its last line, clause or word. Code and table rows grow by lines,
      `pace_line_ms` (60) apart, once a fence held text for
      `pace_line_hold_ms` (250). A message that gets no new text for
      `pace_idle_ms` (1,500) lets out all it holds. Its
      `{:pace, message_id}` timer looks at the clock when no delta does. An event
      that adds a row lets out every message's held text first,
      `message_done` its own, and every end of a turn or the session does
      too before the turn checks read the ring. With no turn running, or
      `pace: false`, each delta goes out as it came.
    * timers as effects. Idle (1 hour) is armed at the start, at each
      turn end and when the last live work or job ends between turns.
      A turn start disarms it. A firing while work, approvals, jobs or
      crons are live re-arms the hour. Live children or leftover processes
      re-arm it for 5 minutes. Hang (20 minutes, 60 while a tool call is
      open or work is live) is re-armed by each turn event except job
      updates and paused while the turn waits on the owner. A firing whose
      look at the processes found a command the turn started that still runs
      re-arms it for 5 minutes, up to 2 hours without an event. Any other
      cancels the turn: a chat or worker turn the harness ends within the
      cancel wait (30 seconds) stops as hung and the session stays live, and one it
      does not end ends the session as hung. An extractor, eval or helper
      session ends as hung at once. The prompt after a turn that stopped as
      hung tells the agent who stopped it. Each arming carries a token, so a
      firing from an earlier arming does nothing.

  Runtime passes the workspace idle and hang times at launch. Overrides
  come from `config :ontic, Ontic.Runtime.Session` (`:idle_ms`,
  `:idle_recheck_ms`, `:hang_ms`, `:tool_hang_ms`, `:work_look_ms`, `:work_hang_ms`, `:cancel_wait_ms`, `:pace`,
  `:pace_ms`, `:pace_idle_ms`, `:pace_hold_ms`, `:pace_line_ms`, `:pace_line_hold_ms`), with the defaults above, and can
  be set per session.
  """

  import Ontic.Runtime.Inbox.Row, only: [scheduled_wake?: 1]

  alias Ontic.Activity
  alias Ontic.Harness.{Event, Workflow}
  alias Ontic.Runtime.Notices
  alias Ontic.Runtime.Session.{Pace, Schedule}
  alias Ontic.Sessions.Fill

  # Wakes an agent may read and leave without a word.
  # What every harness's words for a turn that failed hold.
  @failed_words "ended the turn with an error"
  @silent_wakes ~w(watches pr.watch command.routine workers.notify swarm events terminal.run)

  @defaults %{
    idle_ms: 60 * 60_000,
    idle_recheck_ms: 5 * 60_000,
    hang_ms: 20 * 60_000,
    tool_hang_ms: 60 * 60_000,
    work_hang_ms: 120 * 60_000,
    work_look_ms: 5 * 60_000,
    cancel_wait_ms: 30_000,
    steer_wait_ms: 10_000,
    pace: true,
    # Prose goes by sentences. Lower ones brought it a few words at a time, which is
    # hard to read (ontic.runtime.session.req.paced_text).
    pace_ms: 700,
    pace_idle_ms: 1_500,
    pace_hold_ms: 2_000,
    pace_line_ms: 60,
    pace_line_hold_ms: 250
  }

  # Events that add a row on the page: held text goes out before them.
  @barriers [
    :tool_started,
    :approval_requested,
    :work_started,
    :notice,
    :turn_started,
    :turn_done,
    :turn_failed,
    :session_ended
  ]

  @seq_block 100
  @calls 50
  @finished_work 20
  @seen_limit 256
  @payload_cap 64 * 1024
  @thought_budget {65_536, 2_048}
  @thought_truncated "\n[thinking truncated]"

  # The queue, the context block, the ring and the call cache hold prompt,
  # reply and tool text, so inspect (a crash report's arguments included)
  # shows only these fields.
  @derive {Inspect, only: [:id, :kind, :status, :end_reason, :seq, :turn_seq]}
  defstruct id: nil,
            kind: :chat,
            status: :starting,
            end_reason: nil,
            ended_at: nil,
            reset_at: nil,
            seq: 0,
            seq_mark: 0,
            turn_seq: 0,
            turn: nil,
            ring: [],
            approvals: %{},
            queue: [],
            paused?: false,
            steers: nil,
            steering: %{},
            seen: MapSet.new(),
            seen_order: :queue.new(),
            context: nil,
            fill: nil,
            native?: false,
            mode: nil,
            mcp_wait: nil,
            mcp_wait_ms: nil,
            handshake_wait: nil,
            handshake_wait_ms: nil,
            calls: %{},
            call_order: [],
            work: %{},
            finished_work: [],
            jobs: %{},
            schedules: %{},
            finished_jobs: [],
            crons: %{recurring: 0, once: 0},
            timers: %{},
            next_token: 0,
            end_after_turn: nil,
            pick: nil,
            reload?: false,
            idle_rechecks: 0,
            pace: %Pace{},
            limits: @defaults

  @type status :: :starting | :running | :waiting | :idle | :ended
  @type timer ::
          :idle
          | :hang
          | :cancel_wait
          | :mcp_wait
          | :handshake_wait
          | :steer_wait
          | {:pace, String.t()}
  @type message :: %{
          optional(:sender_session_id) => String.t() | nil,
          optional(:sender_instance) => String.t() | nil,
          optional(:sender_name) => String.t() | nil,
          optional(:watch_domain) => :personal | :work | nil,
          optional(:via) => String.t() | nil,
          optional(:attachments) => [map()],
          optional(:pr_events) => [String.t()] | nil,
          optional(:together) => [message()],
          id: String.t(),
          message_id: String.t(),
          by: :owner | :agent | :system | :peer,
          text: String.t()
        }
  @type command ::
          :stop
          | {:stop, Event.stop()}
          | {:send_now, String.t()}
          | {:approval, term(), :allow | :deny}
          | {:approval, term(), :allow | :deny | {:answers, map()}, String.t() | nil}
          | {:permission_mode, :ask | :gate_answered}
          | {:permission, :run_free | :ask}
          | {:gate_answers, [{term(), :allow | :deny, String.t() | nil}]}
          | {:work, {:work_started | :work_done, map()}}
          | :end
          | :close
          | :restart
          | :switch_harness
          | :switch_after_turn
          | :keep_harness
          | {:runs, map(), boolean()}
          | {:own_servers, {boolean(), boolean()}}
          | :ensure_idle
          | {:end, atom()}
          | :end_unused
  @type input ::
          {:started, DateTime.t()}
          | {:patch_access, message(), boolean(), DateTime.t()}
          | {:inbox_access, message(), boolean(), DateTime.t()}
          | {:notices_access, [message()], [message()], DateTime.t()}
          | {:message, message(), DateTime.t()}
          | {:event, Event.t(), DateTime.t()}
          | {:steer_result, String.t(), boolean(), DateTime.t()}
          | {:next_step, boolean(), DateTime.t()}
          | {:command, command(), DateTime.t()}
          | {:exit, %{status: integer(), reason: Event.failure()}, DateTime.t()}
          | {:timer, timer(), pos_integer(), DateTime.t()}
          | {:timer, :idle, pos_integer(), DateTime.t(), boolean()}
          | {:timer, :hang, pos_integer(), DateTime.t(), {:ok, [String.t()]} | :error}
          | {:line_over_cap, DateTime.t()}
          | {:line_over_cap, pos_integer() | nil, DateTime.t()}
  @type record ::
          {:status, status(), map()}
          | {:turn_started, map()}
          | {:turn_ended, map()}
          | {:pointer, map() | nil}
          | {:tools, map()}
          | {:last_seq, non_neg_integer()}
          | {:fill, Fill.stored()}
          | {:compacted, %{fill: Fill.stored(), row: map() | nil}}
          | {:mode, :run_free | :ask | :gate_answered}
          | {:runs, map()}
          | {:foreign_servers, [String.t()]}
  @type effect ::
          {:arm, timer(), non_neg_integer(), pos_integer()}
          | {:disarm, timer()}
          | {:harness, Ontic.Harness.Command.t()}
          | {:steer, message(), pos_integer()}
          | {:authorize_patch, message(), String.t(), DateTime.t()}
          | {:authorize_inbox, message(), DateTime.t()}
          | {:authorize_notices, [message()], DateTime.t()}
          | {:deliver, String.t()}
          | {:refuse_side_chat, String.t()}
          | {:broadcast, term()}
          | {:record, record()}
          | {:turn_checks,
             %{seq: pos_integer(), events: [Event.stamped()], calls: %{String.t() => map()}}}
          | {:withdraw_asks, [term()]}
          | {:answer_asks, [term()]}
          | {:publish, {:commands | :models | :mcp_status | :command, map()}}
          | {:rotate, atom()}
          | :stop
  @type t :: %__MODULE__{}

  @doc """
  The newest cached call still running whose name ends in `tool` (dots or
  underscores) and whose input `match?` accepts, or nil.
  """
  @spec running_call(t(), String.t(), (map() -> boolean())) :: String.t() | nil
  def running_call(%__MODULE__{} = s, tool, match?) do
    suffixes = [tool, String.replace(tool, ".", "_")]

    Enum.find(s.call_order, fn id ->
      call = s.calls[id]

      call && call.status == :running && is_binary(call.name) &&
        String.ends_with?(call.name, suffixes) && is_map(call.input) && match?.(call.input)
    end)
  end

  @doc "What the page reads when a /btw message reaches a session."
  @spec side_chat_text() :: String.t()
  def side_chat_text,
    do: "/btw opens a side chat from the thread page, so this message did not go to the agent."

  @doc "What the page reads when the owner picks Run free for a live session."
  @spec run_free_text() :: String.t()
  def run_free_text,
    do:
      "Switched to Run free. Tools run without asking you. Slack and Jira posts still come to you as drafts."

  @doc "What the page reads when the owner picks Ask me for a live session."
  @spec ask_text() :: String.t()
  def ask_text,
    do:
      "Switched to Ask me. Tool calls now wait for you to allow them, apart from Ontic's own and ones you allowed for this session."

  @doc "The default limits, in milliseconds."
  @spec defaults() :: map()
  def defaults do
    hang_ms = to_timeout(minute: Ontic.Settings.limit(:session_hang_minutes))

    %{
      @defaults
      | idle_ms: to_timeout(minute: Ontic.Settings.limit(:session_idle_minutes)),
        hang_ms: hang_ms,
        tool_hang_ms: max(@defaults.tool_hang_ms, hang_ms)
    }
  end

  @doc "Keep the tool timeout at least as long as the hang timeout unless explicitly set."
  @spec merge_limits(map(), map()) :: map()
  def merge_limits(overrides, defaults) do
    hang_ms = Map.get(overrides, :hang_ms, defaults.hang_ms)
    tool_hang_ms = max(defaults.tool_hang_ms, hang_ms)
    Map.merge(%{defaults | tool_hang_ms: tool_hang_ms}, overrides)
  end

  @doc """
  A fresh core. Options: `:id`, `:kind`, `:last_seq` and `:last_turn`
  (a resume continues from them), `:context` (the block for the first
  prompt of a fresh session), `:fill` (how full the window was when the
  session was last here), `:queue` (waiting inbox messages), `:seen`
  (message ids already taken), `:limits`, `:mode` (the definition's
  permission, or the mode a session resumed in place had dropped to) and
  `:mcp_wait_ms` (how long the first prompt waits for the harness's MCP
  report) and `:steers` (when the harness takes a message during a turn,
  `Ontic.Harness.steers/1`).
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    queue = Keyword.get(opts, :queue, [])
    queued_ids = MapSet.new(queue, & &1.message_id)

    recent_ids =
      opts
      |> Keyword.get(:seen, [])
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(queued_ids, &1))
      |> Enum.take(-@seen_limit)

    %__MODULE__{
      id: Keyword.get(opts, :id),
      kind: Keyword.get(opts, :kind, :chat),
      seq: Keyword.get(opts, :last_seq, 0),
      seq_mark: Keyword.get(opts, :last_seq, 0),
      turn_seq: Keyword.get(opts, :last_turn, 0),
      context: Keyword.get(opts, :context),
      fill: Keyword.get(opts, :fill),
      native?: Keyword.get(opts, :native?, false),
      mode: if(opts[:native?], do: opts[:native_mode] || :ask, else: Keyword.get(opts, :mode)),
      mcp_wait_ms: Keyword.get(opts, :mcp_wait_ms),
      handshake_wait_ms: Keyword.get(opts, :handshake_wait_ms),
      steers: Keyword.get(opts, :steers),
      queue: queue,
      seen: Enum.into(recent_ids, queued_ids),
      seen_order: :queue.from_list(recent_ids),
      limits: merge_limits(Map.new(Keyword.get(opts, :limits, %{})), @defaults)
    }
  end

  @doc """
  The raw input and output of call `call_id` while it is among the last 50
  calls: `%{name, input, output, status, started_at, ended_at, turn,
  truncated?}`, or nil.
  """
  @spec call_detail(t(), String.t()) :: map() | nil
  def call_detail(%__MODULE__{calls: calls}, call_id), do: Map.get(calls, call_id)

  @doc "The oldest call that still runs, `%{name, input}`, or nil."
  @spec running_step(t()) :: %{name: String.t(), input: term()} | nil
  def running_step(%__MODULE__{} = s) do
    s.call_order
    |> Enum.reverse()
    |> Enum.find_value(fn id ->
      case s.calls[id] do
        %{status: :running, name: name} = call when is_binary(name) ->
          %{name: name, input: call[:input]}

        _over ->
          nil
      end
    end)
  end

  @doc "The running turn's stamped events, in seq order."
  @spec ring(t()) :: [Event.stamped()]
  def ring(%__MODULE__{ring: ring}), do: Enum.reverse(ring)

  @doc "Take a waiting message of `by` and retire its ID as for a finished turn."
  def withdraw(s, mid, by \\ :owner)
  def withdraw(s, mid, _by) when is_map_key(s.steering, mid), do: :gone

  def withdraw(s, mid, by) do
    case Enum.split_with(s.queue, &(&1.message_id == mid)) do
      {[%{by: ^by} = msg], rest} ->
        {msg, remember_finished(%{s | queue: rest}, mid)}

      _ ->
        :gone
    end
  end

  @doc "Handles one input: `{state, effects}`, the effects in the order to carry out."
  @spec handle(t(), input()) :: {t(), [effect()]}
  def handle(%__MODULE__{status: :ended} = s, _input), do: {s, []}

  def handle(s, {:resume_queue, now}), do: {s, []} |> next_turn(now) |> done()

  def handle(s, {:started, now}) do
    {s, []}
    |> arm(:idle, s.limits.idle_ms)
    |> await_handshake()
    |> await_mcp()
    |> next_turn(now)
    |> done()
  end

  def handle(s, {access, msg, true, now}) when access in [:inbox_access, :patch_access],
    do: dispatch({s, []}, msg, now) |> done()

  def handle(s, {access, msg, false, now}) when access in [:inbox_access, :patch_access] do
    {remember_finished(s, msg.message_id), []}
    |> next_turn(now)
    |> ensure_idle()
    |> done()
  end

  # Of the notices it asked for together, the ones it may read and the ones it may not.
  def handle(s, {:notices_access, read, refused, now}) do
    acc = {Enum.reduce(refused, s, &remember_finished(&2, &1.message_id)), []}

    case read do
      [] -> acc |> next_turn(now) |> ensure_idle()
      [msg] -> dispatch(acc, msg, now)
      msgs -> start_turn(acc, :peer, now, Notices.join(msgs))
    end
    |> done()
  end

  # Whether the running turn will take another step, so `steer/1` may hand over and a call
  # it waits for is open.
  def handle(%{turn: nil} = s, {:next_step, _open?, _now}), do: {s, []}

  def handle(s, {:next_step, open?, _now}),
    do: {put_turn(s, :step?, open?), []} |> rearm_hang() |> done()

  def handle(s, {:steer_result, mid, accepted, now}) do
    s = %{s | steering: Map.delete(s.steering, mid)}

    s =
      if accepted do
        {read, queue} = Enum.split_with(s.queue, &(&1.message_id == mid))
        %{s | queue: queue} |> read_by_turn(read) |> remember_finished(mid)
      else
        wait_for_turn(s, mid)
      end

    {s, []}
    |> then(fn {s, _} = acc -> if s.steering == %{}, do: disarm(acc, :steer_wait), else: acc end)
    |> next_turn(now)
    |> ensure_idle()
    |> done()
  end

  def handle(s, {:message, msg, now}) do
    if MapSet.member?(s.seen, msg.message_id) do
      {s, []}
    else
      s = %{s | seen: MapSet.put(s.seen, msg.message_id), queue: s.queue ++ [msg]}
      {s, []} |> next_turn(now) |> done()
    end
  end

  def handle(s, {:event, {:turn_started, info} = event, now}) do
    acc =
      if s.turn do
        {s, []}
      else
        s = %{s | crons: drop_once(s.crons)}
        {s, []} |> ring_schedules(now) |> start_turn(Map.get(info, :by, :agent), now)
      end

    acc |> stamp(event, now) |> rearm_hang() |> done()
  end

  # Bound both retained bytes and the number of patches for tiny token streams.
  def handle(%{turn: nil} = s, {:event, {:thinking_delta, _}, _}), do: {s, []}

  def handle(s, {:event, {:thinking_delta, info}, now}) do
    {bytes, count} = s.turn.thought_budget

    acc =
      if bytes == 0 or count == 0 do
        {s, []}
      else
        prefix = binary_part(info.text, 0, min(bytes, byte_size(info.text)))

        {text, budget} =
          case :unicode.characters_to_binary(prefix) do
            {:incomplete, valid, _} ->
              {valid <> @thought_truncated, {0, 0}}

            {:error, valid, _} ->
              {valid <> @thought_truncated, {0, 0}}

            valid when byte_size(valid) == bytes or count == 1 ->
              {valid <> @thought_truncated, {0, 0}}

            valid ->
              {:binary.copy(valid), {bytes - byte_size(valid), count - 1}}
          end

        s = put_in(s.turn.thought_budget, budget)
        stamp({s, []}, {:thinking_delta, %{info | text: text}}, now)
      end

    acc |> rearm_hang() |> done()
  end

  # A delta of the running turn waits in the pace until its sentence or block is done.
  def handle(
        %__MODULE__{turn: turn, limits: %{pace: true}} = s,
        {:event, {:text_delta, info}, now}
      )
      when turn != nil do
    {pace, release} = Pace.put(s.pace, info, now, s.limits)

    {%{s | pace: pace}, []}
    |> let_out(release, now)
    |> rearm_hang()
    |> pace_timer(info.message_id, now)
    |> done()
  end

  def handle(s, {:event, {:commands, info}, _now}), do: {s, [{:publish, {:commands, info}}]}
  def handle(s, {:event, {:models, info}, _now}), do: {s, [{:publish, {:models, info}}]}

  def handle(s, {:event, {:mcp_status, info}, now}) do
    {s, [{:publish, {:mcp_status, Map.put(info, :updated_at, now)}}]}
    |> mcp_arrived(now)
    |> done()
  end

  def handle(s, {:event, {:job_started, %{job_id: id} = info}, now}) do
    known = s.jobs[id] || s.schedules[id] || %{started_at: now}
    put_job(s, known |> Map.merge(info) |> Schedule.set(now), :job_started, now)
  end

  def handle(s, {:event, {:job_updated, %{job_id: id} = info}, now}) do
    case s.jobs[id] || s.schedules[id] do
      nil -> {s, []}
      job -> put_job(s, Map.merge(job, info), :job_updated, now)
    end
  end

  # What a command prints stays here for the drawer, and goes to no page.
  def handle(s, {:event, {:job_output, %{job_id: id, text: text}}, _now}) do
    case s.jobs do
      %{^id => job} -> {put_in(s.jobs[id], print(job, text)), []}
      _none -> {s, []}
    end
  end

  def handle(s, {:event, {:job_done, info}, now}),
    do: {s, []} |> finish_job(info, now) |> idle_after_work(now) |> done()

  # A turn's end writes it, so only one that comes between turns is written here.
  def handle(s, {:event, {:fill, info}, now}) do
    s = %{s | fill: Fill.put(s.fill, info, now)}
    acc = if s.turn, do: {s, []}, else: record({s, []}, {:fill, s.fill})
    acc |> effect({:broadcast, {:fill, s.fill}}) |> done()
  end

  # Written before the pages hear of it, so one that reads the row then finds it.
  def handle(s, {:event, {:compacted, info} = event, now}) do
    s = %{s | fill: Fill.compacted(s.fill, info, now)}

    {s, []}
    |> record({:compacted, %{fill: s.fill, row: Fill.compaction(info, s.id, now)}})
    |> stamp(event, now)
    |> effect({:broadcast, {:fill, s.fill}})
    |> on_event(event, now)
    |> done()
  end

  def handle(s, {:event, event, now}) do
    {s, event} = derive(s, event, now)
    {s, []} |> record_first(event) |> stamp(event, now) |> on_event(event, now) |> done()
  end

  def handle(s, {:command, command, now}), do: {s, []} |> on_command(command, now) |> done()

  def handle(s, {:exit, %{reason: reason} = exit, now}),
    do: {s, []} |> fail_turn(reason, exit, now) |> end_session(reason, now) |> done()

  def handle(s, {:timer, :idle, token, now}),
    do: handle(s, {:timer, :idle, token, now, false})

  def handle(s, {:timer, :idle, token, now, busy?}),
    do: fire_timer(s, :idle, token, now, {:idle, busy?})

  # What the session saw when it looked for what the silent turn started.
  def handle(s, {:timer, :hang, token, now, found}),
    do: fire_timer(s, :hang, token, now, {:hang, found})

  def handle(s, {:timer, :hang, token, now}),
    do: handle(s, {:timer, :hang, token, now, :error})

  def handle(s, {:timer, name, token, now}), do: fire_timer(s, name, token, now, name)

  def handle(s, {:line_over_cap, now}), do: handle(s, {:line_over_cap, nil, now})

  def handle(s, {:line_over_cap, cap_bytes, now}) do
    {s, []}
    |> stamp({:notice, %{text: line_over_cap_text(cap_bytes), severity: :error}}, now)
    |> end_session(:error, now)
    |> done()
  end

  defp line_over_cap_text(cap) when is_integer(cap) and cap > 0 do
    mb = Float.round(cap / (1024 * 1024), 1)

    "Session stopped: a single harness output line exceeded the #{mb} MB limit (likely an oversized tool output or screenshot)."
  end

  defp line_over_cap_text(_),
    do:
      "Session stopped: a single harness output line exceeded the output size limit (likely an oversized tool output or screenshot)."

  defp fire_timer(s, name, token, now, timer) do
    if Map.get(s.timers, name) == token do
      s = %{s | timers: Map.delete(s.timers, name)}
      {s, []} |> fire(timer, now) |> done()
    else
      {s, []}
    end
  end

  ## Tool words

  # A tool event leaves with Activity's words in place of its raw payloads,
  # which go to the call cache.
  defp derive(s, {:tool_started, %{call_id: id, name: name} = info}, now) do
    input = Map.get(info, :input) || %{}
    call = name |> Activity.call(input) |> Ontic.Helpers.call_words(input)

    info =
      info
      |> Map.drop([:input])
      |> Map.put(:call, call)
      |> Map.put(:summary, started_summary(call, info))

    raw = %{
      name: name,
      input: cap(input),
      input_truncated?:
        is_map(input) and is_binary(input["text"]) and byte_size(input["text"]) > @payload_cap,
      output: nil,
      status: :running,
      started_at: now,
      ended_at: nil,
      turn: s.turn && s.turn.seq,
      truncated?: false
    }

    {put_call(s, id, raw), {:tool_started, info}}
  end

  defp derive(s, {:tool_updated, %{call_id: id, status: status} = info}, now) do
    output = Map.get(info, :output) || Map.get(info, :summary) || ""
    {output, cut?} = cap_text(output)
    # A harness that cut the output before it got here says so.
    truncated? = cut? or info[:truncated?] == true
    raw = Map.get(s.calls, id) || %{name: nil, input: %{}, started_at: nil, turn: nil}
    call = raw.name |> Activity.call(raw.input) |> Ontic.Helpers.call_words(raw.input)

    result =
      call
      |> Activity.result(raw.input, output, status, truncated?: truncated?)
      |> then(&if(info[:declined], do: %{&1 | status: :denied}, else: &1))
      |> Map.merge(Ontic.Attachments.shown_image(call.tool, output))

    s =
      if result.status == :completed and raw[:status] != :completed do
        %{s | crons: count_cron(s.crons, raw.name, raw.input)}
      else
        s
      end

    done? = status in [:completed, :failed]

    raw =
      Map.merge(raw, %{
        output: output,
        status: result.status,
        ended_at: if(done?, do: now),
        truncated?: truncated?
      })

    info =
      info
      |> Map.drop([:output, :declined, :truncated?])
      |> Map.merge(%{summary: url(output), result: result})

    info =
      if call.tool in ["messages.send", "messages.reply"],
        do: Map.put(info, :sent_message_id, Ontic.Messages.result_id(output)),
        else: info

    {put_call(s, id, raw), {:tool_updated, info}}
  end

  # Harnesses can omit the turn number or start over on resume.
  defp derive(%{kind: :helper} = s, {:turn_done, info}, _now),
    do: {s, {:turn_done, Map.put(info, :turn, s.turn_seq)}}

  defp derive(s, {:notice, info}, _now) when is_map(info),
    do: {s, {:notice, info |> normalize_notice() |> put_failed(s)}}

  defp derive(s, event, _now), do: {s, event}

  defp normalize_notice(%{severity: sev} = info) when sev in [:info, :error], do: info

  defp normalize_notice(%{text: text} = info) when is_binary(text) do
    severity =
      if String.contains?(text, @failed_words) or
           String.contains?(text, "could not connect to Ontic's MCP server"),
         do: :error,
         else: :info

    Map.put(info, :severity, severity)
  end

  defp normalize_notice(info), do: Map.put(info, :severity, :info)

  # The words a turn fails with name it, so the line on an open page and the one a
  # reload draws from the record are one.
  defp put_failed(%{text: text, severity: :error} = info, %{turn: %{seq: seq}} = s)
       when is_binary(text) do
    if String.contains?(text, @failed_words),
      do: Map.put(info, :failed, "#{s.id}-#{seq}"),
      else: info
  end

  defp put_failed(info, _s), do: info

  defp count_cron(crons, "CronCreate", %{"recurring" => false}),
    do: %{crons | once: crons.once + 1}

  defp count_cron(crons, "CronCreate", _input),
    do: %{crons | recurring: crons.recurring + 1}

  defp count_cron(%{recurring: count} = crons, "CronDelete", _input) when count > 0,
    do: %{crons | recurring: count - 1}

  defp count_cron(crons, "CronDelete", _input), do: drop_once(crons)
  defp count_cron(crons, "ScheduleWakeup", _input), do: %{crons | once: crons.once + 1}
  defp count_cron(crons, _name, _input), do: crons

  defp drop_once(crons), do: %{crons | once: max(0, crons.once - 1)}

  # A shell call's command and a file call's path stay for the worker
  # track's and the turn checks' reads. Any other summary is raw input (an
  # MCP call's arguments as JSON), so the call's target takes its place.
  defp started_summary(call, info) do
    summary = Map.get(info, :summary)
    target = Map.get(call, :target) || ""

    cond do
      not is_binary(summary) or summary == "" -> target
      call.shell? -> summary
      String.starts_with?(summary, ["{", "["]) -> target
      Map.get(call, :family) in [:file, :edit] or path?(summary) -> summary
      true -> target
    end
  end

  defp path?(text), do: String.starts_with?(text, "/") and not String.contains?(text, "\n")

  # The first URL in the output, which the worker track reads for a PR link
  # and the turn checks for a published page.
  defp url(output) do
    case Regex.run(~r{https?://[^\s"'<>)\]]+}, output) do
      [url] -> url |> String.split(["?", "#"], parts: 2) |> hd() |> String.slice(0, 300)
      nil -> ""
    end
  end

  # A call still running when its turn ends never reports again, unless what
  # it started goes on by itself.
  defp stop_running(calls, jobs) do
    left = for %{call_id: call} <- jobs, into: MapSet.new(), do: call

    Map.new(calls, fn
      {id, %{status: :running} = call} ->
        {id, if(id in left, do: call, else: %{call | status: :stopped})}

      pair ->
        pair
    end)
  end

  defp print(job, text) do
    text = Map.get(job, :output, "") <> text
    over = byte_size(text) - @payload_cap

    if over > 0,
      do: Map.merge(job, %{output: binary_part(text, over, @payload_cap), cut?: true}),
      else: Map.put(job, :output, text)
  end

  # The call that became job `job` ends with it.
  defp finish_call(s, %{call_id: id} = job) do
    case s.calls do
      %{^id => %{status: :running} = call} ->
        {output, cut?} = cap_text(Map.get(job, :output) || "")
        call = Map.merge(call, %{status: job.status, output: output, truncated?: cut?})
        %{s | calls: Map.put(s.calls, id, call)}

      _none ->
        s
    end
  end

  defp finish_call(s, _job), do: s

  # Past the cap, the oldest settled call goes first; a long call still
  # running stays until it reports.
  defp put_call(s, id, raw) do
    if Map.has_key?(s.calls, id) do
      %{s | calls: Map.update!(s.calls, id, &Map.merge(&1, raw))}
    else
      order = [id | s.call_order]
      calls = Map.put(s.calls, id, raw)
      {order, calls} = evict(order, calls, length(order) - @calls)
      %{s | calls: calls, call_order: order}
    end
  end

  defp evict(order, calls, over) when over <= 0, do: {order, calls}

  defp evict(order, calls, over) do
    {settled, running} =
      order |> Enum.reverse() |> Enum.split_with(&(calls[&1][:status] != :running))

    drop = Enum.take(settled ++ running, over)
    {order -- drop, Map.drop(calls, drop)}
  end

  # The cut copies its bytes, so the cache never keeps a large output's
  # whole binary alive.
  defp cap_text(text) when is_binary(text) and byte_size(text) > @payload_cap do
    cut = text |> binary_part(0, @payload_cap) |> :binary.copy()
    {String.replace_invalid(cut, ""), true}
  end

  defp cap_text(text) when is_binary(text), do: {text, false}
  defp cap_text(_text), do: {"", false}

  defp cap(input) when is_map(input), do: Map.new(input, fn {k, v} -> {k, cap(v)} end)
  defp cap(input) when is_list(input), do: Enum.map(input, &cap/1)
  defp cap(input) when is_binary(input), do: elem(cap_text(input), 0)
  defp cap(input), do: input

  ## Events

  defp record_first(acc, {:session_started, info}), do: record(acc, {:pointer, info})

  defp record_first(acc, {:foreign_servers, %{servers: servers}}),
    do: record(acc, {:foreign_servers, servers})

  defp record_first(acc, _event), do: acc

  defp on_event({%{handshake_wait: :waiting} = s, effects}, {:session_started, _info}, now) do
    {%{s | handshake_wait: :ready}, effects}
    |> disarm(:handshake_wait)
    |> next_turn(now)
  end

  defp on_event({%{turn: nil}, _} = acc, {:turn_failed, info}, now),
    do: end_session(acc, info.reason, now, Map.get(info, :reset_at))

  defp on_event({s, effects}, {:work_started, %{work_id: id} = info}, now),
    do: {%{s | work: Map.put(s.work, id, work_item(s, info, now))}, effects} |> rearm_hang()

  defp on_event({s, effects}, {:work_updated, %{work_id: id} = info}, _now) do
    s =
      case s.work do
        %{^id => %{kind: :subagent} = item} ->
          update =
            info |> Map.take([:model, :effort, :tokens, :tool_uses, :last_action]) |> present()

          item = item |> Map.merge(update) |> merge_workflow(info)
          %{s | work: Map.put(s.work, id, item)}

        _ ->
          s
      end

    rearm_hang({s, effects})
  end

  # Work that ends takes its open requests with it, and with no turn
  # running the idle wait starts over from its end. A subagent's last state
  # stays in finished_work, the newest @finished_work.
  defp on_event({s, effects}, {:work_done, %{work_id: id} = info}, now) do
    asks = for {request_id, %{work_id: ^id}} <- s.approvals, do: request_id
    {item, work} = Map.pop(s.work, id)

    s = %{
      s
      | work: work,
        approvals: Map.drop(s.approvals, asks),
        finished_work: finish_work(s.finished_work, item, info, now)
    }

    {s, effects}
    |> withdraw_asks(asks)
    |> unwait(now)
    |> idle_after_work(now)
    |> rearm_hang()
  end

  defp on_event({s, effects}, {:approval_requested, %{request_id: id} = info}, now) do
    approval = %{
      call_id: Map.get(info, :call_id),
      tool: Map.get(info, :tool),
      work_id: Map.get(info, :work_id),
      asked_at: now
    }

    {%{s | approvals: Map.put(s.approvals, id, approval)}, effects}
    |> count(approval, %{"asked" => 1})
    |> disarm(:hang)
    |> status(:waiting, now)
  end

  # The harness resolved a request the owner had not answered (Claude's
  # control_cancel_request), so its ask is withdrawn.
  defp on_event({s, _} = acc, {:approval_resolved, %{request_id: id}}, now) do
    acc
    |> withdraw_asks(if Map.has_key?(s.approvals, id), do: [id], else: [])
    |> resolve(id, now)
  end

  defp on_event({%{turn: nil}, _} = acc, _event, _now), do: acc

  defp on_event({s, effects}, {:tool_started, %{call_id: id, name: name}}, _now) do
    {put_turn(s, :tools, Map.put(s.turn.tools, id, name)), effects}
    |> record_tools()
    |> rearm_hang()
  end

  defp on_event({s, effects}, {:tool_updated, %{call_id: id, status: status} = info}, now)
       when status in [:completed, :failed] do
    if Map.has_key?(s.turn.tools, id) do
      {s, effects}
      |> count(%{call_id: id}, ended_call(s, id, info[:result][:status] || status, now))
      |> then(fn {s, effects} ->
        {put_turn(s, :tools, Map.delete(s.turn.tools, id)), effects}
      end)
      |> record_tools()
      |> rearm_hang()
    else
      rearm_hang({s, effects})
    end
  end

  defp on_event({s, effects}, {:usage, usage}, _now) do
    {put_turn(s, :usage, add_usage(s.turn.usage, usage)), effects} |> rearm_hang()
  end

  defp on_event(acc, {:turn_done, info}, now), do: end_turn(acc, info, now)

  defp on_event(acc, {:turn_failed, info}, now),
    do: end_session(acc, info.reason, now, Map.get(info, :reset_at))

  defp on_event(acc, _event, _now), do: rearm_hang(acc)

  ## Commands

  defp on_command(acc, :stop, now), do: on_command(acc, {:stop, :cancelled}, now)

  # With another reason than cancelled, Ontic stops the turn and not the owner.
  defp on_command({%{turn: nil}, _} = acc, {:stop, _reason}, _now), do: acc

  defp on_command({s, effects} = acc, {:stop, reason}, _now) do
    if s.turn.cancel do
      acc
    else
      {s, [{:harness, :cancel} | effects]}
      |> update_turn(:cancel, reason)
      |> disarm(:hang)
      |> arm(:cancel_wait, s.limits.cancel_wait_ms)
    end
  end

  defp on_command({s, effects}, {:send_now, message_id}, now) do
    case Enum.split_with(s.queue, &(&1.message_id == message_id)) do
      {[msg], rest} -> on_command({%{s | queue: [msg | rest]}, effects}, :stop, now)
      _ -> {s, effects}
    end
  end

  defp on_command(acc, {:approval, request_id, decision}, now),
    do: on_command(acc, {:approval, request_id, decision, nil}, now)

  defp on_command(acc, {:approval, request_id, decision, note}, now),
    do: answer(acc, request_id, decision, note, :owner, now)

  defp on_command(acc, {:gate_answers, answers}, now) do
    Enum.reduce(answers, acc, fn {request_id, decision, note}, acc ->
      answer(acc, request_id, decision, note, :gate, now)
    end)
  end

  defp on_command(acc, {:permission_mode, mode}, _now), do: drop(acc, mode)

  defp on_command(acc, {:permission, :ask}, now) do
    acc
    |> drop(:ask)
    |> stamp({:notice, %{text: ask_text(), severity: :info}}, now)
  end

  # Run free from ask-first is gate-answered: the gate answers each request,
  # and the requests already waiting go to it too.
  defp on_command({%{mode: :ask} = s, _} = acc, {:permission, :run_free}, now) do
    acc
    |> drop(:gate_answered)
    |> stamp({:notice, %{text: run_free_text(), severity: :info}}, now)
    |> answer_asks(Map.keys(s.approvals))
  end

  defp on_command(acc, {:permission, :run_free}, now),
    do: stamp(acc, {:notice, %{text: run_free_text(), severity: :info}}, now)

  # A helper's work item: tracked like a subagent's, never stamped.
  defp on_command(acc, {:work, event}, now), do: on_event(acc, event, now)

  defp on_command(acc, :ensure_idle, _now), do: ensure_idle(acc)

  defp on_command({s, effects}, :restart, now),
    do: next_turn({%{s | end_after_turn: :restarted}, effects}, now)

  # A pick of another harness, model or effort lets the running turn finish.
  # The messages behind it go to the session that starts on the pick.
  defp on_command({s, effects}, :switch_after_turn, now),
    do: next_turn({%{s | end_after_turn: :harness_switched}, effects}, now)

  # They picked again what this session already runs.
  defp on_command({%{end_after_turn: :harness_switched} = s, effects}, :keep_harness, _now),
    do: {%{s | end_after_turn: nil}, effects}

  defp on_command(acc, :keep_harness, _now), do: acc

  # The owner picked what a helper runs on. Its row says what answers now, so a pick made
  # while a turn runs, or before the first, waits for that turn's end. The program starts
  # again for the next message alone: nobody hears of an end, and its answer still counts.
  defp on_command({s, effects}, {:runs, runs, same?}, _now) do
    {%{s | pick: runs, end_after_turn: if(not same?, do: :harness_switched)}, effects}
    |> then(fn {s, _} = acc ->
      if s.turn == nil and s.turn_seq > 0, do: settle_pick(acc), else: acc
    end)
  end

  # The owner switched the program's own MCP servers. A program loads its servers
  # as it starts, so this one ends once it has nothing left to do, and the next
  # message goes to one that has them, with the conversation kept
  # (ontic.runtime.own_servers.switch_live).
  defp on_command({%{reload?: reload?} = s, effects} = acc, {:own_servers, {runs, wants}}, now) do
    word = if wants, do: "on", else: "off"

    cond do
      reload? == (runs != wants) ->
        acc

      reload? ->
        {%{s | reload?: false}, effects}
        |> stamp({:notice, %{text: "Your MCP servers stay #{word}.", severity: :info}}, now)

      true ->
        text =
          "Your MCP servers: #{word} from the next turn. The program starts again for it and the conversation goes on."

        {%{s | reload?: true}, effects}
        |> stamp({:notice, %{text: text, severity: :info}}, now)
        |> next_turn(now)
    end
  end

  defp on_command(acc, :end, now), do: end_session(acc, :ended_by_owner, now)
  defp on_command(acc, :close, now), do: end_session(acc, :finished, now)
  defp on_command(acc, :switch_harness, now), do: end_session(acc, :harness_switched, now)
  defp on_command(acc, {:end, reason}, now), do: end_session(acc, reason, now)

  defp on_command({%{turn: nil, turn_seq: 0, queue: []}, _} = acc, :end_unused, now),
    do: acc |> record({:pointer, nil}) |> end_session(:idle, now)

  defp on_command(acc, :end_unused, _now), do: acc

  ## Timers

  defp fire({s, _} = acc, {:idle, busy?}, now) do
    cond do
      s.turn != nil ->
        acc

      s.queue != [] ->
        arm(acc, :idle, s.limits.idle_ms)

      idle_hold?(s) ->
        arm(acc, :idle, s.limits.idle_ms)

      busy? ->
        rechecks = min(s.idle_rechecks + 1, 3)
        {s, effects} = arm(acc, :idle, s.limits.idle_recheck_ms * rechecks)
        {%{s | idle_rechecks: rechecks}, effects}

      true ->
        end_session(acc, :idle, now)
    end
  end

  defp fire({%{turn: nil}, _} = acc, {:hang, _found}, _now), do: acc

  # A command of the turn still runs, so it gets a little more time, up to work_hang_ms
  # without an event.
  defp fire(
         {%{turn: %{silent_ms: silent}, limits: %{work_look_ms: more, work_hang_ms: most}} = s,
          effects},
         {:hang, {:ok, [_ | _]}},
         _now
       )
       when silent + more <= most,
       do: {put_turn(s, :silent_ms, silent + more), effects} |> arm(:hang, more)

  defp fire({s, effects}, {:hang, found}, now) do
    acc = {put_turn(s, :left, found), [{:harness, :cancel} | effects]}

    if s.kind in [:extractor, :eval, :helper],
      do: end_session(acc, :hung, now),
      else: acc |> update_turn(:cancel, :hung) |> arm(:cancel_wait, s.limits.cancel_wait_ms)
  end

  # Harness failed to complete its startup handshake within the bound.
  defp fire({%{handshake_wait: :waiting}, _} = acc, :handshake_wait, now),
    do: end_session(acc, :hung, now)

  defp fire(acc, :handshake_wait, _now), do: acc

  # No MCP report within the wait: the first prompt goes without it.
  defp fire({%{mcp_wait: :waiting} = s, effects}, :mcp_wait, now),
    do: next_turn({%{s | mcp_wait: :missing}, effects}, now)

  defp fire(acc, :mcp_wait, _now), do: acc

  defp fire({%{steering: pending} = s, effects}, :steer_wait, now) when map_size(pending) > 0,
    do: {%{s | steering: %{}}, effects} |> next_turn(now) |> ensure_idle()

  defp fire(acc, :steer_wait, _now), do: acc

  defp fire({%{turn: nil}, _} = acc, :cancel_wait, _now), do: acc
  defp fire(acc, :cancel_wait, now), do: end_session(acc, :hung, now)

  # No delta came since: what waited for its time goes out, or after a long silence all of it.
  defp fire({s, effects}, {:pace, id}, now) do
    {pace, release} = Pace.due(s.pace, id, now, s.limits)
    {%{s | pace: pace}, effects} |> let_out(release, now) |> pace_timer(id, now)
  end

  ## Turns

  defp next_turn({%{steering: pending}, _} = acc, _now) when map_size(pending) > 0, do: acc

  defp next_turn({%{end_after_turn: :harness_switched, turn: nil, kind: kind}, _} = acc, now)
       when kind != :helper,
       do: end_session(acc, :harness_switched, now)

  defp next_turn({%{end_after_turn: :restarted, turn: nil} = s, _} = acc, now) do
    if s.approvals == %{} and s.work == %{} and s.jobs == %{},
      do: end_session(acc, :restarted, now),
      else: acc
  end

  # A chat starts again at once for the messages that wait. A worker or a helper
  # reads them first and ends as an idle one does, so its starter hears nothing new.
  defp next_turn({%{reload?: true, turn: nil, kind: :chat} = s, effects}, now)
       when s.approvals == %{} and s.work == %{} and s.jobs == %{},
       do:
         end_session({%{s | end_after_turn: :harness_switched}, effects}, :harness_switched, now)

  defp next_turn({%{reload?: true, turn: nil, queue: []} = s, _} = acc, now)
       when s.approvals == %{} and s.work == %{} and s.jobs == %{} and s.status == :idle,
       do: end_session(acc, :idle, now)

  defp next_turn({%{paused?: true}, _} = acc, _now), do: acc

  defp next_turn({%{handshake_wait: :waiting}, _} = acc, _now), do: acc

  defp next_turn({%{mcp_wait: :waiting}, _} = acc, _now), do: acc

  defp next_turn({%{turn: nil, queue: [_ | _] = queue, status: status} = s, effects} = acc, now)
       when status != :ended do
    {held, ready} =
      if map_size(s.approvals) > 0,
        do: Enum.split_while(queue, &(&1.by == :peer)),
        else: {[], queue}

    case ready do
      # The next start of this helper, on the owner's pick, reads them (`Ontic.Helpers.go_on/1`).
      [_ | _] when s.end_after_turn == :harness_switched and s.turn_seq > 0 ->
        end_session(acc, :harness_switched, now)

      [msg | rest] ->
        case Notices.take(ready) do
          {[_, _ | _] = notices, rest} ->
            effect({%{s | queue: held ++ rest}, effects}, {:authorize_notices, notices, now})

          _one ->
            next_message({%{s | queue: held ++ rest}, effects}, msg, now)
        end

      [] ->
        acc
    end
  end

  defp next_turn(acc, _now), do: acc

  defp next_message(acc, %{by: :system, message_id: "patch-approval:" <> hold_id} = msg, now),
    do: effect(acc, {:authorize_patch, msg, hold_id, now})

  defp next_message(acc, msg, now) do
    if needs_claim?(msg),
      do: effect(acc, {:authorize_inbox, msg, now}),
      else: dispatch(acc, msg, now)
  end

  defp needs_claim?(%{by: :system, via: "Project policy"}), do: true
  defp needs_claim?(%{via: via}) when scheduled_wake?(via), do: true
  defp needs_claim?(%{watch_domain: :personal}), do: true

  defp needs_claim?(%{by: :peer, sender_session_id: id} = msg) when is_binary(id),
    do: !Ontic.Commands.side_chat(msg.text)

  defp needs_claim?(_msg), do: false

  defp dispatch(acc, msg, now) do
    if Ontic.Commands.side_chat(msg.text),
      do: acc |> refuse_side_chat(msg, now) |> next_turn(now),
      else: start_turn(acc, msg.by, now, msg)
  end

  # A /btw from the inbox, a peer, another machine or the API starts no turn
  # and never reaches the harness as a command: only the thread page opens
  # a side chat.
  defp refuse_side_chat(acc, msg, now),
    do:
      acc
      |> effect({:refuse_side_chat, msg.id})
      |> stamp({:notice, %{text: side_chat_text(), severity: :info}}, now)

  defp start_turn({s, effects}, by, now, msg \\ nil) do
    seq = s.turn_seq + 1

    command_name = msg && Ontic.Commands.name(msg.text)

    attribution =
      %{
        seq: seq,
        by: by,
        started_at: now,
        sender_session_id: msg && Map.get(msg, :sender_session_id),
        via: msg && Map.get(msg, :via)
      }
      |> then(&if(command_name, do: Map.put(&1, :command_name, command_name), else: &1))
      |> peer_sender(msg)

    turn =
      Map.merge(attribution, %{
        thought_budget: @thought_budget,
        tools: %{},
        # What each tool did, and how long each call waited for the owner.
        counts: %{},
        waits: %{},
        step?: false,
        # How long the turn is silent once its hang timer fires.
        silent_ms: 0,
        usage: %{},
        cancel: nil,
        message_id: msg && msg.message_id,
        message_ids: for(%{message_id: id} <- together(msg), do: id),
        # In memory only: a page opened before the harness has a store draws it from here.
        said: if(by == :owner, do: msg),
        answer?: owes_answer?(msg),
        senders: Enum.flat_map(together(msg), &sender/1)
      })

    {%{s | turn: turn, turn_seq: seq, ring: []}, effects}
    |> disarm(:idle)
    |> prompt(msg)
    |> status(if(s.approvals == %{}, do: :running, else: :waiting), now)
    |> record({:turn_started, attribution})
    |> command_sent(seq, command_name)
    |> rearm_hang()
  end

  defp together(nil), do: []
  defp together(%{together: msgs}), do: msgs
  defp together(msg), do: [msg]

  # A prompt asks for an answer. A turn the agent began itself, a command of
  # its program and a wake that may find nothing to do can end in silence.
  defp owes_answer?(nil), do: false
  defp owes_answer?(%{by: :system} = msg), do: msg[:via] in ["kickoff", "recovery"]

  defp owes_answer?(%{text: text} = msg) do
    msg[:via] not in @silent_wakes and
      case Ontic.Commands.route(text, nil) do
        :prompt -> true
        {:ontic_expand, _text} -> true
        _command -> false
      end
  end

  # The agents whose messages this turn read, so a reply finds the one that asked.
  defp sender(%{by: :peer, sender_session_id: id} = msg) when is_binary(id) do
    [
      %{
        session_id: id,
        instance: msg[:sender_instance],
        name: msg[:sender_name],
        via: msg[:via]
      }
    ]
  end

  defp sender(_msg), do: []

  # Record the label authorized at dispatch. A remote reply also needs the machine.
  defp peer_sender(attribution, %{sender_name: name} = msg) when is_binary(name),
    do: Map.merge(attribution, %{sender_instance: msg[:sender_instance], sender_name: name})

  defp peer_sender(attribution, _msg), do: attribution

  defp command_sent(acc, _seq, nil), do: acc

  defp command_sent(acc, seq, name),
    do: effect(acc, {:publish, {:command, %{turn: seq, name: name}}})

  defp prompt(acc, nil), do: acc

  # A harness command goes out as typed and leaves the context block for
  # the first prompt that is not one.
  defp prompt({s, effects} = acc, msg) do
    case Ontic.Commands.route(msg.text, nil) do
      :prompt -> prompt_with_context(acc, msg, msg.text)
      {:ontic_expand, text} -> prompt_with_context(acc, msg, text)
      _harness -> prompt_with_context({%{s | context: nil}, effects}, msg, msg.text, s.context)
    end
  end

  defp prompt_with_context({s, effects}, msg, text, keep \\ nil) do
    prompt = %{message_id: msg.message_id, text: text, context: s.context}

    prompt =
      case msg[:attachments] do
        [_ | _] = refs -> Map.put(prompt, :attachments, refs)
        _ -> prompt
      end

    command = {:prompt, prompt}
    deliver({%{s | context: keep}, [{:harness, command} | effects]}, msg)
  end

  # The session already committed this inbox row before authorizing the prompt.
  defp deliver(acc, %{by: :system, message_id: "patch-approval:" <> _}), do: acc

  defp deliver(acc, msg) do
    if needs_claim?(msg), do: acc, else: effect(acc, {:deliver, msg.id})
  end

  @doc "The last error notice or progress event decides whether a turn ended in error."
  @spec helper_signal(Event.t()) :: :notice | :progress | nil
  def helper_signal({:notice, %{severity: :error}}), do: :notice
  def helper_signal({:notice, _}), do: nil
  def helper_signal({:text_delta, %{text: text}}) when is_binary(text), do: :progress
  def helper_signal({:tool_started, _}), do: :progress
  def helper_signal(_event), do: nil

  defp recorded_stop(%{kind: :helper}, %{stop: :cancelled, prompt_sent?: false}),
    do: :cancelled_before_send

  defp recorded_stop(%{turn: %{cancel: reason}}, _) when not is_nil(reason), do: reason

  defp recorded_stop(_s, %{stop: stop})
       when stop in [:turn_error, :context_exhausted, :max_turn_requests],
       do: stop

  defp recorded_stop(%{kind: :helper, ring: ring}, %{stop: stop})
       when stop in [:end_turn, :max_tokens, :refusal] do
    # The ring is newest first and includes paced text in broadcast order.
    cond do
      Enum.find_value(ring, &helper_signal(&1.event)) == :notice -> :turn_error
      Enum.any?(ring, &helper_text?/1) -> stop
      true -> :no_text
    end
  end

  defp recorded_stop(%{ring: ring, turn: turn}, %{stop: stop})
       when stop in [:end_turn, :max_tokens, :refusal] do
    cond do
      Enum.find_value(ring, &helper_signal(&1.event)) == :notice -> :turn_error
      turn.answer? and not Enum.any?(ring, &(helper_text?(&1) or acted?(&1))) -> :no_text
      true -> stop
    end
  end

  defp recorded_stop(_s, %{stop: stop}), do: stop

  # The words a failed turn ended with: its last error notice, newest first in the ring.
  defp stop_detail(%{ring: ring}, stop) when stop in [:turn_error, :context_exhausted] do
    Enum.find_value(ring, fn
      %{event: {:notice, %{severity: :error, text: text}}} -> text
      _event -> nil
    end)
  end

  defp stop_detail(_s, _stop), do: nil

  # The last step list of the turn, newest first in the ring.
  defp last_plan(%{ring: ring}) do
    Enum.find_value(ring, fn
      %{event: {:plan, %{steps: steps}}} -> steps
      %{event: {:tool_started, %{call: call}}} -> call[:plan_steps]
      _event -> nil
    end)
  end

  defp helper_text?(%{event: {:text_delta, %{text: text}}}) when is_binary(text),
    do: String.trim(text) != ""

  defp helper_text?(_event), do: false

  defp acted?(%{event: {kind, _info}}),
    do: kind in [:tool_started, :approval_requested, :work_started, :job_started, :compacted]

  defp end_turn({s, _} = acc, info, now) do
    turn = s.turn
    stop = recorded_stop(s, info)
    calls = stop_running(s.calls, live_jobs(s))
    {orphaned_work, live_work} = split_orphaned_work(s.work, turn.seq, stop, calls)
    orphaned_ids = Map.keys(orphaned_work)

    {work_asks, turn_asks} =
      Map.split_with(s.approvals, fn {_id, a} ->
        a.work_id != nil and a.work_id not in orphaned_ids
      end)

    finished_work =
      Enum.reduce(Map.values(orphaned_work), s.finished_work, fn item, finished ->
        finish_work(finished, item, %{status: :stopped}, now)
      end)

    acc
    |> flush_all(now)
    |> withdraw_asks(Map.keys(turn_asks))
    |> turn_checks()
    |> record(
      {:turn_ended,
       %{
         seq: turn.seq,
         stop_reason: to_string(stop),
         stop_detail: stop_detail(s, stop),
         plan: last_plan(s),
         ended_at: now,
         usage: turn.usage,
         fill: s.fill,
         tools: turn.counts
       }}
    )
    |> then(fn {s, effects} ->
      s = Enum.reduce(turn.message_ids, s, &remember_finished(&2, &1))

      {%{
         s
         | turn: nil,
           ring: [],
           approvals: work_asks,
           work: live_work,
           finished_work: finished_work,
           calls: calls,
           pace: %Pace{},
           context: hang_note(s.context, turn, stop)
       }, effects}
    end)
    |> end_unset_loop(now)
    |> clear_tools(turn)
    |> disarm(:hang)
    |> disarm(:cancel_wait)
    |> maybe_arm_steer_wait()
    |> settle_pick()
    |> status(if(work_asks == %{}, do: :idle, else: :waiting), now)
    |> arm(:idle, s.limits.idle_ms)
    |> then(fn {next_s, _} = next_acc ->
      if stop == :context_exhausted and next_s.kind in [:chat, :worker] and
           next_s.end_after_turn == nil do
        next_acc
        |> then(fn {st, effs} -> {%{st | paused?: true}, effs} end)
        |> effect({:rotate, :context_exhausted})
      else
        next_turn(next_acc, now)
      end
    end)
  end

  defp settle_pick({%{pick: nil}, _} = acc), do: acc
  defp settle_pick({s, effects}), do: record({%{s | pick: nil}, effects}, {:runs, s.pick})

  # The harness tells its agent that the user stopped it, and the agent then waits for them.
  # So the next prompt says who it was.
  defp hang_note(context, turn, :hung) do
    minutes = max(div(turn.silent_ms, 60_000), 1)

    left =
      case turn[:left] do
        {:ok, []} -> []
        {:ok, names} -> ["These commands you started may still run: #{Enum.join(names, ", ")}."]
        _not_seen -> ["A command you started may still run."]
      end

    note =
      Enum.join(
        [
          "Ontic stopped your last turn after #{minutes} minutes without activity.",
          "The owner did not stop it, also if a tool result says that the user did."
        ] ++ left ++ ["You may go on with your work."],
        " "
      )

    if context, do: note <> "\n\n" <> context, else: note
  end

  defp hang_note(context, %{cancel: :turn_error}, _stop) do
    note =
      "Ontic stopped your last turn, since a call to an MCP server could run without asking the " <>
        "owner. The owner did not stop it, also if a tool result says that the user did."

    if context, do: note <> "\n\n" <> context, else: note
  end

  defp hang_note(context, _turn, _stop), do: context

  defp maybe_arm_steer_wait({%{steering: pending} = s, _} = acc) when map_size(pending) > 0 do
    if Map.has_key?(s.timers, :steer_wait),
      do: acc,
      else: arm(acc, :steer_wait, s.limits.steer_wait_ms)
  end

  defp maybe_arm_steer_wait(acc), do: acc

  defp split_orphaned_work(work, turn_seq, stop, calls) do
    aborted? = stop in [:cancelled, :hung, :turn_error, :context_exhausted, :max_turn_requests]

    Map.split_with(work, fn {_id, item} ->
      orphaned_subagent?(item, turn_seq, aborted?, calls)
    end)
  end

  defp orphaned_subagent?(
         %{kind: :subagent, background?: false, turn: turn_seq, call_id: call_id},
         turn_seq,
         aborted?,
         calls
       ) do
    aborted? or
      (is_binary(call_id) and
         match?(%{status: st} when st in [:completed, :failed, :stopped], calls[call_id]))
  end

  defp orphaned_subagent?(_item, _turn_seq, _aborted?, _calls), do: false

  # The running turn takes the messages people and agents sent it, in their
  # order (ontic.runtime.session.req.next_step). Each stays in the queue until
  # the harness says the agent read it. One that needs a turn of its own, such
  # as a command, holds the ones behind it.
  defp steer(
         {%{
            steers: how,
            turn: %{cancel: nil, step?: step?} = turn,
            paused?: false,
            end_after_turn: nil,
            queue: [_ | _]
          } = s, effects}
       )
       when how == :turn or (how == :step and step?) do
    next =
      s.queue
      |> Enum.reject(&(&1.by == :system))
      |> Enum.take_while(&steerable?(s, &1))
      |> Enum.reject(&is_map_key(s.steering, &1.message_id))

    {%{s | steering: Enum.into(next, s.steering, &{&1.message_id, &1.id})},
     Enum.reduce(next, effects, &[{:steer, &1, turn.seq} | &2])}
  end

  defp steer(acc), do: acc

  defp steerable?(s, msg) do
    msg.message_id not in Map.get(s.turn, :unread, []) and
      Ontic.Commands.route(msg.text, nil) == :prompt and
      not (msg.by == :peer and s.approvals != %{})
  end

  @doc "The harness could not take the message yet, so a later event tries again."
  @spec unsteer(t(), String.t()) :: t()
  def unsteer(s, mid), do: %{s | steering: Map.delete(s.steering, mid)}

  defp read_by_turn(%{turn: %{} = turn} = s, read),
    do: %{
      s
      | turn: Map.update(turn, :senders, [], &(&1 ++ Enum.flat_map(read, fn m -> sender(m) end)))
    }

  defp read_by_turn(s, _read), do: s

  # The turn did not read it, so it starts the next one.
  defp wait_for_turn(%{turn: %{} = turn} = s, mid),
    do: %{s | turn: Map.update(turn, :unread, [mid], &[mid | &1])}

  defp wait_for_turn(s, _mid), do: s

  # Keep queued ids until they run. The inbox's unique index also rejects
  # duplicates after a finished id drops out of this in-memory window.
  defp remember_finished(s, nil), do: s

  defp remember_finished(s, id) do
    order = :queue.in(id, s.seen_order)

    if :queue.len(order) > @seen_limit do
      {{:value, oldest}, order} = :queue.out(order)
      %{s | seen: MapSet.delete(s.seen, oldest), seen_order: order}
    else
      %{s | seen_order: order}
    end
  end

  # An answer reaches the harness only while its request waits. A
  # question's answers go to the harness alone: the stamped event reads
  # allow, so a secret answer never reaches the page or storage.
  defp answer({s, effects} = acc, request_id, decision, note, by, now) do
    if Map.has_key?(s.approvals, request_id) do
      shown = if match?({:answers, _}, decision), do: :allow, else: decision
      event = {:approval_resolved, %{request_id: request_id, decision: shown, by: by}}

      {s, [{:harness, {:approval, request_id, decision, note}} | effects]}
      |> stamp(event, now)
      |> resolve(request_id, now)
    else
      acc
    end
  end

  defp resolve({s, effects} = acc, request_id, now) do
    case Map.pop(s.approvals, request_id) do
      {nil, _approvals} ->
        acc

      {approval, approvals} ->
        {%{s | approvals: approvals}, effects} |> waited(approval, now) |> unwait(now)
    end
  end

  defp waited({%{turn: nil}, _} = acc, _approval, _now), do: acc

  defp waited({s, effects}, %{call_id: id} = approval, now) do
    ms = since(approval.asked_at, now)

    {put_turn(s, :waits, Map.update(s.turn.waits, id, ms, &(&1 + ms))), effects}
    |> count(approval, %{"waited_ms" => ms})
  end

  # Counts per tool for /usage (ontic.web.shell.req.usage_tools), under the name the call
  # started with. Never an input, an output or a command.
  defp count({%{turn: nil}, _} = acc, _call, _sums), do: acc

  defp count({s, effects}, call, sums) do
    name = s.turn.tools[call.call_id] || call[:tool]
    add = &Map.merge(&1, sums, fn _key, a, b -> a + b end)

    # A model can make a name up, of any length.
    if is_binary(name) and name != "" do
      name = String.slice(name, 0, 120)
      {put_turn(s, :counts, Map.update(s.turn.counts, name, sums, add)), effects}
    else
      {s, effects}
    end
  end

  # The time a call waited for the owner is not the tool's.
  defp ended_call(s, id, status, now) do
    ms = since(s.calls[id][:started_at], now) - Map.get(s.turn.waits, id, 0)
    counts = %{"calls" => 1, "ms" => max(ms, 0)}

    case status do
      :failed -> Map.put(counts, "failed", 1)
      :denied -> Map.put(counts, "denied", 1)
      _done -> counts
    end
  end

  defp since(%DateTime{} = at, now), do: max(DateTime.diff(now, at, :millisecond), 0)
  defp since(nil, _now), do: 0

  # With no request left open, a waiting session runs its turn on, or is
  # idle between turns.
  defp unwait({%{status: :waiting, approvals: approvals} = s, _} = acc, now)
       when approvals == %{} do
    if s.turn do
      acc |> status(:running, now) |> rearm_hang()
    else
      acc |> status(:idle, now) |> arm(:idle, s.limits.idle_ms) |> next_turn(now)
    end
  end

  defp unwait(acc, _now), do: acc

  @doc """
  The subagents running for this session, oldest first. A helper's work
  item holds the session open too but is not a subagent.
  """
  @spec live_subagents(t()) :: [map()]
  def live_subagents(%__MODULE__{work: work}) do
    work
    |> Map.values()
    |> Enum.filter(&match?(%{kind: :subagent}, &1))
    |> Enum.sort_by(& &1.started_at, DateTime)
  end

  @doc "When the newest running subagent started, or nil when none runs."
  @spec subagent_since(t()) :: DateTime.t() | nil
  def subagent_since(s) do
    case List.last(live_subagents(s)) do
      nil -> nil
      %{started_at: started_at} -> started_at
    end
  end

  @doc "The subagents that finished in this session, newest first, at most #{@finished_work}."
  @spec finished_subagents(t()) :: [map()]
  def finished_subagents(%__MODULE__{finished_work: finished}), do: finished

  defp work_item(_s, %{kind: :helper} = info, _now), do: info

  defp work_item(s, info, now) do
    %{
      work_id: info.work_id,
      kind: :subagent,
      name: info[:name],
      agent_type: info[:agent_type],
      call_id: info[:call_id],
      background?: info[:background?] == true,
      model: info[:model],
      effort: info[:effort],
      workflow: info[:workflow],
      turn: s.turn && s.turn.seq,
      started_at: now,
      tokens: nil,
      tool_uses: 0,
      last_action: nil
    }
  end

  defp finish_work(finished, %{kind: :subagent} = item, info, now) do
    done =
      info
      |> Map.take([:status, :summary, :tokens, :tool_uses, :duration_ms])
      |> present()

    item = merge_workflow(item, info)

    settled =
      item
      |> Map.merge(%{
        summary: nil,
        duration_ms: nil,
        workflow: Workflow.close(item.workflow, info[:status])
      })
      |> Map.merge(done)

    Enum.take([Map.put(settled, :ended_at, now) | finished], @finished_work)
  end

  defp finish_work(finished, _item, _info, _now), do: finished

  defp merge_workflow(item, info),
    do: Map.put(item, :workflow, Workflow.merge(item.workflow, info[:workflow]))

  @doc """
  What the program runs by itself beside its subagents, oldest first: its
  background commands and monitors, then its timers and loops.
  """
  @spec live_jobs(t()) :: [map()]
  def live_jobs(%__MODULE__{jobs: jobs, schedules: schedules}) do
    for kept <- [jobs, schedules],
        job <- kept |> Map.values() |> Enum.sort_by(& &1.started_at, DateTime),
        do: job
  end

  @doc """
  Whether the program works by itself: a background agent, command, monitor or
  loop goes on. A timer only waits.
  """
  @spec own_work?(t()) :: boolean()
  def own_work?(%__MODULE__{status: :ended}), do: false

  def own_work?(s),
    do: live_subagents(s) != [] or Enum.any?(live_jobs(s), &(&1[:shows] != :timer))

  @doc "The jobs that finished in this session, newest first, at most #{@finished_work}."
  @spec finished_jobs(t()) :: [map()]
  def finished_jobs(%__MODULE__{finished_jobs: finished}), do: finished

  @doc "What job `id` printed, as `{text, cut?}`, or nil when the session was told none."
  @spec job_output(t(), String.t()) :: {String.t(), boolean()} | nil
  def job_output(s, id) do
    case s.jobs[id] || Enum.find(s.finished_jobs, &(&1.job_id == id)) do
      %{output: text} = job when is_binary(text) ->
        {String.replace_invalid(text), Map.get(job, :cut?, false)}

      _none ->
        nil
    end
  end

  # A timer or a loop waits, so unlike work that runs it never keeps a
  # restart waiting.
  defp put_job(s, %{job_id: id} = job, kind, now) do
    s =
      if Schedule.schedule?(job),
        do: %{s | schedules: Map.put(s.schedules, id, job)},
        else: %{s | jobs: Map.put(s.jobs, id, job)}

    {s, []} |> stamp({kind, Map.drop(job, [:output, :cut?])}, now) |> done()
  end

  defp finish_job({s, effects} = acc, %{job_id: id} = info, now) do
    case s.jobs[id] || s.schedules[id] do
      nil ->
        acc

      job ->
        done =
          job
          |> Map.merge(%{
            status: :completed,
            duration_ms: DateTime.diff(now, job.started_at, :millisecond)
          })
          |> Map.merge(present(info))
          |> Map.merge(%{ended_at: now, next_at: nil})

        s = %{
          s
          | jobs: Map.delete(s.jobs, id),
            schedules: Map.delete(s.schedules, id),
            finished_jobs: Enum.take([done | s.finished_jobs], @finished_work)
        }

        stamp({finish_call(s, done), effects}, {:job_done, Map.drop(done, [:output, :cut?])}, now)
    end
  end

  # The agent started a turn by itself: the timers due by now rang.
  defp ring_schedules({s, _} = acc, now) do
    s.schedules
    |> Map.values()
    |> Enum.filter(&Schedule.due?(&1, now))
    |> Enum.reduce(acc, fn job, {s, effects} = acc ->
      if job.shows == :timer do
        finish_job(acc, %{job_id: job.job_id, status: :completed}, now)
      else
        job = Schedule.rang(job, now)
        stamp({put_in(s.schedules[job.job_id], job), effects}, {:job_updated, job}, now)
      end
    end)
  end

  # A loop the agent paces itself is over when a round sets no next one.
  defp end_unset_loop({s, _} = acc, now) do
    case s.schedules["wakeup"] do
      %{next_at: nil, rounds: _} ->
        finish_job(acc, %{job_id: "wakeup", status: :completed}, now)

      _none ->
        acc
    end
  end

  defp present(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  @doc "Whether work known to the reducer holds this session open."
  def idle_hold?(s) do
    s.work != %{} or s.approvals != %{} or s.jobs != %{} or s.schedules != %{} or
      s.crons.recurring > 0 or s.crons.once > 0
  end

  defp idle_after_work({%{end_after_turn: :restarted}, _} = acc, now), do: next_turn(acc, now)

  defp idle_after_work({%{turn: nil, work: work, jobs: jobs} = s, _} = acc, now)
       when work == %{} and jobs == %{} do
    acc = arm(acc, :idle, s.limits.idle_ms)
    if s.reload?, do: next_turn(acc, now), else: acc
  end

  defp idle_after_work(acc, _now), do: acc

  ## The end

  # A harness that dies mid-turn fails the turn on the page before the
  # session ends: the running turn gets a turn_failed event with the exit's
  # reason, as a harness's own quota or login line does.
  defp fail_turn({%{turn: nil}, _} = acc, _reason, _exit, _now), do: acc

  defp fail_turn({s, _} = acc, reason, exit, now) do
    detail = if is_integer(exit[:status]), do: "Exit #{exit.status}", else: ""

    stamp(
      acc,
      {:turn_failed, %{turn: s.turn.seq, reason: reason, reset_at: nil, detail: detail}},
      now
    )
  end

  defp end_session({%{status: :ended}, _} = acc, _reason, _now), do: acc
  defp end_session(acc, reason, now), do: end_session(acc, reason, now, nil)

  defp end_session({%{status: :ended}, _} = acc, _reason, _now, _reset_at), do: acc

  defp end_session({s, _} = acc, reason, now, reset_at) do
    acc =
      if s.turn do
        acc
        |> flush_all(now)
        |> turn_checks()
        |> record(
          {:turn_ended,
           %{
             seq: s.turn.seq,
             stop_reason: to_string(reason),
             plan: last_plan(s),
             ended_at: now,
             usage: s.turn.usage,
             fill: s.fill,
             tools: s.turn.counts
           }}
        )
      else
        acc
      end

    acc
    |> settle_pick()
    |> disarm(:idle)
    |> disarm(:hang)
    |> disarm(:cancel_wait)
    |> disarm(:mcp_wait)
    |> disarm(:handshake_wait)
    |> disarm(:steer_wait)
    |> then(fn {s, effects} ->
      {%{
         s
         | end_reason: reason,
           ended_at: now,
           reset_at: reset_at,
           ring: [],
           steering: %{},
           status: :ended,
           pace: %Pace{}
       }, effects}
    end)
    |> record(
      {:status, :ended, %{end_reason: reason, ended_at: now, reset_at: reset_at, at: now}}
    )
    # Pages hear of the end once the cleanup has run: key freed, bearer revoked.
    |> effect(:stop)
    |> effect({:broadcast, {:status, :ended}})
  end

  ## Helpers

  # A row's event lets out the text held before it, and a message's end
  # all that message holds, so the page draws them in the order they came.
  defp stamp(acc, {:message_done, %{message_id: id}} = event, now),
    do: acc |> flush(id, now) |> forget(id) |> put_stamp(event, now)

  defp stamp(acc, {:made_up_delta, %{message_id: id}} = event, now),
    do: acc |> flush(id, now) |> put_stamp(event, now)

  defp stamp(acc, {:message_dropped, %{message_id: id}} = event, now),
    do: acc |> disarm({:pace, id}) |> forget(id) |> put_stamp(event, now)

  defp stamp(acc, {kind, _info} = event, now) when kind in @barriers,
    do: acc |> flush_all(now) |> put_stamp(event, now)

  defp stamp(acc, event, now), do: put_stamp(acc, event, now)

  defp put_stamp({s, effects}, event, now) do
    seq = s.seq + 1
    stamped = Event.stamp(event, seq, now)

    stamped =
      case event do
        {kind, _}
        when kind in [:turn_done, :turn_failed, :thinking_delta] and not is_nil(s.turn) ->
          Map.merge(stamped, %{session_id: s.id, turn_seq: s.turn.seq})

        _ ->
          stamped
      end

    ring = if s.turn, do: [stamped | s.ring], else: s.ring

    {%{s | seq: seq, ring: ring}, effects}
    |> reserve_seq()
    |> effect({:broadcast, {:event, stamped}})
  end

  # The row's last_seq stays at or past every seq broadcast, a block at a
  # time, so streaming events cost one write per block.
  defp reserve_seq({%{seq: seq, seq_mark: mark}, _} = acc) when seq <= mark, do: acc

  defp reserve_seq({s, effects}) do
    mark = s.seq + @seq_block - 1
    {%{s | seq_mark: mark}, [{:record, {:last_seq, mark}} | effects]}
  end

  defp status(acc, new, now, attrs \\ %{})
  defp status({%{status: new}, _} = acc, new, _now, _attrs), do: acc

  defp status({s, effects}, new, now, attrs) do
    {%{s | status: new},
     [{:broadcast, {:status, new}}, {:record, {:status, new, Map.put(attrs, :at, now)}} | effects]}
  end

  # Re-arms the hang timer while a turn runs and is not waiting on the owner or
  # already cancelled (whether by hang, stop, or send_now). A reply that ended for a
  # call waits for it also when the harness hides the call, as Code Mode does.
  defp rearm_hang({%{turn: %{cancel: nil}, status: :running} = s, effects}) do
    ms =
      if s.turn.tools == %{} and s.work == %{} and not s.turn.step?,
        do: s.limits.hang_ms,
        else: s.limits.tool_hang_ms

    arm({put_turn(s, :silent_ms, ms), effects}, :hang, ms)
  end

  defp rearm_hang(acc), do: acc

  defp ensure_idle({%{turn: nil, status: status, timers: timers} = s, _} = acc)
       when status != :ended do
    if Map.has_key?(timers, :idle), do: acc, else: arm(acc, :idle, s.limits.idle_ms)
  end

  defp ensure_idle(acc), do: acc

  defp arm({s, effects}, :idle, ms), do: arm_timer({%{s | idle_rechecks: 0}, effects}, :idle, ms)
  defp arm(acc, name, ms), do: arm_timer(acc, name, ms)

  defp arm_timer({s, effects}, name, ms) do
    token = s.next_token + 1

    {%{s | next_token: token, timers: Map.put(s.timers, name, token)},
     [{:arm, name, ms, token} | effects]}
  end

  defp disarm({s, effects} = acc, name) do
    if Map.has_key?(s.timers, name),
      do: {%{s | timers: Map.delete(s.timers, name)}, [{:disarm, name} | effects]},
      else: acc
  end

  defp record({s, effects}, record), do: {s, [{:record, record} | effects]}

  defp withdraw_asks(acc, []), do: acc
  defp withdraw_asks(acc, request_ids), do: effect(acc, {:withdraw_asks, request_ids})

  defp answer_asks(acc, []), do: acc
  defp answer_asks(acc, request_ids), do: effect(acc, {:answer_asks, request_ids})

  # The turn's events go to Ontic.Turns at its end (cited refs, the uncited
  # mark, artifact links), with the turn's raw calls, whose output the events
  # no longer carry (an Exoterm publish's artifact is only in its output).
  defp turn_checks({s, effects}) do
    seq = s.turn.seq
    calls = for {id, %{turn: ^seq} = call} <- s.calls, into: %{}, do: {id, call}
    events = Enum.reject(ring(s), &match?(%{event: {:thinking_delta, _}}, &1))
    {s, [{:turn_checks, %{seq: seq, events: events, calls: calls}} | effects]}
  end

  defp await_handshake({%{handshake_wait_ms: ms, handshake_wait: nil} = s, effects})
       when is_integer(ms) and ms > 0,
       do: arm({%{s | handshake_wait: :waiting}, effects}, :handshake_wait, ms)

  defp await_handshake(acc), do: acc

  defp await_mcp({%{mcp_wait_ms: ms, mcp_wait: nil} = s, effects}) when is_integer(ms),
    do: arm({%{s | mcp_wait: :waiting}, effects}, :mcp_wait, ms)

  defp await_mcp(acc), do: acc

  defp mcp_arrived({%{mcp_wait: :waiting} = s, effects}, now) do
    {%{s | mcp_wait: :arrived}, effects} |> disarm(:mcp_wait) |> next_turn(now)
  end

  defp mcp_arrived(acc, _now), do: acc

  defp drop({%{mode: mode}, _} = acc, mode), do: acc

  defp drop({s, effects}, mode) do
    {%{s | mode: mode},
     [
       {:broadcast, {:mode, mode}},
       {:record, {:mode, mode}},
       {:harness, {:permission_mode, mode}} | effects
     ]}
  end

  defp effect({s, effects}, effect), do: {s, [effect | effects]}

  defp record_tools({s, _} = acc) do
    names = s.turn.tools |> Map.values() |> Enum.uniq() |> Enum.sort()
    record(acc, {:tools, %{turn_seq: s.turn.seq, tools: names}})
  end

  defp clear_tools(acc, %{tools: tools}) when tools == %{}, do: acc

  defp clear_tools(acc, turn), do: record(acc, {:tools, %{turn_seq: turn.seq, tools: []}})

  defp put_turn(s, key, value), do: %{s | turn: Map.put(s.turn, key, value)}
  defp update_turn({s, effects}, key, value), do: {put_turn(s, key, value), effects}

  @part_of ~w(model service_tier band model_confirmed)

  defp add_usage(acc, usage) do
    usage
    |> Enum.reduce(acc, fn
      {key, value}, acc when is_number(value) ->
        Map.update(acc, to_string(key), value, &(&1 + value))

      _other, acc ->
        acc
    end)
    |> answered_by(usage)
    |> tier(usage)
    |> parts(usage)
  end

  # Parts of one model, tier and prompt length are one part of the turn.
  defp parts(acc, %{parts: [_ | _] = parts}) do
    Map.update(acc, "parts", join_parts([], parts), &join_parts(&1, parts))
  end

  defp parts(acc, _usage), do: acc

  defp join_parts(known, parts) do
    Enum.reduce(parts, known, fn part, known ->
      part = for {key, value} <- part, value != nil, into: %{}, do: {to_string(key), value}
      same? = &(Map.take(&1, @part_of) == Map.take(part, @part_of))

      case Enum.find_index(known, same?) do
        nil -> known ++ [part]
        n -> List.update_at(known, n, &add_part(&1, part))
      end
    end)
  end

  defp add_part(one, other) do
    Map.merge(one, other, fn
      _key, a, b when is_number(a) and is_number(b) -> a + b
      _key, _a, b -> b
    end)
  end

  defp tier(acc, %{service_tier: tier}) when is_binary(tier),
    do: Map.put(acc, "service_tier", tier)

  defp tier(acc, _usage), do: acc

  # The turn's `model` keys (Ontic.Sessions.Turn). A name the program
  # confirmed takes the place of one Ontic only asked for, never the reverse.
  defp answered_by(%{"model_confirmed" => true} = acc, %{model_confirmed: false}), do: acc

  defp answered_by(acc, %{model: model} = usage) when is_binary(model) do
    confirmed? = usage[:model_confirmed] == true

    before =
      if acc["model_confirmed"] == confirmed?, do: acc["models"] || [acc["model"]], else: []

    models = Enum.uniq(before ++ Map.get(usage, :models, [model]))
    version = Map.get(usage, :binary_version)

    acc
    |> Map.merge(%{"model" => model, "model_confirmed" => confirmed?})
    |> then(&if(length(models) > 1, do: Map.put(&1, "models", models), else: &1))
    |> then(&if(version, do: Map.put(&1, "binary_version", version), else: &1))
  end

  defp answered_by(acc, _usage), do: acc

  ## The pace

  defp let_out(acc, nil, _now), do: acc
  defp let_out(acc, {_id, info}, now), do: put_stamp(acc, {:text_delta, info}, now)

  # A message that still holds text is looked at again when it may let out more.
  defp pace_timer({s, _} = acc, id, now) do
    case Pace.wait(s.pace, id, now, s.limits) do
      nil -> disarm(acc, {:pace, id})
      ms -> arm(acc, {:pace, id}, ms)
    end
  end

  defp flush({s, effects}, id, now) do
    {pace, release} = Pace.flush(s.pace, id, now)
    {%{s | pace: pace}, effects} |> let_out(release, now) |> disarm({:pace, id})
  end

  defp flush_all({s, _} = acc, now),
    do: s.pace |> Pace.held_ids() |> Enum.reduce(acc, &flush(&2, &1, now))

  defp forget({s, effects}, id), do: {%{s | pace: Pace.forget(s.pace, id)}, effects}

  defp done(acc) do
    {s, effects} = steer(acc)
    {s, Enum.reverse(effects)}
  end
end
