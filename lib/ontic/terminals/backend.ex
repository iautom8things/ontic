defmodule Ontic.Terminals.Backend do
  @moduledoc """
  What Ontic needs from a program that keeps terminals, such as a terminal multiplexer.

  The backend owns the pty, the screen, the scrollback and the life of the program in it. Ontic
  owns the rows (`Ontic.Terminals.Terminal`), who may do what, and who watches. Nothing here
  names a file descriptor, a signal or a termios flag, so a Windows backend fits too.

  ## Refs and conns

  `create/1` answers a `t:ref/0`, a map that survives JSON and finds the terminal again after a
  restart of Ontic. `open/2` follows one terminal and answers a `t:conn/0`, which lives until the
  sink exits. A terminal has one open conn at a time in Ontic, so one process opens it and serves
  every viewer. Closing a conn never ends the program. `close/1` does.

  ## Messages to the sink

    * `{:terminal_bytes, bytes}` - what the program wrote, in order. A chunk may end inside an
      escape sequence or a character. Framing of the backend's own is taken out.
    * `{:terminal_seed, {:ok, seed} | {:error, why}}` - the answer to `c:seed/2`, in order with the
      bytes. The seed covers every `:terminal_bytes` before this message and none after it. So a new
      viewer gets the seed and then only what follows. A backend that could not tell exactly sends a
      second one by itself once the output pauses, and every viewer begins again with that.
    * `{:terminal_size, cols, rows, owner}` - the size changed, or who decides it did.
    * `{:terminal_exit, code}` - the program ended. `code` is nil when the backend cannot tell.
      No other message follows.
    * `{:terminal_gone, reason}` - the backend lost the terminal or its own server. The program
      may still run. No other message follows.

  ## What a backend does not know

  A fact it cannot tell is `:unknown`, never a guess. A rule that protects something treats
  `:unknown` as the dangerous answer (`hidden_input?/1`).
  """

  @type ref :: %{String.t() => term()}
  @type conn :: term()
  @type size :: {cols :: pos_integer(), rows :: pos_integer()}

  @typedoc "Whose window decides the size: Ontic's, a native client's, or nobody's."
  @type size_owner :: :ontic | :other | nil

  @typedoc """
    * `:persistent` - the program outlives a restart of Ontic
    * `:native_attach` - the owner can open the terminal in the backend's own app
    * `:vt_snapshot` - `c:seed/2` keeps colors and modes, not just text
    * `:input_mode` - `c:facts/1` can tell `canonical?` and `echo?`
    * `:process` - `c:facts/1` can tell `foreground` and `idle_shell?`
    * `:resize_owner` - a native client can own the size
  """
  @type capability ::
          :persistent | :native_attach | :vt_snapshot | :input_mode | :process | :resize_owner

  @typedoc """
  `launch` is the owner's shell, or a program with its arguments. A second `c:create/1` with the
  same `idempotency_key` answers the first one's ref.

  The rest is for a backend that shows terminals in an app of its own, and another one leaves it
  out. `tab` names the conversation, `beside` holds the refs of its other open terminals there,
  and `last` is the ref of the newest terminal that this machine opened there at all.
  """
  @type spec :: %{
          required(:idempotency_key) => String.t(),
          required(:domain) => :work | :personal,
          required(:title) => String.t() | nil,
          required(:cwd) => String.t(),
          required(:launch) => :shell | {:command, [String.t(), ...]},
          required(:size) => size(),
          optional(:tab) => String.t(),
          optional(:beside) => [ref()],
          optional(:last) => ref() | nil
        }

  @type key ::
          :ctrl_c
          | :ctrl_d
          | :ctrl_z
          | :enter
          | :esc
          | :tab
          | :up
          | :down
          | :left
          | :right
          | :space
          | :y
          | :n

  @typedoc """
  `:bytes` go to the program as they are. `:paste` is bracketed when the program asked for that,
  so a line break in it runs nothing in a shell that does.
  """
  @type input :: {:bytes, binary()} | {:paste, String.t()} | {:keys, [key()]}

  @typedoc """
  `canonical?` and `echo?` say how the terminal takes input: a password prompt reads whole lines
  and shows nothing, while a shell's own line editor turns both off.
  """
  @type facts :: %{
          alive?: boolean() | :unknown,
          cwd: String.t() | :unknown,
          foreground: String.t() | :unknown,
          idle_shell?: boolean() | :unknown,
          canonical?: boolean() | :unknown,
          echo?: boolean() | :unknown,
          exit_code: integer() | nil | :unknown,
          size: size() | :unknown,
          size_owner: size_owner() | :unknown
        }

  @typedoc "Escape sequences that draw the screen on an empty terminal of `size`."
  @type seed :: %{vt: binary(), size: size()}

  @typedoc "`:gone` when the terminal is no more, `:unavailable` when the backend does not answer."
  @type error :: {:error, :gone | :unavailable | String.t()}

  @doc "Whether the backend can be used on this machine now. It starts nothing."
  @callback available?() :: boolean()

  @doc """
  Starts the server of a backend that is installed and not `available?/0`. `:none` says that it is
  not installed. The error is what it said, or `:app` where only its app can start it, and then no
  other backend takes its place in silence.
  """
  @callback start() :: :ok | :none | {:error, String.t() | :app}

  @callback capabilities() :: MapSet.t(capability())

  @callback create(spec()) :: {:ok, ref()} | error()

  @doc "Follows the terminal. Its messages go to `sink`, and the conn ends when `sink` exits."
  @callback open(ref(), sink :: pid()) :: {:ok, conn()} | {:error, :already_open} | error()

  @doc """
  Asks for the screen with as much scrollback as fits in `max_bytes`. Only the sink calls it. After
  `:ok` the sink gets one `:terminal_seed`, unless the terminal ends first.
  """
  @callback seed(conn(), max_bytes :: pos_integer()) :: :ok | error()

  @doc "Sends input. Calls from one process arrive in order."
  @callback input(conn(), input()) :: :ok | error()

  @doc """
  Asks for a size. `:request` gives way to a native client that owns the size, and `:take` takes
  it over. `:ok` says the backend heard it. The size is what `:terminal_size` says.
  """
  @callback resize(conn(), size(), :request | :take) :: :ok | error()

  @doc "The last `:lines` lines as plain text, with wrapped lines joined."
  @callback read_text(ref(), lines: pos_integer()) :: {:ok, String.t()} | error()

  @callback facts(ref()) :: {:ok, facts()} | error()

  @doc "Ends the program and its terminal. `:ok` also when it is gone already."
  @callback close(ref()) :: :ok | error()

  @doc """
  Shows the terminal in the backend's own app, for a backend that has one. `:no_app` says that no app
  is there to show it. What is running goes on as it was.
  """
  @callback open_native(ref()) :: :ok | {:error, :no_app} | error()

  @optional_callbacks open_native: 1, start: 0

  @doc """
  Whether what is typed now may be a secret: the program reads whole lines and shows none, or the
  backend cannot tell.
  """
  @spec hidden_input?(facts()) :: boolean()
  def hidden_input?(%{canonical?: canonical, echo?: echo}),
    do: canonical != false and echo != true
end
