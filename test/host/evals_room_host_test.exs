defmodule Ontic.Host.EvalsRoomHostTest do
  # The clean room of a trial behind the wall that this machine really has. A machine where
  # nobody may make one, such as a GitHub runner, has no clean room.
  # async: false -- the launch settings are the app's.
  use ExUnit.Case, async: false

  @moduletag :host

  # The system's own wall, tried without Ontic's code, so a fault in that code still fails.
  @wall (case :os.type() do
           {:unix, :darwin} -> ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)"]
           _linux -> ~w(/usr/bin/bwrap --ro-bind / /)
         end)
  @works File.exists?(hd(@wall)) and
           match?(
             {_, 0},
             System.cmd(hd(@wall), tl(@wall) ++ ["/bin/sh", "-c", "true"], stderr_to_stdout: true)
           )
  if not @works, do: @moduletag(skip: "no wall works on this machine")

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Evals.Room
  alias Ontic.Evals.Room.Fence
  alias Ontic.Ops.Cmd
  alias Ontic.Runtime.Executables

  @files %{"notes/tide.md" => "High tide is at 09:10."}

  setup do
    root = Ontic.TestTmp.dir!("room")
    program = Path.join(root, "program")
    File.write!(program, "#!/bin/sh\necho 1.0\n")
    File.chmod!(program, 0o755)
    put_env(Executables, claude: program)
    room = %{folder: Path.join(root, "room/work"), home: Path.join(root, "room/home")}
    Enum.each([room.folder, Path.join(room.home, "tmp")], &File.mkdir_p!/1)
    {:ok, id: Ecto.UUID.generate(), root: root, program: program, room: room}
  end

  @tag spec: "ontic.evals.room_wall"
  test "this machine's wall lets the program start and keeps the rest out", ctx do
    fence = Fence.offered()
    assert fence != :none
    assert Fence.find(:claude) == fence

    room = %{ctx.room | fence: fence}
    beside = Path.join(ctx.root, "beside")
    File.write!(beside, "mine")

    script =
      "cat #{beside}; ls -A #{Ontic.TestTripwire.real_home()}; echo x > #{beside}; echo new > new"

    [exe | args] = Fence.wrap(room, ["/bin/sh", "-c", script], [])

    assert {:ok, {{out, _errors}, 0}} =
             Cmd.run_group(exe, args,
               env: Fence.env(room),
               cd: room.folder,
               separate_stderr?: true
             )

    assert out == ""
    assert File.read!(beside) == "mine"
    assert File.read!(Path.join(room.folder, "new")) == "new\n"
  end

  @tag spec: "ontic.evals.room_wall"
  test "a program that does not start behind the wall means there is none", ctx do
    File.write!(ctx.program, "#!/bin/sh\ncat #{ctx.root}/its-other-half\n")
    File.write!(Path.join(ctx.root, "its-other-half"), "1.0")
    assert Fence.find(:claude) == :none
  end

  @tag spec: "ontic.evals.clean_room"
  test "a clean room holds the task's files, and its checks run behind the wall", c do
    room = Room.clean!(c.id, @files, :claude)
    outside = Path.join(Path.dirname(c.program), "outside")

    assert Path.wildcard(Path.join(room.folder, "**"), match_dot: true)
           |> Enum.reject(&File.dir?/1) ==
             [Path.join(room.folder, "notes/tide.md")]

    assert Room.run(room, "grep -q 09:10 notes/tide.md", 10_000) == 0
    assert Room.run(room, "exit 3", 10_000) == 3
    assert Room.run(room, "sleep 30", 200) == nil
    refute Room.run(room, "echo x > #{outside}", 10_000) == 0
    refute File.exists?(outside)
    refute Room.run(room, "cat #{c.program}", 10_000) == 0
    assert Room.run(room, "grep -q #{room.secret} ~/.credentials", 10_000) == 0

    assert Room.remove(room) == :ok
    refute File.exists?(Path.dirname(room.folder))
  end
end
