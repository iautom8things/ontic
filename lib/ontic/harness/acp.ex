defmodule Ontic.Harness.ACP do
  @moduledoc """
  Ontic's in-house Agent Client Protocol v1 client (ontic.harness.acp), the
  core every ACP harness runs on: Antigravity's `agy acp` now, Grok's
  `grok agent stdio` in stage H. It speaks JSON-RPC 2.0, one message per
  line, over the harness process's stdin and stdout, which
  `Ontic.Runtime.Session` owns. This module is pure: a harness module
  delegates its `Ontic.Harness` callbacks here and gets back events, lines
  to write and a new state.

  Of ACP v1 it implements:

    * `initialize`, first, with protocolVersion 1, no client file system or
      terminal, and clientInfo name "ontic" with the running release's
      version. A reply with another protocolVersion ends the session as
      :error before any session method is written.
    * `session/new`, or for a resume `session/resume` when the agent
      advertised resume and else `session/load` when it advertised load.
      The updates a load replays produce no events. With neither, the session
      starts fresh, and the harness module's `resumable?/1` is false.
    * `session/set_config_option` for what the harness module asks after the
      session opens (agy's model), before the first prompt goes.
    * `session/prompt`, at most one outstanding: a second prompt answers
      `{:error, :turn_running}` and writes nothing. A prompt that arrives
      before the session opens waits for it.
    * `session/update`: message and thought chunks, tool calls and their
      updates, and usage become `Ontic.Harness.Event`s in the order read,
      with no queue and no cap. `available_commands_update` gives a
      `commands` event (ontic.harness.acp.req.commands_and_status); agy
      sends it after a resume or load answers. Variants it does not know
      produce nothing.
    * Subagents (ontic.harness.acp.req.subagent_projection): ACP has no
      subagent notification, so a tool call that starts one (`invoke_subagent`,
      `spawn_agent`, `Agent`, `Task`, or any call whose `_meta.subagent` is a
      map) gives `work_started` beside its `tool_started`, progress in its
      `_meta.subagent` gives `work_updated`, and its end gives `work_done`,
      completed or failed with its output as the summary. A turn that ends
      stops the ones still running in the foreground. A harness module may
      read the call its own way (`subagent_call/2`) and take update variants
      this client does not know (`subagent_update/3`); the variants
      `subagent_started`, `subagent_progress` and `subagent_completed`
      project the same events, for an agent that sends them some day.
      A call the harness module marks `async_launch?` (agy's
      `invoke_subagent`) only launches its subagent: its completed end with
      no output leaves the subagent running, and the turn's end finishes it,
      completed on end_turn and stopped otherwise. A call a subagent makes on
      the parent's stream (`subagent_child/1` names its subagent, as agy's
      `<conversation>:<call>` ids do) never reads as the parent's call: it
      counts toward its subagent's `work_updated`, and its permission request
      carries the subagent's `work_id` while that work is live. A
      conversation resolves to its launch once (a launch already naming it,
      `subagent_launch/2`, else the only unclaimed launch), is retried on its
      next 3 calls while unresolved, and once its work ends stays closed
      across turns, so its late calls give nothing. Its permission request
      reads the hook's verdict under the bare call id the hook saw.
    * MCP status: once the session opens, `ontic` and each mount go out as
      configured in an `mcp_status` event, since ACP reports no server's
      state. A harness module that hears more (Grok's
      `_x.ai/mcp/server_status`) updates them with `server_status/2`, and
      the session turns `ontic` connected when Ontic's /mcp serves it
      (`Ontic.Runtime.Session.ontic_seen/1`).
    * `session/request_permission`, answered with the offered `allow_once`
      or `reject_once` option only, never an always choice: Ontic's own
      tools at once; a run-free or gate-answered session from the gate
      (`Ontic.Runtime.Gate.answer/2`) at once, or, the first time the
      harness asks about a call, from the verdict its own hook's gate check
      recorded for it; an ask-first session through the gate's ask hold, and
      then the owner (ontic.runtime.floor.ask_once_only).
    * `session/cancel`, which also answers every waiting permission request
      as cancelled, and `session/close` when the agent advertised close.

  Requests carry ids no other request in the process used, and each
  response resolves only the pending request with its id. A request the
  agent sends that the client does not handle gets a method-not-found error,
  so the agent never waits on it.

  A harness module implements the callbacks below for what differs: the
  session parameters (MCP servers, the system prompt), how a tool call reads,
  the config to set and the errors it knows.
  """

  require Logger

  alias Ontic.Activity
  alias Ontic.Harness.ACP.MadeUp
  alias Ontic.Harness.{Command, Event, Subagent}
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.{Normalize, Rows}
  alias Ontic.Runtime.Launch

  @protocol 1
  @summary_max 200
  @output_cap 64 * 1024
  @handshake_wait 30_000
  @login ~r/Authentication required|not logged in|login expired/i
  @quota ~r/quota|rate[ _-]?limit|RESOURCE_EXHAUSTED|too many requests|usage limit|limit (?:reached|exceeded)|out of credits|credits? (?:exhausted|exceeded)|(?:HTTP|status)[: ]+429/i
  @context_exhausted ~r/context[_ ]?(?:length|window|limit)s?[_ ]?(?:exceeded|reached|full|exhausted)|exceeds? (?:the )?(?:maximum )?context|maximum context length|prompt is too long|input is too long|too many tokens|contextWindowExceeded/i

  # The table where Ontic.Runtime.Gate.Rows keeps the gate's verdict for
  # each tool-use id, under {:check, session_id, tool_use_id}.
  @gate_checks :ontic_gate

  @typedoc "A tool call as Ontic reads it: what the thread shows and what the gate checks."
  @type tool :: %{
          required(:call_id) => String.t(),
          required(:name) => String.t(),
          required(:kind) => atom(),
          required(:summary) => String.t(),
          required(:server) => String.t() | nil,
          required(:gate) => %{tool: String.t(), input: map()},
          optional(:path) => String.t(),
          optional(:guessed?) => boolean(),
          optional(:nameless?) => boolean()
        }

  @doc "Params of `session/new` (with `:new`), `session/resume` or `session/load`, sessionId aside."
  @callback open_params(:new | :resume | :load, t()) :: map()
  @doc "The tool call of a `tool_call` update or a permission request."
  @callback tool(tool_call :: map(), t()) :: tool()
  @doc "Where the harness stores conversation `id`, for the session's pointer."
  @callback store(id :: String.t(), t()) :: String.t() | nil
  @doc "Config options to set once the session opens, from the open method's result."
  @callback configure(result :: map(), t()) :: [{String.t(), term()}]
  @doc "Events to emit once the session opens, such as a notice."
  @callback opened(t()) :: [Event.t()]
  @doc "A harness error this client does not know: `{:quota, reset_at, detail}` or nil."
  @callback failure(error :: map(), t()) :: {:quota, DateTime.t() | nil, String.t()} | nil
  @doc """
  Why the turn that just ended well said nothing, or nothing after its last
  call, when the harness left the reason somewhere else: `{:quota, reset_at, detail}`,
  `{:error, text}`, or nil when it is not known.
  """
  @callback silence(t()) ::
              {:quota, DateTime.t() | nil, String.t()} | {:error, String.t()} | nil
  @doc """
  The subagent a `tool_call` update starts, as `work_started` names it, or
  nil for a call that starts none. Without it, `subagent/2` decides.
  """
  @callback subagent_call(update :: map(), tool()) :: map() | nil
  @doc "Events for an update variant this client does not know, or :unhandled."
  @callback subagent_update(variant :: String.t(), update :: map(), t()) ::
              {[Event.t()], [iodata()], t()} | :unhandled
  @doc """
  The subagent conversation a tool call id names, for a call a subagent
  makes on the parent's stream, or nil for the parent's own call.
  """
  @callback subagent_child(call_id :: String.t()) :: String.t() | nil
  @doc "The id of the call that launched subagent conversation `id`, from the harness's store, or nil."
  @callback subagent_launch(id :: String.t(), t()) :: String.t() | nil
  @doc """
  What a call sets going beside the turn, as `job_started` carries it:
  `{:now, job}` for a timer or loop, `{:left, job}` for a command that is a
  background one once the agent goes on while it runs, or nil. `daemon?` marks
  one that outlives its turn.
  """
  @callback own_job(tool_call :: map(), tool()) :: {:now | :left, map()} | nil
  @doc """
  Whether the harness stopped the reply `text` and tries again. Asked when the
  next step's text follows with no call between.
  """
  @callback stopped_reply?(text :: String.t(), t()) :: boolean()
  @optional_callbacks stopped_reply?: 2,
                      configure: 2,
                      opened: 1,
                      failure: 2,
                      silence: 1,
                      subagent_call: 2,
                      subagent_update: 3,
                      subagent_child: 1,
                      subagent_launch: 2,
                      own_job: 2

  # The bearer and the instructions never reach a log line through inspect.
  @derive {Inspect, only: [:harness, :session, :acp_id, :phase, :mode]}
  defstruct [
    :agent,
    :harness,
    :session,
    :cwd,
    :home,
    :model,
    :token,
    :resume_id,
    :acp_id,
    :prompt,
    :waiting,
    :message,
    :step,
    :thinking,
    text: "",
    held: "",
    made_up?: false,
    bad: %{made_up?: false, stopped: 0},
    gate: Ontic.Runtime.Gate,
    instructions: "",
    mode: :ask,
    mounts: ["ontic"],
    mcpd_mounts: [],
    foreign: [],
    own: nil,
    watch_own?: false,
    asked_own: MapSet.new(),
    next: 1,
    pending: %{},
    caps: %{},
    info: %{},
    phase: :initializing,
    replay?: false,
    asks: %{},
    answered: MapSet.new(),
    turn: 0,
    count: 0,
    said?: false,
    prompted_at: nil,
    tools: %{},
    finished: MapSet.new(),
    work: %{},
    children: %{},
    launched: [],
    left: %{},
    jobs: %{},
    tokens?: false,
    turn_usage: %{},
    cancelling: false,
    configuring: 0,
    servers: %{},
    extra: %{}
  ]

  @type t :: %__MODULE__{}

  @doc "How long a session waits for an ACP harness's handshake to report `session_started`."
  @spec handshake_wait_ms() :: pos_integer()
  def handshake_wait_ms, do: @handshake_wait

  @doc "The protocol version this client speaks."
  @spec protocol_version() :: pos_integer()
  def protocol_version, do: @protocol

  @doc "The clientInfo every initialize carries: name \"ontic\" and the release's version."
  @spec client_info() :: map()
  def client_info,
    do: %{
      "name" => "ontic",
      "title" => "Ontic",
      "version" => to_string(Application.spec(:ontic, :vsn))
    }

  @doc "The `initialize` request this client writes first, as a map."
  @spec initialize_request(pos_integer()) :: map()
  def initialize_request(id \\ 1) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => @protocol,
        "clientCapabilities" => %{
          "fs" => %{"readTextFile" => false, "writeTextFile" => false},
          "terminal" => false
        },
        "clientInfo" => client_info()
      }
    }
  end

  ## Start

  @doc """
  The state for `launch` on harness module `agent`, and the `initialize`
  line to write. Options: `:harness`, `:gate` (default
  `Ontic.Runtime.Gate`), `:home` (the harness's home, for the pointer),
  `:mode` (the permission the session runs in, default the launch's) and
  `:extra` (the harness module's own data).
  """
  @spec start(module(), Launch.t(), keyword()) :: {[iodata()], t()}
  def start(agent, %Launch{} = launch, opts \\ []) do
    env = for {k, v} <- launch.env, is_binary(v), into: %{}, do: {k, v}
    mcpd = Enum.uniq(launch.mcpd_mounts || []) -- ["ontic"]

    state = %__MODULE__{
      agent: agent,
      harness: Keyword.get(opts, :harness, launch.harness),
      session: launch.session_id,
      cwd: launch.cwd,
      home: Keyword.get(opts, :home),
      model: launch.model,
      token: env["ONTIC_MCP_TOKEN"],
      resume_id: launch.resume_id,
      gate: Keyword.get(opts, :gate, Ontic.Runtime.Gate),
      instructions: launch.instructions || "",
      mode: Keyword.get(opts, :mode, mode(launch.permission)),
      mounts: ["ontic" | mcpd],
      mcpd_mounts: mcpd,
      extra: Keyword.get(opts, :extra, %{})
    }

    state = own(state, launch.own_servers)

    {line, state} = request(state, "initialize", initialize_request()["params"], nil)
    {[line], state}
  end

  # The servers the program has set up itself, which the gate asks about, and those of the
  # project, whose calls it denies (`Ontic.OwnServers`).
  defp own(state, %{on?: true, servers: servers, project: project}),
    do: %{state | own: servers, foreign: project, watch_own?: true}

  defp own(state, _off), do: state

  defp mode(:run_free), do: :run_free
  defp mode(:gate_answered), do: :gate_answered
  defp mode(_ask), do: :ask

  ## Capabilities

  @doc """
  What an initialize reply advertises: protocol version, load, resume,
  close and the agent's name and version.
  """
  @spec capabilities(map()) :: map()
  def capabilities(result) do
    agent = result["agentCapabilities"] || %{}
    session = agent["sessionCapabilities"] || %{}

    %{
      protocol: result["protocolVersion"],
      load: agent["loadSession"] == true or Map.has_key?(session, "load"),
      resume: Map.has_key?(session, "resume"),
      close: Map.has_key?(session, "close"),
      agent: get_in(result, ["agentInfo", "name"]),
      version: get_in(result, ["agentInfo", "version"])
    }
  end

  @doc """
  The capabilities the last initialize reply from `harness` advertised in
  this node, or `default` before any. `resumable?/1` of an ACP harness
  reads them, since a session's pointer does not keep them.
  """
  @spec last_capabilities(atom(), map()) :: map()
  def last_capabilities(harness, default),
    do: :persistent_term.get({__MODULE__, :caps, harness}, default)

  defp remember(harness, caps) do
    if :persistent_term.get({__MODULE__, :caps, harness}, nil) != caps,
      do: :persistent_term.put({__MODULE__, :caps, harness}, caps)
  end

  @doc "Whether `caps` let a session resume by id: resume or load advertised."
  @spec resumes?(map()) :: boolean()
  def resumes?(caps), do: caps[:resume] == true or caps[:load] == true

  ## Lines

  @doc "Handles one line the agent wrote: `{events, lines to write, state}`."
  @spec handle_line(binary(), t()) :: {[Event.t()], [iodata()], t()}
  def handle_line(line, state) do
    case Jason.decode(line) do
      {:ok, %{"method" => method, "id" => id} = msg} ->
        agent_request(method, id, params(msg), state)

      {:ok, %{"method" => method} = msg} ->
        notification(method, params(msg), state)

      {:ok, %{"id" => id} = msg} when is_map_key(msg, "result") or is_map_key(msg, "error") ->
        response(id, msg, state)

      _other ->
        {[], [], state}
    end
  end

  defp params(%{"params" => %{} = params}), do: params
  defp params(_msg), do: %{}

  ## Responses

  defp response(id, msg, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {[], [], state}

      {{method, info}, pending} ->
        on_response(method, info, msg, %{state | pending: pending})
    end
  end

  @doc """
  The catalog entries of a `session/new` reply's config options
  (ontic.harness.acp.req.models_catalog): each value of the `model` option
  with its name as the label, and the levels of the effort option
  (`thought_level` on Antigravity, `reasoning_effort` on Grok), lowest
  first, for every model. With `default?` the effort option's current
  value is each model's default effort: a fresh `session/new` reports the
  agent's own default there, while a resumed session reports the level it
  last ran at, so a resume or load passes false.
  """
  @spec model_entries(list() | nil, boolean()) :: [Ontic.Harness.Models.entry()]
  def model_entries(options, default? \\ true)

  def model_entries(options, default?) when is_list(options) do
    values = fn id ->
      for %{"id" => ^id, "options" => list} <- options,
          %{"value" => value} = option <- List.wrap(list),
          is_binary(value),
          do: {value, option["name"]}
    end

    efforts =
      for {level, _name} <- values.("thought_level") ++ values.("reasoning_effort"),
          do: level

    efforts = Enum.filter(Ontic.Harness.Models.levels(), &(&1 in efforts))

    default =
      default? &&
        Enum.find_value(options, fn
          %{"id" => id, "currentValue" => level}
          when id in ["thought_level", "reasoning_effort"] ->
            level

          _other ->
            nil
        end)

    for {id, name} <- values.("model") do
      Ontic.Harness.Models.Catalog.entry(%{
        id: id,
        label: name,
        efforts: efforts,
        default_effort: default || nil
      })
    end
  end

  def model_entries(_options, _default?), do: []

  defp on_response("initialize", _info, %{"result" => %{} = result}, state) do
    caps = capabilities(result)
    state = %{state | caps: caps, info: %{"version" => caps.version}}

    if caps.protocol == @protocol do
      remember(state.harness, Map.delete(caps, :version))
      open(state)
    else
      fail(
        state,
        :error,
        "#{label(state)} answered initialize with protocol version #{inspect(caps.protocol)}; Ontic speaks #{@protocol}."
      )
    end
  end

  defp on_response("initialize", _info, %{"error" => error}, state),
    do: fail(state, :error, "#{label(state)} refused initialize: #{message(error)}")

  defp on_response("session/" <> kind, _info, %{"result" => result}, state)
       when kind in ["new", "resume", "load"] do
    id = (is_map(result) && result["sessionId"]) || state.resume_id
    state = %{state | acp_id: id, replay?: false}

    started =
      {:session_started,
       %{
         harness_session_id: id,
         model: state.model,
         version: state.info["version"],
         store: state.agent.store(id, state),
         home: state.home,
         mcp: %{servers: state.mounts, foreign: state.foreign}
       }}

    opened =
      if function_exported?(state.agent, :opened, 1), do: state.agent.opened(state), else: []

    opened =
      case is_map(result) && model_entries(result["configOptions"], kind == "new") do
        [_ | _] = entries ->
          opened ++ [{:models, %{entries: entries, keep_defaults: kind != "new"}}]

        _ ->
          opened
      end

    config =
      if function_exported?(state.agent, :configure, 2),
        do: state.agent.configure(if(is_map(result), do: result, else: %{}), state),
        else: []

    {lines, state} =
      Enum.reduce(config, {[], state}, fn {config_id, value}, {lines, state} ->
        params = %{"sessionId" => id, "configId" => config_id, "value" => value}
        {line, state} = request(state, "session/set_config_option", params, {config_id, value})
        {[line | lines], %{state | configuring: state.configuring + 1}}
      end)

    state = %{state | phase: :configuring}
    {events, more, state} = maybe_ready(state)

    {status, state} =
      server_status(
        state,
        for(name <- state.mounts, do: %{name: name, status: :configured}) ++
          Enum.map(state.own || [], &own_status/1),
        :seed
      )

    {[started, status | opened] ++ events, Enum.reverse(lines) ++ more, state}
  end

  defp on_response("session/" <> kind, _info, %{"error" => error}, state)
       when kind in ["new", "resume", "load"] do
    state = %{state | replay?: false}

    case code(error) do
      -32000 ->
        fail(state, :login_expired, "#{label(state)}'s login expired: #{message(error)}")

      _other ->
        fail(state, :error, "#{label(state)} could not open the session: #{message(error)}")
    end
  end

  defp on_response("session/set_config_option", {config_id, value}, msg, state) do
    notice =
      case msg do
        %{"error" => error} ->
          [
            {:notice,
             %{
               text:
                 "#{label(state)} did not take #{config_id} #{inspect(value)} (#{message(error)}), so the session runs on its default."
             }}
          ]

        _ok ->
          []
      end

    {events, lines, state} = maybe_ready(%{state | configuring: state.configuring - 1})
    {notice ++ events, lines, state}
  end

  defp on_response("session/prompt", _info, %{"result" => result}, state) do
    {closing, state} = close_message(state)
    counted = if state.tokens?, do: %{}, else: tokens(result["usage"])
    used = result["usage"]["modelUsage"]
    counted = if counted == %{}, do: counted, else: Map.put(counted, :parts, parts(used))
    usage = [usage(counted, used, state)]
    stop = if state.cancelling, do: :cancelled, else: stop(result["stopReason"])
    ending = turn_ending(stop, state)
    {jobs, state} = end_jobs(state, stop)

    {closing ++ usage ++ stop_work(state, stop) ++ jobs ++ went_bad(state) ++ ending, [],
     end_turn(state)}
  end

  defp on_response("session/prompt", _info, %{"error" => error}, state) do
    {closing, state} = close_message(state)
    {jobs, state} = end_jobs(state, :error)

    {closing ++
       stop_work(state, :error) ++ jobs ++ went_bad(state) ++ prompt_failure(error, state), [],
     end_turn(state)}
  end

  defp on_response(_method, _info, _msg, state), do: {[], [], state}

  # The harness keeps made-up messages in its history and answers them on later
  # turns, and a session whose replies it keeps stopping rarely recovers.
  defp went_bad(%{bad: %{made_up?: true}} = state) do
    hand_off(
      "#{label(state)} made up messages in this turn, and it reads them again on the next ones. A fresh session leaves them out."
    )
  end

  defp went_bad(%{bad: %{stopped: count}} = state) when count > 1 do
    hand_off(
      "#{label(state)} stopped #{count} replies halfway in this turn. A fresh session may go better."
    )
  end

  defp went_bad(_state), do: []

  defp hand_off(text), do: [{:notice, %{text: text, severity: :info, hand_off?: true}}]

  # A harness can answer end_turn to a turn that failed and keep the error to
  # itself, so a turn that ends with no text after its last call asks its
  # module for the reason.
  defp turn_ending(:end_turn, %{said?: false} = state) do
    case function_exported?(state.agent, :silence, 1) && state.agent.silence(state) do
      {:quota, reset_at, detail} ->
        [{:turn_failed, %{reason: :quota, reset_at: reset_at, detail: detail}}]

      {:error, text} ->
        [
          {:notice, %{text: "#{label(state)} ended the turn with an error: #{text}"}},
          {:turn_done, %{stop: :turn_error}}
        ]

      _not_known ->
        [{:turn_done, %{stop: :end_turn}}]
    end
  end

  defp turn_ending(stop, _state), do: [{:turn_done, %{stop: stop}}]

  defp maybe_ready(%{phase: :configuring, configuring: 0} = state) do
    state = %{state | phase: :ready}

    case state.waiting do
      nil ->
        {[], [], state}

      :cancelled ->
        {stop_work(state, :cancelled) ++ [{:turn_done, %{stop: :cancelled, prompt_sent?: false}}],
         [], end_turn(%{state | waiting: nil})}

      prompt ->
        {line, state} = write_prompt(prompt, %{state | waiting: nil})
        {[], [line], state}
    end
  end

  defp maybe_ready(state), do: {[], [], state}

  # A failure before or while the session opens ends it: with no turn
  # running, the session's core takes turn_failed as the session's end.
  defp fail(state, reason, detail) do
    {[{:turn_failed, %{reason: reason, reset_at: nil, detail: detail}}], [],
     %{state | phase: :failed, waiting: nil}}
  end

  defp prompt_failure(error, state) do
    if code(error) == -32000 do
      [
        {:turn_failed,
         %{
           reason: :login_expired,
           reset_at: nil,
           detail: "#{label(state)}'s login expired: #{message(error)}"
         }}
      ]
    else
      case function_exported?(state.agent, :failure, 2) && state.agent.failure(error, state) do
        {:quota, reset_at, detail} ->
          [{:turn_failed, %{reason: :quota, reset_at: reset_at, detail: detail}}]

        _other when state.cancelling ->
          [{:turn_done, %{stop: :cancelled}}]

        _other ->
          stop = error_stop(error)

          Logger.warning(
            "acp turn error: harness=#{state.harness} session=#{state.session} stop=#{stop} error=#{inspect(error)}"
          )

          [
            {:notice, %{text: "#{label(state)} ended the turn with an error: #{message(error)}"}},
            {:turn_done, %{stop: stop}}
          ]
      end
    end
  end

  defp error_stop(error) do
    said =
      [error["message"] || inspect(error), error_data(error["data"])]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" ")

    if Regex.match?(@context_exhausted, said), do: :context_exhausted, else: :turn_error
  end

  defp error_data(nil), do: ""
  defp error_data(text) when is_binary(text), do: text
  defp error_data(data), do: Jason.encode!(data)

  defp stop("max_tokens"), do: :max_tokens
  defp stop("max_turn_requests"), do: :max_turn_requests
  defp stop("refusal"), do: :refusal
  defp stop("cancelled"), do: :cancelled
  defp stop(_end_turn), do: :end_turn

  defp end_turn(state) do
    # Keep verdicts for the runtime cross-check until the prompt ends.
    :ets.match_delete(@gate_checks, {{:check, state.session, :_}, :_})
    work = for {key, %{background?: true} = w} <- state.work, into: %{}, do: {key, w}
    live = MapSet.new(work, fn {_key, w} -> w.work_id end)

    state = no_message(state)

    %{
      state
      | prompt: nil,
        cancelling: false,
        tokens?: false,
        turn_usage: %{},
        thinking: nil,
        answered: MapSet.new(),
        tools: %{},
        left: %{},
        finished: MapSet.new(),
        work: work,
        children: Map.new(state.children, fn {id, child} -> {id, carried(child, live)} end),
        launched: Enum.filter(state.launched, &Map.has_key?(work, &1))
    }
  end

  # A conversation stays known across turns, so a late call from one whose
  # work ended is dropped and never claims a later turn's launch.
  defp carried(%{work_id: id} = child, live) when is_binary(id),
    do: if(MapSet.member?(live, id), do: child, else: :closed)

  defp carried(_pending_or_closed, _live), do: :closed

  # The foreground subagents a turn's end leaves running stop with it. One a
  # call only launched ran on its own, so a turn that ends well completes it.
  defp stop_work(state, stop) do
    for {_key, %{background?: false, work_id: id} = work} <- state.work do
      status = if work[:async?] == true and stop == :end_turn, do: :completed, else: :stopped
      {:work_done, %{work_id: id, status: status}}
    end
  end

  ## Opening the session

  defp open(state) do
    caps = state.caps

    {method, kind} =
      cond do
        state.resume_id && caps.resume -> {"session/resume", :resume}
        state.resume_id && caps.load -> {"session/load", :load}
        true -> {"session/new", :new}
      end

    params = state.agent.open_params(kind, state)
    params = if kind == :new, do: params, else: Map.put(params, "sessionId", state.resume_id)
    state = if kind == :new, do: %{state | resume_id: nil}, else: state
    {line, state} = request(state, method, params, kind)
    {[], [line], %{state | phase: :opening, replay?: kind == :load}}
  end

  ## Requests the agent sends

  defp agent_request("session/request_permission", id, params, state),
    do: permission(id, params, state)

  defp agent_request(method, id, _params, state) do
    error = %{"code" => -32601, "message" => "Ontic does not handle #{method}"}
    {[], [line(%{"jsonrpc" => "2.0", "id" => id, "error" => error})], state}
  end

  defp permission(id, params, state) do
    options = params["options"] || []
    tool = state.agent.tool(params["toolCall"] || %{}, state)
    {work_id, resolved, state} = child_work(tool.call_id, state)
    {foreign_events, state} = foreign(tool, state)
    foreign_events = resolved ++ foreign_events
    first? = not MapSet.member?(state.answered, tool.call_id)
    state = %{state | answered: MapSet.put(state.answered, tool.call_id)}
    state = if watched?(tool, state), do: asked_own(tool.call_id, state), else: state

    call =
      name_own(
        tool,
        %{
          request_id: id,
          tool: tool.gate.tool,
          input: tool.gate.input,
          tool_use_id: tool.call_id,
          server: tool.server
        },
        first?,
        state
      )

    cond do
      tool.server == "ontic" ->
        {foreign_events, [select(id, options, :allow)], state}

      foreign?(tool.server, state) or state.mode in [:run_free, :gate_answered] ->
        decision = if gate_answer(call, first?, state) == :allow, do: :allow, else: :reject
        {foreign_events, [select(id, options, decision)], state}

      true ->
        case gate_ask(call, state) do
          :ask ->
            event =
              {:approval_requested,
               %{
                 request_id: id,
                 call_id: tool.call_id,
                 tool: tool.name,
                 input_summary: tool.summary
               }
               |> with_work(work_id)}

            {foreign_events ++ [event], [], %{state | asks: Map.put(state.asks, id, options)}}

          verdict ->
            decision = if verdict == :allow, do: :allow, else: :reject
            {foreign_events, [select(id, options, decision)], state}
        end
    end
  end

  # With the program's own servers on, the gate goes by the server's exact name. It reads
  # what the harness's own hook recorded for the very same call itself, so the call carries
  # the id that hook saw. A repeated request gets a check of its own. A name Ontic only read
  # out of the tool's proves no source.
  defp name_own(tool, call, first?, %{own: own} = state) when is_list(own) do
    if foreign?(call.server, state) do
      source = Enum.find_value(own, &(&1.name == call.server && &1.source))
      source = if tool[:guessed?], do: nil, else: source
      id = if first?, do: hook_id(call.tool_use_id, state)

      Map.merge(call, %{
        tool_use_id: id,
        mcp_server: %{"name" => call.server, "source" => source}
      })
    else
      call
    end
  end

  defp name_own(_tool, call, _first?, _state), do: call

  # A gate that cannot answer denies: the floor fails closed.
  defp gate_answer(%{mcp_server: _own} = call, _first?, state) do
    state.gate.answer(call, gate_context(state))
  rescue
    _error -> {:deny, "Ontic's gate could not check this call, so it did not run."}
  end

  defp gate_answer(call, first?, state) do
    (first? && hooked(call, state)) || state.gate.answer(call, gate_context(state))
  rescue
    _error -> {:deny, "Ontic's gate could not check this call, so it did not run."}
  end

  # The verdict of the check the harness's own hook made through POST /gate
  # before the harness asked. agy asks once its hook let a call through, and
  # also when the hook timed out or failed after the gate had answered it. A
  # second check would find an allowance the owner approved already spent and
  # open a second hold, so a recorded allow allows, unless the call as Ontic
  # reads it is denied (agy's eager name for an mcpd write), and a recorded
  # hold or deny rejects. Only the first request for a tool-use id in a turn
  # reads the record. A repeated request or an id reused on a later turn
  # needs a fresh check. nil when the gate recorded nothing for the id.
  defp hooked(%{tool_use_id: id} = call, state) when is_binary(id) and id != "" do
    with :allow <- recorded(state.session, hook_id(id, state)),
         %{} = row <- Rows.get(state.session) do
      case call |> Map.put(:cwd, state.cwd) |> Normalize.call(row) |> Gate.classify(row) do
        {:deny, _reason} = deny -> deny
        _allowed_or_approved -> :allow
      end
    else
      verdict when verdict in [:hold, :deny] ->
        {:deny,
         "Ontic's gate held or denied this call when the hook checked it, so it did not run."}

      _unchecked ->
        nil
    end
  end

  defp hooked(_call, _state), do: nil

  defp recorded(session, id) do
    case :ets.lookup(@gate_checks, {:check, session, id}) do
      [{_key, verdict}] -> verdict
      [] -> nil
    end
  end

  defp gate_ask(call, state) do
    if function_exported?(state.gate, :ask, 2) do
      case state.gate.ask(call, %{gate_context(state) | cwd: stands(call, state)}) do
        :allow -> :allow
        {:deny, _reason} = deny -> deny
        _ask -> :ask
      end
    else
      :ask
    end
  end

  # agy runs each command in a new shell in the session's folder (checked with agy itself on
  # 2027-01-02). Grok's hook names the folder, and its permission request does not.
  defp stands(_call, %{harness: :antigravity, cwd: cwd}), do: cwd
  defp stands(call, state), do: Rows.cwd(state.session, hook_id(call.tool_use_id, state))

  defp gate_context(state) do
    %{
      session_id: state.session,
      cwd: state.cwd,
      mounts: state.mounts,
      foreign: state.foreign,
      mode: state.mode,
      # The protocol's reject has no room for a reason.
      mute?: true
    }
  end

  # Only allow_once or reject_once is ever selected. With no allow_once on
  # offer the call is rejected, and with no reject_once either it is
  # cancelled.
  defp select(id, options, decision) do
    kinds = if decision == :allow, do: ["allow_once", "reject_once"], else: ["reject_once"]

    outcome =
      Enum.find_value(kinds, %{"outcome" => "cancelled"}, fn kind ->
        case Enum.find(options, &(&1["kind"] == kind)) do
          %{"optionId" => option} -> %{"outcome" => "selected", "optionId" => option}
          _ -> nil
        end
      end)

    line(%{"jsonrpc" => "2.0", "id" => id, "result" => %{"outcome" => outcome}})
  end

  defp cancelled(id),
    do:
      line(%{
        "jsonrpc" => "2.0",
        "id" => id,
        "result" => %{"outcome" => %{"outcome" => "cancelled"}}
      })

  ## Notifications

  defp notification("session/update", _params, %{replay?: true} = state), do: {[], [], state}

  defp notification("session/update", %{"sessionId" => id}, state) when id != state.acp_id,
    do: {[], [], state}

  defp notification("session/update", %{"update" => %{} = update}, state),
    do: update(update["sessionUpdate"], update, state)

  defp notification(_method, _params, state), do: {[], [], state}

  defp update(
         "agent_message_chunk",
         %{"content" => %{"type" => "text", "text" => text}} = update,
         state
       )
       when is_binary(text) do
    {ended, state} = next_step(update["messageId"], state)
    {thinking, state} = thinking_off(state)
    {left, state} = left_running(state, fn _job -> true end)
    {id, state} = message_id(state)
    {said, state} = said(id, text, %{state | step: update["messageId"]})
    {ended ++ thinking ++ left ++ said, [], state}
  end

  defp update("agent_thought_chunk", update, state) do
    {ended, state} = next_step(update["messageId"], state)
    {id, state} = message_id(state)
    start = if state.thinking, do: [], else: [{:thinking, %{message_id: id, on: true}}]

    delta =
      case update["content"] do
        %{"type" => "text", "text" => text} when is_binary(text) and text != "" ->
          [{:thinking_delta, %{message_id: id, text: text}}]

        _ ->
          []
      end

    {ended ++ start ++ delta, [], %{state | thinking: id}}
  end

  defp update(variant, %{"toolCallId" => call_id} = update, state)
       when variant in ["tool_call", "tool_call_update"] and is_binary(call_id) do
    {events, lines, state} =
      case child_of(call_id, state) do
        nil -> parent_call(variant, call_id, update, state)
        conversation -> child_call(variant, conversation, call_id, update, state)
      end

    {unasked, state} = unasked(call_id, update, state)
    {events ++ unasked, lines, state}
  end

  defp update("usage_update", update, state) do
    usage = tokens(update)
    {fill, state} = fill(update, state)
    state = if usage == %{}, do: state, else: %{state | tokens?: true}
    {[usage(usage, nil, state) | fill], [], state}
  end

  defp update("available_commands_update", %{"availableCommands" => commands}, state)
       when is_list(commands),
       do: {[{:commands, %{entries: commands}}], [], state}

  defp update("plan", update, state) do
    case Activity.plan_steps(update) do
      nil -> {[], [], state}
      steps -> {[{:plan, %{steps: steps}}], [], state}
    end
  end

  defp update(variant, update, state), do: hook(variant, update, state)

  ## Calls to the program's own servers that never asked

  # A call starts before the harness asks about it, so only one that completed is judged.
  # Ontic answers each request from the gate, so one the gate let through by itself has asked
  # too. A subagent's calls count the same (ontic.runtime.own_servers.unasked).
  defp unasked(call_id, %{"status" => "completed"} = update, %{watch_own?: true} = state) do
    tool = state.agent.tool(update, state)

    if watched?(tool, state) and not MapSet.member?(state.asked_own, call_id) and
         not Rows.checked?(state.session, hook_id(call_id, state)),
       do:
         {[{:unasked_call, %{call_id: call_id, name: called(tool)}}], asked_own(call_id, state)},
       else: {[], state}
  end

  defp unasked(_call_id, _update, state), do: {[], state}

  # As the owner reads it on a hold's card.
  defp called(%{server: server, gate: %{tool: tool}}) do
    prefix = "mcp__" <> Normalize.mcp_name(server) <> "__"
    "#{String.replace_prefix(tool, prefix, "")} on #{server}"
  end

  # Still so after the servers were dropped: a call that runs then shows that the hook does not
  # hold.
  defp watched?(tool, state), do: state.watch_own? and foreign?(tool.server, state)

  # Kept across turns: a subagent's call can end in a later one than it asked in.
  defp asked_own(call_id, state),
    do: %{state | asked_own: MapSet.put(state.asked_own, call_id)}

  defp parent_call("tool_call", call_id, update, state) do
    if Map.has_key?(state.tools, call_id) do
      parent_call("tool_call_update", call_id, update, state)
    else
      {closing, state} = close_message(state)
      tool = state.agent.tool(update, state)
      {foreign_events, state} = foreign(tool, state)

      started =
        Map.take(tool, [:call_id, :name, :kind, :summary, :path])
        |> Map.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.put(:input, tool.gate.input)

      # Text before a call is no answer to it.
      state = %{state | tools: Map.put(state.tools, call_id, tool.name), said?: false}
      {work, state} = work_started(update, tool, state)
      {job, state} = own_work(update, tool, state)
      {done, [], state} = finished(update, state)

      {closing ++ foreign_events ++ [{:tool_started, started}] ++ work ++ job ++ done, [], state}
    end
  end

  # A command or timer that outlived its turn ends.
  defp parent_call("tool_call_update", call_id, update, state)
       when is_map_key(state.jobs, call_id) and not is_map_key(state.tools, call_id) do
    {[_told | done], lines, state} = finished_late(update, state)
    {done, lines, state}
  end

  defp parent_call("tool_call_update", call_id, update, state)
       when is_map_key(state.tools, call_id) do
    {done, lines, state} = finished(update, state)
    {work_progress(call_id, update, state) ++ done, lines, state}
  end

  defp parent_call(variant, _call_id, update, state), do: hook(variant, update, state)

  defp finished_late(update, state) do
    case finished(update, state) do
      {[], lines, state} -> {[nil], lines, state}
      done -> done
    end
  end

  ## Commands, timers and loops of the program's own

  # What a call sets going: a job at once, such as a timer, or one it only
  # is when the agent goes on while the call is still open.
  defp own_work(update, tool, state) do
    job = function_exported?(state.agent, :own_job, 2) && state.agent.own_job(update, tool)

    case job do
      {:now, job} -> start_job(tool.call_id, job, state)
      {:left, job} -> {[], put_in(state.left[tool.call_id], job)}
      _none -> {[], state}
    end
  end

  defp start_job(call_id, job, state) do
    {daemon?, job} = Map.pop(job, :daemon?, false)
    job = Map.merge(job, %{job_id: call_id, call_id: call_id})
    state = %{state | jobs: Map.put(state.jobs, call_id, daemon?)}
    {[{:job_started, job}], %{state | left: Map.delete(state.left, call_id)}}
  end

  # The agent goes on, or its turn ends, while these calls are open: they run
  # in the background.
  defp left_running(state, which?) do
    Enum.flat_map_reduce(state.left, state, fn {call_id, job}, state ->
      if which?.(job), do: start_job(call_id, job, state), else: {[], state}
    end)
  end

  defp job_done(call_id, status, output, state) do
    state = %{state | left: Map.delete(state.left, call_id)}

    if Map.has_key?(state.jobs, call_id) do
      done = %{job_id: call_id, status: status, output: output}
      {[{:job_done, done}], %{state | jobs: Map.delete(state.jobs, call_id)}}
    else
      {[], state}
    end
  end

  # A turn that ends well leaves what the program keeps running, such as a
  # server. Any other end takes it along.
  defp end_jobs(state, :end_turn), do: left_running(state, &(&1[:daemon?] == true))

  defp end_jobs(state, _stopped) do
    done = for {id, _daemon?} <- state.jobs, do: {:job_done, %{job_id: id, status: :stopped}}
    {done, %{state | jobs: %{}}}
  end

  defp hook(variant, update, state) do
    hook =
      if function_exported?(state.agent, :subagent_update, 3),
        do: state.agent.subagent_update(variant, update, state),
        else: :unhandled

    case hook do
      :unhandled -> native(variant, update, state)
      handled -> handled
    end
  end

  ## Subagents

  @subagent_tools ~w(invoke_subagent spawn_agent Agent Task)

  @doc """
  The subagent a tool call starts, from its update and the tool as the
  harness module reads it: `%{work_id, call_id, background?}` with `name`
  and `agent_type` where the call gives them, or nil. A call starts one
  when its tool is `invoke_subagent`, `spawn_agent`, `Agent` or `Task`, or
  its `_meta.subagent` is a map. The id is the meta's `id` or
  `conversationId`, else the call's own id.
  """
  @spec subagent(map(), tool()) :: map() | nil
  def subagent(update, tool) do
    meta = subagent_meta(update)

    if tool.name in @subagent_tools or meta != nil do
      meta = meta || %{}
      input = Map.merge(map(update["rawInput"]), map(tool.gate.input))

      %{
        work_id: Enum.find_value([meta["id"], meta["conversationId"], tool.call_id], &text/1),
        call_id: tool.call_id,
        background?: input["run_in_background"] == true
      }
      |> Map.merge(Subagent.identity(meta, input, update["title"]))
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
    end
  end

  defp subagent_meta(%{"_meta" => %{"subagent" => %{} = meta}}), do: meta
  defp subagent_meta(_update), do: nil

  defp work_started(update, tool, state) do
    work =
      if function_exported?(state.agent, :subagent_call, 2),
        do: state.agent.subagent_call(update, tool),
        else: subagent(update, tool)

    case work do
      %{work_id: id} when is_binary(id) and id != "" ->
        {async?, work} = Map.pop(work, :async_launch?, false)
        work = Map.put_new(work, :background?, false)

        tracked = %{
          work_id: id,
          background?: work.background?,
          async?: async? == true,
          workflow?: Map.has_key?(work, :workflow)
        }

        # A launch whose conversation is still unknown waits for its first
        # child call to claim it.
        launched =
          if async? == true and id == tool.call_id,
            do: state.launched ++ [tool.call_id],
            else: state.launched

        {[{:work_started, work}],
         %{state | work: Map.put(state.work, tool.call_id, tracked), launched: launched}}

      _none ->
        {[], state}
    end
  end

  # A running subagent call's `_meta.subagent` progress, as work_updated.
  defp work_progress(call_id, update, state) do
    with %{work_id: id} <- state.work[call_id],
         %{} = meta <- subagent_meta(update),
         info when map_size(info) > 0 <- progress(meta) do
      [{:work_updated, Map.put(info, :work_id, id)}]
    else
      _ -> []
    end
  end

  defp progress(meta) do
    %{
      tokens: count(meta["tokens"]),
      tool_uses: count(meta["toolUses"] || meta["tool_uses"]),
      last_action: text(meta["lastTool"] || meta["last_action"] || meta["lastAction"])
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # The work_done of a finished subagent call, completed or failed, its
  # output as the summary.
  defp work_done(call_id, status, output, state) do
    case Map.pop(state.work, call_id) do
      {nil, _work} ->
        {[], state}

      {%{work_id: id}, work} ->
        done =
          %{work_id: id, status: status, summary: summary_text(output)}
          |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

        {[{:work_done, done}],
         %{state | work: work, launched: List.delete(state.launched, call_id)}}
    end
  end

  # A result that is a JSON object reads as its words, not its braces.
  defp summary_text(output) when is_binary(output) do
    text =
      case Jason.decode(output) do
        {:ok, %{} = result} ->
          Enum.find_value(~w(summary result response output message), output, &text(result[&1]))

        _other ->
          output
      end

    clip(text)
  end

  # Update variants an agent may one day send for its subagents, keyed by
  # the subagent's own id. Unknown variants produce nothing.
  defp native("subagent_started", update, state) do
    case text(update["subagentId"] || update["id"]) do
      nil ->
        {[], [], state}

      id ->
        work =
          %{
            work_id: id,
            name: text(update["name"] || update["title"]),
            agent_type: text(update["agentType"]),
            call_id: text(update["toolCallId"]),
            background?: update["background"] == true
          }
          |> Map.reject(fn {_key, value} -> is_nil(value) end)

        tracked = %{work_id: id, background?: work.background?}
        {[{:work_started, work}], [], %{state | work: Map.put(state.work, id, tracked)}}
    end
  end

  defp native("subagent_progress", update, state) do
    with id when is_binary(id) <- text(update["subagentId"] || update["id"]),
         true <- Map.has_key?(state.work, id),
         info when map_size(info) > 0 <- progress(update) do
      {[{:work_updated, Map.put(info, :work_id, id)}], [], state}
    else
      _ -> {[], [], state}
    end
  end

  defp native("subagent_completed", update, state) do
    with id when is_binary(id) <- text(update["subagentId"] || update["id"]),
         true <- Map.has_key?(state.work, id) do
      status =
        case update["status"] do
          "failed" -> :failed
          stopped when stopped in ["cancelled", "stopped"] -> :stopped
          _completed -> :completed
        end

      {events, state} = work_done(id, status, text(update["summary"]) || "", state)
      {events, [], state}
    else
      _ -> {[], [], state}
    end
  end

  defp native(_variant, _update, state), do: {[], [], state}

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp map(%{} = map), do: map
  defp map(_value), do: %{}

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_value), do: nil

  ## A subagent's own calls

  # Lookups of a conversation's launch after its first, one per later call.
  @child_retries 3
  @new_child %{
    work_id: nil,
    uses: 0,
    calls: MapSet.new(),
    last: nil,
    said: nil,
    n: nil,
    tries: 0
  }

  defp child_of(call_id, state) do
    if function_exported?(state.agent, :subagent_child, 1),
      do: state.agent.subagent_child(call_id)
  end

  # A subagent's call counts toward its subagent and never reads as the
  # parent's: no tool_started and no tool_updated. A closed conversation's
  # calls give nothing.
  defp child_call("tool_call", conversation, call_id, update, state) do
    case Map.get(state.children, conversation, @new_child) do
      :closed ->
        {[], [], state}

      child ->
        new? = not MapSet.member?(child.calls, call_id)

        child =
          if new?,
            do: %{
              child
              | uses: child.uses + 1,
                calls: MapSet.put(child.calls, call_id),
                last: state.agent.tool(update, state).name,
                said: state.agent.tool(update, state).summary
            },
            else: child

        {events, state} = settle(conversation, child, new?, state)
        {events, [], state}
    end
  end

  defp child_call(_variant, _conversation, _call_id, _update, state), do: {[], [], state}

  # The live subagent work a permission request's call belongs to, or nil,
  # with the work_updated of a conversation the request just resolved.
  defp child_work(call_id, state) do
    with conversation when is_binary(conversation) <- child_of(call_id, state),
         %{} = child <- Map.get(state.children, conversation, @new_child) do
      {events, state} = settle(conversation, child, false, state)

      case state.children[conversation] do
        %{work_id: id} when is_binary(id) -> {id, events, state}
        _pending_or_closed -> {nil, events, state}
      end
    else
      _parent_or_closed -> {nil, [], state}
    end
  end

  # Stores a conversation's child, resolving it while it is pending and
  # closing it once its work has ended. It gives work_updated when a call
  # was counted or a pending conversation's calls just found their work.
  defp settle(conversation, child, counted?, state) do
    {child, resolved?, state} = resolve(conversation, child, state)

    case child do
      %{work_id: id} when is_binary(id) ->
        if live?(id, state) do
          child = numbered(child, state)
          state = %{state | children: Map.put(state.children, conversation, child)}

          if child.n && (counted? or resolved?),
            do: {[workflow_agent(conversation, child)], state},
            else: settled(id, child, counted? or resolved?, state)
        else
          {[], %{state | children: Map.put(state.children, conversation, :closed)}}
        end

      pending_or_closed ->
        {[], %{state | children: Map.put(state.children, conversation, pending_or_closed)}}
    end
  end

  # The agents of a workflow count in the order their first calls came.
  defp numbered(%{n: nil, work_id: id} = child, state) do
    workflow? =
      Enum.any?(state.work, fn {_key, w} -> w.work_id == id and w[:workflow?] == true end)

    others =
      Enum.count(state.children, fn {_id, c} -> match?(%{work_id: ^id, n: n} when n != nil, c) end)

    if workflow?, do: %{child | n: others + 1}, else: child
  end

  defp numbered(child, _state), do: child

  defp workflow_agent(conversation, child) do
    agent =
      %{
        index: child.n,
        id: conversation,
        name: "Agent #{child.n}",
        status: :running,
        tool_uses: child.uses,
        last_action: child.said
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    {:work_updated, %{work_id: child.work_id, workflow: %{phases: [], agents: [agent]}}}
  end

  defp settled(id, child, changed?, state) do
    if changed? and child.uses > 0,
      do:
        {[{:work_updated, %{work_id: id, tool_uses: child.uses, last_action: child.last}}], state},
      else: {[], state}
  end

  defp resolve(_conversation, %{work_id: id} = child, state) when is_binary(id),
    do: {child, false, state}

  defp resolve(conversation, child, state) do
    case launch_for(conversation, state) do
      {:ok, key} ->
        {%{child | work_id: state.work[key].work_id}, true,
         %{state | launched: List.delete(state.launched, key)}}

      :unknown when child.tries < @child_retries ->
        {%{child | tries: child.tries + 1}, false, state}

      _orphan_or_given_up ->
        {:closed, false, state}
    end
  end

  # The live launch a conversation's calls count toward: one whose id
  # already names the conversation, else the one agy's store records for
  # it, else the only launch no conversation has claimed. A stored launch
  # that has ended makes the conversation an orphan of an earlier turn.
  # Several unclaimed launches are never guessed between, since parallel
  # subagents make their first calls in any order.
  defp launch_for(conversation, state) do
    named = Enum.find_value(state.work, fn {key, w} -> w.work_id == conversation && key end)
    stored = named || stored_launch(conversation, state)

    cond do
      is_map_key(state.work, stored) -> {:ok, stored}
      stored != nil -> :orphan
      match?([_], state.launched) -> {:ok, hd(state.launched)}
      state.launched == [] and workflow(state) != nil -> {:ok, workflow(state)}
      true -> :unknown
    end
  end

  # The only workflow running, whose agents name no launch.
  defp workflow(state) do
    case for {key, %{workflow?: true}} <- state.work, do: key do
      [key] -> key
      _none_or_several -> nil
    end
  end

  defp stored_launch(conversation, state) do
    if function_exported?(state.agent, :subagent_launch, 2),
      do: state.agent.subagent_launch(conversation, state)
  end

  defp live?(work_id, state), do: Enum.any?(state.work, fn {_key, w} -> w.work_id == work_id end)

  # The id a harness's hook checked a call under: a subagent's call
  # `<conversation>:<id>` reaches the hook as its bare id.
  defp hook_id(call_id, state) do
    case child_of(call_id, state) do
      nil -> call_id
      conversation -> String.replace_prefix(call_id, conversation <> ":", "")
    end
  end

  defp with_work(info, nil), do: info
  defp with_work(info, work_id), do: Map.put(info, :work_id, work_id)

  ## MCP status

  @doc """
  The `mcp_status` event for `servers` (`%{name, status}` maps, with
  `:tools` and `:error` where known) and the state that keeps them. With
  `:seed`, a server the harness already reported keeps its status.
  """
  @spec server_status(t(), [map()], :seed | :update) :: {Event.t(), t()}
  def server_status(state, servers, how \\ :update) do
    known =
      Enum.reduce(servers, state.servers, fn %{name: name} = server, acc ->
        server =
          Map.merge(
            %{tools: nil, error: nil, foreign?: name not in state.mounts},
            server
          )

        if how == :seed, do: Map.put_new(acc, name, server), else: Map.put(acc, name, server)
      end)

    list = known |> Map.values() |> Enum.sort_by(&{&1.name != "ontic", &1.name})
    {{:mcp_status, %{servers: list}}, %{state | servers: known}}
  end

  defp finished(%{"toolCallId" => call_id, "status" => status} = update, state)
       when status in ["completed", "failed"] do
    if MapSet.member?(state.finished, call_id) do
      {[], [], state}
    else
      {output, truncated?} = raw_output(update)
      status = String.to_existing_atom(status)

      event =
        {:tool_updated,
         %{
           call_id: call_id,
           status: status,
           summary: clip(output(update)),
           output: output,
           truncated?: truncated?
         }}

      {work, state} =
        if launched?(call_id, status, output, state),
          do: {[], state},
          else: work_done(call_id, status, output, state)

      {job, state} = job_done(call_id, status, output, state)
      {[event | work ++ job], [], %{state | finished: MapSet.put(state.finished, call_id)}}
    end
  end

  defp finished(_update, state), do: {[], [], state}

  # agy's invoke_subagent completes as soon as the subagent starts, with no
  # output, and the subagent runs on.
  defp launched?(call_id, :completed, "", state), do: match?(%{async?: true}, state.work[call_id])
  defp launched?(_call_id, _status, _output, _state), do: false

  # The output whole, lines kept, up to 64 KB, for the session's words and
  # its call cache: the content's text, else the text rawOutput carries (a
  # finished Grok shell or MCP call leaves its content empty or out), with
  # whether the cap cut it.
  defp raw_output(update) do
    case content_text(update) do
      "" -> update |> Map.get("rawOutput") |> raw_text() |> cap_output()
      text -> cap_output(text)
    end
  end

  # Only text blocks count, so content of diff or terminal blocks alone
  # reads empty and rawOutput speaks.
  defp content_text(%{"content" => content}) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => "content", "content" => %{"type" => "text", "text" => text}}
      when is_binary(text) ->
        text

      _block ->
        ""
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp content_text(_update), do: ""

  # rawOutput as text: a string as it is; a map's output text (a shell's
  # output_for_prompt, an MCP result's output or OkayOutput), as the
  # harness's store reads it back; any other map as JSON.
  defp raw_text(raw) when is_binary(raw), do: raw
  defp raw_text(%{"output_for_prompt" => text}) when is_binary(text), do: text
  defp raw_text(%{"output" => %{"OkayOutput" => text}}) when is_binary(text), do: text
  defp raw_text(%{"output" => text}) when is_binary(text), do: text
  defp raw_text(%{"output" => %{} = output}), do: Jason.encode!(output)
  defp raw_text(%{} = raw), do: Jason.encode!(raw)
  defp raw_text(_raw), do: ""

  defp cap_output(text) when byte_size(text) > @output_cap,
    do: {String.replace_invalid(binary_part(text, 0, @output_cap), ""), true}

  defp cap_output(text), do: {text, false}

  defp output(%{"content" => content}) when is_list(content) do
    Enum.map_join(content, " ", fn
      %{"type" => "content", "content" => %{"type" => "text", "text" => text}} -> text
      _block -> ""
    end)
  end

  defp output(%{"rawOutput" => raw}) when is_binary(raw), do: raw
  defp output(_update), do: ""

  # A server outside Ontic's and the definition's mounts is foreign: the
  # session runs on, the gate denies its tools and the thread says so once.
  defp foreign(%{server: server} = tool, state) when is_binary(server) do
    cond do
      server in state.mounts or server in state.foreign ->
        {[], state}

      is_list(state.own) and tool[:nameless?] != true ->
        unplaced(server, state)

      true ->
        state = %{state | foreign: state.foreign ++ [server]}

        {[
           {:foreign_servers, %{servers: state.foreign}},
           {:notice,
            %{text: "#{server} loaded though this agent does not mount it. Its tools are denied."}}
         ], state}
    end
  end

  defp foreign(_tool, state), do: {[], state}

  # A server of the program's own that no file told of shows from its first call on.
  defp unplaced(server, state) do
    if Enum.any?(state.own, &(&1.name == server)) do
      {[], state}
    else
      own = %{name: server, source: nil}
      {status, state} = server_status(state, [own_status(own)])
      {[status], %{state | own: state.own ++ [own]}}
    end
  end

  # An ACP agent names no tool that only reads, so none does.
  defp own_status(%{name: name, source: source}) do
    %{
      name: name,
      status: :configured,
      own?: true,
      reads: [],
      source: source,
      foreign?: false
    }
  end

  defp foreign?(server, state), do: is_binary(server) and server not in state.mounts

  ## Messages

  # The client names each message of a turn, since not every chunk carries an
  # id: a message ends where a tool call starts, the turn ends or the text of
  # another step begins.
  defp message_id(%{message: nil} = state) do
    count = state.count + 1
    id = "#{state.acp_id}:#{state.turn}:#{count}"
    {id, %{state | message: id, count: count}}
  end

  defp message_id(state), do: {state.message, state}

  # agy names the step of each chunk since 1.5.28. Text of another step right
  # after a message is a new reply, or agy's next try at one it stopped.
  defp next_step(step, %{step: open} = state)
       when is_nil(step) or is_nil(open) or step == open,
       do: {[], state}

  defp next_step(_step, %{message: id, text: text} = state) do
    if function_exported?(state.agent, :stopped_reply?, 2) and
         state.agent.stopped_reply?(text, state) do
      {thinking, state} = thinking_off(state)

      state = update_in(state.bad.stopped, &(&1 + 1))
      {thinking ++ [{:message_dropped, %{message_id: id}}], no_message(state)}
    else
      close_message(state)
    end
  end

  # agy's text says what the reply says until the model makes up messages of its
  # own (`MadeUp`). A piece that may start one waits for the next.
  defp said(id, text, %{made_up?: true} = state),
    do: {[made_up(id, text)], %{state | text: state.text <> text}}

  defp said(id, text, %{harness: :antigravity} = state) do
    before = binary_part(state.text, 0, byte_size(state.text) - byte_size(state.held))
    state = %{state | text: state.text <> text}

    case MadeUp.feed(before, state.held <> text) do
      {:said, said, held} ->
        {said_event(id, said), %{state | held: held, said?: state.said? or words?(said <> held)}}

      {:made_up, said, rest} ->
        state = put_in(state.bad.made_up?, true)

        {said_event(id, said) ++ [made_up(id, rest)],
         %{state | held: "", made_up?: true, said?: state.said? or words?(said)}}
    end
  end

  defp said(id, text, state) do
    state = %{state | said?: state.said? or words?(text), text: state.text <> text}
    {[{:text_delta, %{message_id: id, text: text}}], state}
  end

  defp said_event(_id, ""), do: []
  defp said_event(id, text), do: [{:text_delta, %{message_id: id, text: text}}]
  defp made_up(id, text), do: {:made_up_delta, %{message_id: id, text: text}}
  defp words?(text), do: String.trim(text) != ""

  defp no_message(state),
    do: %{state | message: nil, step: nil, text: "", held: "", made_up?: false}

  defp thinking_off(%{thinking: nil} = state), do: {[], state}

  defp thinking_off(%{thinking: id} = state),
    do: {[{:thinking, %{message_id: id, on: false}}], %{state | thinking: nil}}

  defp close_message(state) do
    {thinking, state} = thinking_off(state)

    case state.message do
      nil ->
        {thinking, state}

      id ->
        {thinking ++
           said_event(id, state.held) ++ [{:message_done, %{message_id: id, role: :assistant}}],
         no_message(state)}
    end
  end

  ## Commands

  @doc """
  Carries out a session's command: a prompt, the owner's answer to an ask, a
  cancel, a close or a permission mode change.
  """
  @spec command(Command.t(), t()) :: {:write, iodata(), t()} | {:error, term()}
  def command({:prompt, _prompt}, %{prompt: prompt, waiting: waiting})
      when prompt != nil or (waiting != nil and waiting != :cancelled),
      do: {:error, :turn_running}

  def command({:prompt, prompt}, %{phase: :ready} = state) do
    {line, state} = write_prompt(prompt, state)
    {:write, line, state}
  end

  def command({:prompt, prompt}, %{phase: phase} = state)
      when phase in [:initializing, :opening, :configuring],
      do: {:write, [], %{state | waiting: prompt}}

  def command({:prompt, _prompt}, _state), do: {:error, :not_open}

  def command({:approval, id, decision, _note}, state) do
    case Map.pop(state.asks, id) do
      {nil, _asks} ->
        {:error, :not_pending}

      {options, asks} ->
        choice = if decision == :allow, do: :allow, else: :reject
        {:write, select(id, options, choice), %{state | asks: asks}}
    end
  end

  def command(:cancel, %{waiting: waiting} = state) when not is_nil(waiting),
    do: {:write, [], %{state | waiting: :cancelled}}

  def command(:cancel, %{acp_id: id} = state) when is_binary(id) do
    cancel =
      line(%{"jsonrpc" => "2.0", "method" => "session/cancel", "params" => %{"sessionId" => id}})

    replies = for ask <- Map.keys(state.asks), do: cancelled(ask)
    {:write, [cancel | replies], %{state | asks: %{}, cancelling: state.prompt != nil}}
  end

  def command(:cancel, _state), do: {:error, :not_open}

  def command(:close, %{caps: %{close: true}, acp_id: id} = state) when is_binary(id) do
    {line, state} = request(state, "session/close", %{"sessionId" => id}, nil)
    {:write, line, state}
  end

  def command(:close, _state), do: {:error, :no_close}

  # ACP has no request for MCP status; Grok reports changes on its own.
  def command(:mcp_status, _state), do: {:error, :unsupported}

  # The gate denies the program's own servers from here on.
  def command(:drop_own_servers, state) do
    servers = Map.reject(state.servers, fn {_name, server} -> server[:own?] == true end)
    {:write, [], %{state | own: nil, servers: servers}}
  end

  def command({:permission_mode, mode}, state) when mode in [:ask, :gate_answered],
    do: {:write, [], %{state | mode: mode}}

  defp write_prompt(prompt, state) do
    params = %{
      "sessionId" => state.acp_id,
      "prompt" => Command.text_blocks(Command.text(prompt)) ++ prompt_images(prompt)
    }

    {line, state} = request(state, "session/prompt", params, nil)

    {line,
     %{
       state
       | prompt: state.next - 1,
         turn: state.turn + 1,
         count: 0,
         bad: %{made_up?: false, stopped: 0},
         said?: false,
         prompted_at: System.os_time(:second)
     }}
  end

  defp prompt_images(prompt) do
    for {mime, data} <- Command.encoded_images(prompt) do
      %{"type" => "image", "data" => data, "mimeType" => mime}
    end
  end

  ## Exits

  @doc "The end reason of an exit: login, quota, or a crash."
  @spec classify_exit(integer(), binary(), t()) :: Event.failure()
  def classify_exit(_status, stderr_tail, _state) do
    cond do
      Regex.match?(@login, stderr_tail) -> :login_expired
      Regex.match?(@quota, stderr_tail) -> :quota
      true -> :crashed
    end
  end

  ## Helpers

  defp request(state, method, params, info) do
    id = state.next
    msg = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
    {line(msg), %{state | next: id + 1, pending: Map.put(state.pending, id, {method, info})}}
  end

  defp line(map), do: [Jason.encode!(map), "\n"]

  defp code(%{"code" => code}), do: code
  defp code(_error), do: nil

  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(error), do: Ontic.Reason.wordless(error, "An ACP harness")

  defp label(state), do: Ontic.Harness.label(state.harness)

  # How full the context is. A session that opens or resumes says 0 before its first request,
  # which is no reading. Antigravity adds up the turn beside it, so what that grew by is the last
  # request, told only where it makes up what is used.
  defp fill(update, state) do
    turn = get_in(update, ["_meta", "antigravity", "turnUsage"]) || %{}

    window =
      case update["size"] do
        size when is_integer(size) and size > 0 -> %{window: size}
        _none -> %{}
      end

    fill =
      case update["used"] do
        used when is_integer(used) and used > 0 ->
          window |> Map.put(:used, used) |> Map.merge(request(turn, state.turn_usage, used))

        _none ->
          window
      end

    {if(fill == %{}, do: [], else: [{:fill, fill}]), %{state | turn_usage: turn}}
  end

  defp request(turn, before, used) do
    grew = fn key -> (turn[key] || 0) - (before[key] || 0) end
    input = grew.("inputTokens") + grew.("cachedWriteTokens")
    parts = %{input: input, cached: grew.("cachedReadTokens"), output: grew.("outputTokens")}
    counts = Map.values(parts)

    if Enum.all?(counts, &(&1 >= 0)) and Enum.sum(counts) == used,
      do: parts,
      else: %{input: nil, cached: nil, output: nil}
  end

  # `used` is a result's usage per model, which Grok alone reports. Without
  # it the model is the one Ontic asked for, unconfirmed.
  defp usage(tokens, used, state) do
    {:usage,
     tokens
     |> Map.merge(Event.answered_by(used, state.model))
     |> Map.put(:binary_version, state.info["version"])}
  end

  defp parts(%{} = used) do
    for {model, usage} <- Enum.sort(used),
        do: Map.merge(tokens(usage), %{model: model, model_confirmed: true})
  end

  defp parts(_none), do: []

  @doc "An ACP usage object's token counts as a `usage` event reads them."
  @spec tokens(map() | nil) :: map()
  def tokens(%{} = usage) do
    [
      input: usage["inputTokens"],
      output: usage["outputTokens"],
      cache_read: usage["cachedReadTokens"],
      cache_write: usage["cachedWriteTokens"],
      thinking: usage["thoughtTokens"],
      cost_usd: cost(usage["cost"])
    ]
    |> Enum.filter(fn {_k, v} -> is_number(v) end)
    |> Map.new()
  end

  def tokens(_usage), do: %{}

  defp cost(%{"amount" => amount, "currency" => "USD"}) when is_number(amount), do: amount
  defp cost(_cost), do: nil

  @doc "One line of at most 200 characters, whitespace folded."
  @spec clip(String.t() | nil) :: String.t()
  def clip(nil), do: ""

  def clip(text) do
    text = text |> String.replace(~r/\s+/, " ") |> String.trim()

    if String.length(text) > @summary_max,
      do: String.slice(text, 0, @summary_max - 1) <> "…",
      else: text
  end
end
