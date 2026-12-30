defmodule Ontic.Harness do
  @moduledoc """
  The behaviour each harness module implements: Claude (C2), Codex (G1),
  Antigravity and Grok over ACP (G2, H), and the fake harness the runtime's
  tests drive.

  `Ontic.Runtime.Session` owns the OS process and the line splitting. A
  harness module only turns lines into `Ontic.Harness.Event`s and
  `Ontic.Harness.Command`s into lines, so every module reads one event
  shape and the session logic stays harness-blind.

    * `argv/1` takes the launch `Ontic.Runtime.Launch.build/3` made and
      returns the argv to run its executable with, adding the transport
      flags (resume included) to the launch's own.
    * `handshake/1` returns what to write before the first prompt
      (initialize, new or resume) and the module's starting state.
    * `handle_line/2` gets each output line whole, once.
    * `classify_exit/3` names the end reason of an exit during a session.
    * `resumable?/1` answers from a session's pointer whether the next
      session can resume this one's harness session by id.
    * `history/1` reads a session's conversation from the harness's own
      storage through its pointer, unredacted, in order: `{:ok, messages}`,
      `{:error, :gone}` when the storage no longer holds it, or another
      error. Each user message is a prompt and starts a turn. It starts no
      harness process. The session reader (/sessions/:id) and reattach call it.
    * `subagent_history/3`, optional, reads one subagent's transcript from
      the harness's own storage through the parent session's pointer and
      the subagent's `work_id`, read-only and bounded: `{:ok, %{messages:,
      truncated?:}}`, `{:error, :gone}` while nothing is saved yet, or
      `{:error, :unsupported}`. Callers go through `Ontic.Harness.Subagent.read/3`,
      which checks the id first.
    * `job_output/3`, optional, reads the end of what a background command or
      monitor printed so far, through `Ontic.Harness.Subagent.output/3`.

  `module/1` maps a harness to its module through
  `config :ontic, Ontic.Harness, modules: %{...}`.
  """

  alias Ontic.Harness.{Command, Event}
  alias Ontic.Runtime.Launch

  @type harness :: :claude | :codex | :antigravity | :grok
  @type state :: term()

  @typedoc "One tool call in a stored message: its input and its result's text."
  @type tool_call :: %{
          required(:call_id) => String.t(),
          required(:name) => String.t(),
          optional(:input) => term(),
          optional(:output) => String.t() | nil,
          optional(:error) => boolean()
        }

  @typedoc """
  One stored message, as `history/1` returns it. `stopped` marks a reply that
  was stopped halfway, so its text is no finished answer.
  """
  @type message :: %{
          required(:message_id) => String.t(),
          required(:role) => :assistant | :user,
          required(:text) => String.t(),
          required(:tools) => [tool_call()],
          required(:at) => String.t() | nil,
          optional(:stopped) => true
        }

  @callback argv(Launch.t()) :: [String.t()]
  @callback handshake(Launch.t()) :: {[iodata()], state()}
  @callback handle_line(binary(), state()) :: {[Event.t()], [iodata()], state()}
  @callback command(Command.t(), state()) :: {:write, iodata(), state()} | {:error, term()}
  @callback classify_exit(status :: integer(), stderr_tail :: binary(), state()) ::
              Event.failure()
  @callback resumable?(pointer :: map() | nil) :: boolean()
  @callback history(pointer :: map() | nil) :: {:ok, [message()]} | {:error, :gone | term()}
  @callback subagent_history(pointer :: map() | nil, work_id :: String.t(), opts :: keyword()) ::
              {:ok, %{messages: [message()], truncated?: boolean()}}
              | {:error, :gone | :unsupported | {:bad_pointer, String.t()} | term()}
  @callback job_output(pointer :: map() | nil, job_id :: String.t(), opts :: keyword()) ::
              {:ok, {text :: String.t(), truncated? :: boolean()}}
              | {:error, :gone | :unsupported | term()}
  @callback mcp_wait_ms() :: pos_integer()
  @callback handshake_wait_ms() :: pos_integer()
  @doc """
  When a running turn takes a message (ontic.runtime.session.req.next_step):
  `:turn` at any moment, `:step` while the module's last `:next_step` event
  says the agent will take another step. A module without it takes a message
  only between turns.
  """
  @callback steers() :: :turn | :step | nil
  @optional_callbacks subagent_history: 3,
                      job_output: 3,
                      mcp_wait_ms: 0,
                      handshake_wait_ms: 0,
                      steers: 0

  @defaults %{
    claude: Ontic.Harness.Claude,
    codex: Ontic.Harness.Codex,
    antigravity: Ontic.Harness.Antigravity,
    grok: Ontic.Harness.Grok
  }

  @doc "When `harness` takes a message during a turn: `:turn`, `:step` or nil for never."
  @spec steers(harness() | module()) :: :turn | :step | nil
  def steers(harness) do
    module = if is_map_key(@defaults, harness), do: module(harness), else: harness
    if Code.ensure_loaded?(module) and function_exported?(module, :steers, 0), do: module.steers()
  end

  @doc "The module that runs `harness`."
  @spec module(harness()) :: module()
  def module(harness) do
    Ontic.Env.get(__MODULE__, [])
    |> Keyword.get(:modules, %{})
    |> Map.get(harness, Map.fetch!(@defaults, harness))
  end

  @doc "How the owner reads a harness's name."
  @spec label(harness()) :: String.t()
  def label(:claude), do: "Claude"
  def label(:codex), do: "Codex"
  def label(:antigravity), do: "Antigravity"
  def label(:grok), do: "Grok"

  @doc "The harness that `label/1` names so, or nil."
  @spec labelled(String.t()) :: harness() | nil
  def labelled(name), do: Enum.find(Map.keys(@defaults), &(label(&1) == name))
end
