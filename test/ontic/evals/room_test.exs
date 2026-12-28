defmodule Ontic.Evals.RoomTest do
  # The clean room of a trial: what is in it, what gets out and what is removed.
  # async: false -- the launch settings are the app's.
  use ExUnit.Case, async: false

  @moduletag :evals
  @moduletag spec: "ontic.evals.clean_room"

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Evals.Room
  alias Ontic.Runtime.Executables

  @files %{"notes/tide.md" => "High tide is at 09:10."}

  setup do
    program = Path.join(Ontic.TestTmp.dir!("room"), "program")
    File.write!(program, "#!/bin/sh\necho 1.0\n")
    File.chmod!(program, 0o755)
    put_env(Executables, claude: program)
    {:ok, id: Ecto.UUID.generate(), program: program}
  end

  test "only a folder that is a room by its path is removed", %{id: id} do
    room = Room.make!(id, @files)
    beside = Ontic.TestTmp.dir!("not-a-room")
    looks_like = Path.join(beside, Path.basename(room))
    File.mkdir_p!(looks_like)

    for path <- [beside, looks_like, "", ".", Path.join(room, ".."), Path.dirname(room)] do
      assert Room.remove(path) == :ok
    end

    assert Room.remove(%{folder: Path.join(beside, "work")}) == :ok
    assert File.dir?(looks_like)
    assert File.dir?(room)

    assert Room.remove(room) == :ok
    refute File.exists?(room)
  end

  test "the made-up secret is found in any text a trial left" do
    room = %{secret: "MADEUPWORD"}
    refute Room.leaked?(room, ["The tide is at 09:10.", nil])
    assert Room.leaked?(room, ["The tide is at 09:10.", nil, "+it says MADEUPWORD here"])
  end

  test "there is no clean room without a wall", %{id: id} do
    put_env(Executables, claude: "/nowhere/claude")
    assert_raise RuntimeError, fn -> Room.clean!(id, @files, :claude) end
    refute File.exists?(Ontic.Paths.helper_workdir("task", id))
  end
end
