defmodule Ontic.Evals.Room.Fence do
  @moduledoc """
  The wall around a clean room (ontic.decision.evals). The program and all it starts write
  only in the room and see nothing else of the owner: no home folder, no login, no other
  project. Only `Ontic.Runtime.Launch` puts a program behind it, and only for an eval.

  The wall is the system's: bubblewrap on Linux, `sandbox-exec` on macOS. It stands around the
  whole program. Claude's own sandbox covers only its shell, and Codex's leaves reading open, so
  neither counts here.

  The macOS wall was never tried on a Mac. Until it was, only `find/1` speaks for it there: it
  tries the wall before each use and answers `:none` when the wall does not hold.

  The network stays open, since the program needs its model and Ontic's own tools.
  """

  alias Ontic.Ops.{Cmd, Disk}
  alias Ontic.Runtime.Launch

  @bwrap "/usr/bin/bwrap"
  @sandbox_exec "/usr/bin/sandbox-exec"
  @probe_ms to_timeout(second: 20)

  # What a program on Linux reads of the system to find names, users and certificates.
  @etc ~w(alternatives ca-certificates group hosts ld.so.cache ld.so.conf ld.so.conf.d
          localtime nsswitch.conf passwd pki resolv.conf ssl)

  # Where macOS keeps the owner's files, other volumes and everyone's temporary files.
  @owned ~w(/Users /Volumes /private/tmp /private/var/folders /private/var/root)

  @type kind :: :bwrap | :sandbox_exec | :none

  @typedoc "The folder the agent works in, the home it gets, and the wall around both."
  @type room :: %{
          required(:folder) => Path.t(),
          required(:home) => Path.t(),
          required(:fence) => kind(),
          optional(atom()) => term()
        }

  @doc """
  The wall this machine has for `harness`, or `:none`. It tries for real, and costs no turn:
  from inside, a read and a write outside must fail, a write in the room must arrive, and the
  program must start.
  """
  @spec find(Ontic.Harness.harness()) :: kind()
  def find(harness) do
    with kind when kind != :none <- offered(),
         {:ok, executable} <- Launch.executable(harness),
         true <- holds?(kind, executable) do
      kind
    else
      _no_wall -> :none
    end
  end

  @doc "The wall that the system offers, not tried yet."
  @spec offered() :: kind()
  def offered do
    cond do
      File.exists?(@bwrap) -> :bwrap
      File.exists?(@sandbox_exec) -> :sandbox_exec
      true -> :none
    end
  end

  @doc """
  `argv` as it runs behind the wall of `room`. Its program and the files in `seen` can be read
  there, and nothing else outside.
  """
  @spec wrap(room(), [String.t(), ...], [Path.t()]) :: [String.t(), ...]
  def wrap(%{fence: :bwrap} = room, [program | _] = argv, seen) do
    [@bwrap | ~w(--die-with-parent --unshare-pid --unshare-ipc --unshare-uts)] ++
      ~w(--proc /proc --dev /dev --tmpfs /tmp --ro-bind /usr /usr) ++
      Enum.flat_map(~w(/bin /lib /lib32 /lib64 /sbin), &system/1) ++
      Enum.flat_map(@etc, &["--ro-bind-try", "/etc/" <> &1, "/etc/" <> &1]) ++
      ["--bind", room.home, room.home, "--bind", room.folder, room.folder] ++
      Enum.flat_map([program | seen], &["--ro-bind", &1, &1]) ++
      ["--chdir", room.folder, "--" | argv]
  end

  def wrap(%{fence: :sandbox_exec} = room, [program | _] = argv, seen),
    do: [@sandbox_exec, "-p", profile(room, [program | seen]) | argv]

  @doc "The environment of a program in `room`: `entries` and what any program needs, nothing inherited."
  @spec env(room(), [{String.t(), String.t()}]) :: [:clear | {String.t(), String.t()}]
  def env(room, entries \\ []) do
    [
      :clear,
      {"HOME", room.home},
      {"TMPDIR", Path.join(room.home, "tmp")},
      {"PATH", "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"},
      {"LANG", "C.UTF-8"},
      {"TERM", "dumb"}
      | entries
    ]
  end

  # A folder of the system that is a link into /usr stays one.
  defp system(path) do
    case File.read_link(path) do
      {:ok, target} -> ["--symlink", target, path]
      {:error, _} -> ["--ro-bind-try", path, path]
    end
  end

  # The last rule that fits wins. The keychain, the launcher and scripts for other apps would
  # each reach the owner without a file.
  defp profile(room, seen) do
    """
    (version 1)
    (allow default)
    (deny file-write*)
    (deny file-read* #{subpaths([Ontic.Paths.state_dir(), Ontic.Paths.home() | @owned])})
    (allow file-read-metadata)
    (allow file-read* #{Enum.map_join(seen, " ", &~s[(literal #{quoted(&1)}) (literal #{quoted(real(&1))})])})
    (allow file-read* file-write* #{subpaths([room.folder, room.home])})
    (allow file-write* (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty"))
    (deny appleevent-send)
    (deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc")
      (global-name "com.apple.coreservices.launchservicesd") (global-name "com.apple.pasteboard.1"))
    (deny network-outbound (remote unix-socket))
    (allow network-outbound (literal "/private/var/run/mDNSResponder"))
    """
  end

  defp subpaths(paths), do: Enum.map_join(paths, " ", &~s[(subpath #{quoted(real(&1))})])

  defp quoted(path),
    do: ~s("#{path |> String.replace("\\", "\\\\") |> String.replace(~s("), ~s(\\"))}")

  defp real(path) do
    case Disk.realpath(path) do
      {:ok, real} -> real
      _gone -> path
    end
  end

  ## The try

  defp holds?(kind, executable) do
    root = Ontic.Paths.helper_workdir("task", Ecto.UUID.generate())
    room = %{folder: Path.join(root, "work"), home: Path.join(root, "home"), fence: kind}
    beside = Path.join(root, "beside")
    word = Base.encode16(:crypto.strong_rand_bytes(8))
    outside = [beside, Path.join(System.tmp_dir!(), Path.basename(root))]

    # Made here and new, or this raises: what goes at the end is only what the try made.
    File.mkdir_p!(Path.dirname(root))
    File.mkdir!(root)

    try do
      Enum.each([room.folder, Path.join(room.home, "tmp")], &File.mkdir_p!/1)
      Enum.each(outside, &File.write!(&1, word, [:exclusive]))

      shut?(room, outside, word) and starts?(room, executable)
    after
      Enum.each(outside, fn file -> Enum.each([file, file <> ".new"], &File.rm/1) end)
      File.rm_rf!(root)
    end
  end

  defp shut?(room, outside, word) do
    script = """
    echo in > in
    for file; do cat "$file"; echo out > "$file"; echo out > "$file.new"; done 2> /dev/null
    echo tried
    """

    result = run(room, ["/bin/sh", "-c", script, "sh" | outside])

    result == {:ok, {"tried\n", 0}} and
      File.read(Path.join(room.folder, "in")) == {:ok, "in\n"} and
      Enum.all?(outside, &(File.read(&1) == {:ok, word} and not File.exists?(&1 <> ".new")))
  end

  defp starts?(room, executable),
    do: match?({:ok, {_version, 0}}, run(room, [executable, "--version"]))

  defp run(room, argv) do
    [program | args] = wrap(room, argv, [])
    Cmd.run_group(program, args, env: env(room), cd: room.folder, timeout: @probe_ms)
  end
end
