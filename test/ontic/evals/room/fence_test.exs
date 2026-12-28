defmodule Ontic.Evals.Room.FenceTest do
  # The wall around a clean room, and that nobody else ever runs behind one.
  # async: false -- the launch settings are the app's.
  use ExUnit.Case, async: false

  @moduletag :evals

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Evals.Room.Fence
  alias Ontic.Ops.Cmd
  alias Ontic.Runtime.{Executables, Launch}

  @programs [:claude, :codex, :antigravity, :grok]
  @token Ecto.UUID.generate()
  @login %{claude: "ANTHROPIC_API_KEY", codex: "OPENAI_API_KEY"}

  setup do
    root = Ontic.TestTmp.dir!("fence")
    program = Path.join(root, "program")
    File.write!(program, "#!/bin/sh\necho 1.0\n")
    File.chmod!(program, 0o755)
    put_env(Executables, Enum.map(@programs, &{&1, program}))
    put_env(Ontic.Runtime.Profiles, root: root)

    # A login of each program that is a variable, beside a setting of the owner's.
    for harness <- @programs -- [:antigravity] do
      env = Map.new([@login[harness] || "XAI_API_KEY", "MY_SETTING"], &{&1, "from the profile"})
      profile = %{"config_dir" => Path.join(root, "owner"), "env" => env}
      path = Path.join([root, "#{harness}-profiles", "config.json"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Jason.encode!(%{"profiles" => %{"work" => profile}}))
    end

    room = %{folder: Path.join(root, "room/work"), home: Path.join(root, "room/home")}
    Enum.each([room.folder, Path.join(room.home, "tmp")], &File.mkdir_p!/1)
    {:ok, root: root, program: program, room: Map.put(room, :fence, :bwrap)}
  end

  defp build(harness, kind, room) do
    version = %{harness: harness, model: "m-1", profile: "work", instructions: "Be brief."}
    session = %{id: Ecto.UUID.generate(), kind: kind, token: @token, room: room}

    session =
      case kind do
        :worker -> Map.put(session, :worktree, "/tmp/o/wt/one")
        :thread -> %{session | kind: :chat} |> Map.put(:thread_id, Ecto.UUID.generate())
        _other -> session
      end

    {:ok, launch} = Launch.build(version, session, %Ontic.Projects.Project{slug: "triage"})
    launch
  end

  @tag spec: "ontic.evals.room_wall_only_for_trials"
  test "a chat, thread, worker, helper or side chat never runs behind a wall", ctx do
    for harness <- @programs,
        kind <- [:chat, :thread, :worker, :helper, :side_chat, :extractor] do
      launch = build(harness, kind, ctx.room)
      plain = build(harness, kind, nil)

      assert launch.room == nil
      assert Launch.command(launch, ["--one"]) == [ctx.program, "--one"]
      assert launch.cwd != ctx.room.folder
      assert launch.profile_home == plain.profile_home
      assert names(launch.env) == names(plain.env)
      assert Launch.command(%{launch | room: ctx.room}, ["--one"]) == [ctx.program, "--one"]
    end
  end

  @tag spec: "ontic.evals.room_wall_only_for_trials"
  test "an eval with no room runs as it always did", ctx do
    for harness <- @programs do
      launch = build(harness, :eval, nil)
      assert Launch.command(launch, ["--one"]) == [ctx.program, "--one"]
    end
  end

  @tag spec: "ontic.evals.room_wall"
  test "a trial in a room gets an empty home and nothing of the owner's settings", ctx do
    for harness <- @programs do
      launch = build(harness, :eval, ctx.room)

      assert launch.cwd == ctx.room.folder
      assert String.starts_with?(launch.profile_home, ctx.room.home)
      assert [:clear | env] = launch.env
      assert {"HOME", ctx.room.home} in env
      assert {"ONTIC_MCP_TOKEN", @token} in env
      refute List.keymember?(env, "MY_SETTING", 0)
      refute Enum.any?(env, fn {_name, value} -> value =~ Path.join(ctx.root, "owner") end)
      if name = @login[harness], do: assert({name, "from the profile"} in env)

      assert ["/usr/bin/bwrap" | rest] = Launch.command(launch, ["--one"])
      assert [ctx.program, "--one"] == Enum.take(rest, -2)
    end
  end

  test "a machine with no program to try has no wall" do
    put_env(Executables, claude: "/nowhere/claude")
    assert Fence.find(:claude) == :none
  end

  @tag :host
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

  @tag :host
  @tag spec: "ontic.evals.room_wall"
  test "a program that does not start behind the wall means there is none", ctx do
    File.write!(ctx.program, "#!/bin/sh\ncat #{ctx.root}/its-other-half\n")
    File.write!(Path.join(ctx.root, "its-other-half"), "1.0")
    assert Fence.find(:claude) == :none
  end

  defp names(env), do: for({name, _value} <- env, do: name)
end
