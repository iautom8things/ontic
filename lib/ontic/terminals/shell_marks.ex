defmodule Ontic.Terminals.ShellMarks do
  @moduledoc """
  How Ontic learns when a command in a terminal starts, and when it ends with which code
  (ontic.terminals.codes).

  A shell prints OSC 133 C before it runs a command and OSC 133 D with the exit code after it. A
  terminal shows neither. bash, zsh and fish do that once a hook is in them, and both backends
  start the owner's shell with the variables that bring it in (`env/3`). Each mark carries the id
  of the terminal, so one that another program prints is none of ours.

  No file of the owner is written. The hook stands beside theirs, and takes its variables out
  again as the shell comes up. A shell that gets none, or whose own files throw it out, works as
  ever and sends no marks.

  `config :ontic, Ontic.Terminals.ShellMarks, on?: false` leaves the hook out.
  """

  @bash_path Path.expand("../../../priv/terminals/bash/hook.bash", __DIR__)
  @external_resource @bash_path
  @bash @bash_path |> File.read!() |> String.trim()

  @start "\e]133;"
  # A mark of ours is shorter.
  @most_held 128

  @type mark :: :started | {:ended, 0..255}

  @doc "The shell a new terminal starts, when this machine says which one is the owner's."
  @spec shell() :: Path.t() | nil
  def shell, do: System.get_env("SHELL") || listed()

  @doc "As `shell/0`, for a program that goes by the account and not by SHELL, as Rex does."
  @spec account_shell() :: Path.t() | nil
  def account_shell, do: listed() || System.get_env("SHELL")

  # macOS lists nobody there, and its SHELL is the one of the account.
  defp listed do
    user = System.get_env("USER") || Path.basename(Ontic.Paths.home())

    with {:ok, text} <- File.read("/etc/passwd"),
         line when line != nil <-
           text |> String.split("\n") |> Enum.find(&String.starts_with?(&1, user <> ":")),
         "/" <> _ = shell <- line |> String.split(":") |> List.last() do
      shell
    else
      _not_told -> nil
    end
  end

  @doc "The variables that bring the hook into `shell` for the terminal `id`, none for one without a hook."
  @spec env(Path.t() | nil, String.t(), %{optional(String.t()) => String.t()}) ::
          [{String.t(), String.t()}]
  def env(shell, id, os_env \\ System.get_env()) do
    on? = Keyword.get(Ontic.Env.get(__MODULE__, []), :on?, true)
    if on? and shell != nil, do: shell |> Path.basename() |> there(id, os_env), else: []
  end

  # With a folder that lacks its file, zsh would read none of the owner's own.
  @files %{"zsh" => ".zshenv", "fish" => "fish/vendor_conf.d/ontic.fish"}

  defp there(shell, id, os_env) do
    file = @files[shell]

    if file == nil or File.regular?(Path.join(folder(shell), file)),
      do: hook(shell, id, os_env),
      else: []
  end

  defp hook("bash", id, _os_env) do
    [
      {"PS0", "\\e]133;C;aid=#{id}\\a"},
      {"PROMPT_COMMAND", @bash},
      {"__ontic_boot", @bash},
      {"__ontic_id", id}
    ]
  end

  defp hook("zsh", id, os_env) do
    own = for dir <- List.wrap(os_env["ZDOTDIR"]), do: {"__ontic_zdotdir", dir}
    [{"ZDOTDIR", folder("zsh")}, {"__ontic_id", id} | own]
  end

  defp hook("fish", id, os_env) do
    own = os_env["XDG_DATA_DIRS"] || ""
    others = if own == "", do: "/usr/local/share:/usr/share", else: own

    [
      {"XDG_DATA_DIRS", folder("fish") <> ":" <> others},
      {"__ontic_xdg", own},
      {"__ontic_id", id}
    ]
  end

  defp hook(_other, _id, _os_env), do: []

  defp folder(shell), do: Path.join([:code.priv_dir(:ontic), "terminals", shell])

  @doc """
  Takes the marks of the terminal `id` out of its output. `held` is what the call before kept back,
  since a chunk can end inside a mark.
  """
  @spec take(binary(), binary(), String.t()) :: {binary(), [mark()], held :: binary()}
  def take(bytes, held, id) do
    {bytes, held} = hold(held <> bytes)

    if :binary.match(bytes, @start) == :nomatch do
      {bytes, [], held}
    else
      ours = ~r/\e\]133;(?:C|D;(\d{1,3}));aid=#{Regex.escape(id)}(?:\a|\e\\)/
      marks = for [_all | code] <- Regex.scan(ours, bytes), do: mark(code)
      {Regex.replace(ours, bytes, ""), marks, held}
    end
  end

  defp mark([]), do: :started
  defp mark([code]), do: {:ended, String.to_integer(code)}

  defp hold(bytes) do
    at =
      case List.last(:binary.matches(bytes, @start)) do
        {at, _size} -> if open?(binary_part(bytes, at, byte_size(bytes) - at)), do: at
        nil -> nil
      end

    at = at || cut_start(bytes)
    <<now::binary-size(^at), held::binary>> = bytes
    {now, held}
  end

  defp open?(tail),
    do: byte_size(tail) <= @most_held and :binary.match(tail, ["\a", "\e\\"]) == :nomatch

  # Where the first characters of a mark stand at the very end.
  defp cut_start(bytes) do
    size = byte_size(bytes)

    cut =
      Enum.find((byte_size(@start) - 1)..1//-1, 0, fn n ->
        n <= size and binary_part(bytes, size - n, n) == binary_part(@start, 0, n)
      end)

    size - cut
  end
end
