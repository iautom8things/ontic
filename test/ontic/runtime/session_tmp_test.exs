defmodule Ontic.Runtime.SessionTmpTest do
  # The temporary folder of a session, on the fake harness and on the disk.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.runtime.session.req.own_tmp"

  alias Ontic.{Repo, Runtime}
  alias Ontic.Runtime.{Launch, Records, SessionTmp}
  alias Ontic.Sessions.Session

  defp launch(env, id \\ Ecto.UUID.generate()) do
    %Launch{
      session_id: id,
      harness: :claude,
      executable: "/bin/true",
      argv: [],
      env: env,
      cwd: "/"
    }
  end

  defp tmpdir(launch), do: with({_name, dir} <- List.keyfind(launch.env, "TMPDIR", 0), do: dir)

  test "a session's program has a folder of its own, and it goes when the session ends", c do
    one = start!(c.seeded.pm)
    assert eventually(fn -> Ontic.FakeHarness.starts(c.log) != [] end)
    dir = SessionTmp.path(one)
    assert [%{"env" => %{"TMPDIR" => ^dir}} | _] = Ontic.FakeHarness.starts(c.log)
    assert {:ok, %{type: :directory, mode: mode}} = File.stat(dir)
    assert Bitwise.band(mode, 0o777) == 0o700

    # A delete in there is one in the session's own folder.
    assert Ontic.Runtime.Gate.Normalize.resolve(dir, "/", %{}) in Ontic.Runtime.Gate.Rows.get(one).roots

    File.mkdir_p!(Path.join(dir, "work"))
    File.write!(Path.join(dir, "work/notes.txt"), "mine")
    :ok = Runtime.end_session(one)
    refute File.exists?(dir)
    assert eventually(fn -> Path.wildcard(dir <> "*") == [] end)
  end

  test "it stays while a session waits for its program to start again", c do
    id = start!(c.seeded.pm)
    file = Path.join(SessionTmp.path(id), "notes.txt")
    File.write!(file, "mine")

    # As when Ontic stops: the program goes and the row stays live.
    pid = Runtime.whereis(id)
    ref = Process.monitor(pid)
    DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    assert File.read!(file) == "mine"
    assert tmpdir(SessionTmp.prepare(launch([], id))) == Path.dirname(file)
    assert File.read!(file) == "mine"

    # A row that ends without a program takes it too.
    Records.end_row!(Repo.get!(Session, id), :idle, DateTime.utc_now())
    refute File.exists?(file)
  end

  test "a TMPDIR that somebody named stays, and an inherited one does not" do
    assert tmpdir(SessionTmp.prepare(launch([{"TMPDIR", "/data/tmp"}]))) == "/data/tmp"

    inherited = System.get_env("TMPDIR", "/tmp")
    launch = launch([:clear, {"TMPDIR", inherited}, {"HOME", "/home"}])

    if System.get_env("TMPDIR") do
      assert %{env: [:clear, {"TMPDIR", dir}, {"HOME", "/home"}]} = SessionTmp.prepare(launch)
      assert dir == SessionTmp.path(launch.session_id)
    end
  end

  test "the gate lets a session delete in its own folder and in the machine's" do
    own = Ontic.TestTmp.dir!("own-tmp")
    roots = Ontic.Runtime.Gate.context(cwd: "/work", tmpdir: own).roots
    real = &Ontic.Runtime.Gate.Normalize.resolve(&1, "/", %{})
    assert real.(own) in roots
    assert real.(System.get_env("TMPDIR") || System.tmp_dir!()) in roots
  end

  test "a link or a file of that name is not used and not deleted" do
    root = Ontic.TestTmp.dir!("session-tmp")
    Ontic.TestEnv.put(SessionTmp, root: root)
    target = Path.join(root, "target")
    File.mkdir_p!(target)
    launch = launch([])
    File.ln_s!(target, SessionTmp.path(launch.session_id))

    assert SessionTmp.prepare(launch) == launch
    assert :ok = SessionTmp.delete(launch.session_id)
    assert File.dir?(target)
    assert {:ok, _target} = File.read_link(SessionTmp.path(launch.session_id))

    # Without room for a folder the session starts with the machine's.
    Ontic.TestEnv.put(SessionTmp, root: Path.join(root, "gone"))

    assert ExUnit.CaptureLog.capture_log(fn -> assert SessionTmp.prepare(launch) == launch end) =~
             "no temporary folder"
  end

  test "in use the path leaves room for a socket's name on macOS" do
    Ontic.TestEnv.put(SessionTmp, [])
    path = SessionTmp.path("01a2b9b9-3c3b-7215-af40-9033a1c79303")
    assert path == "/tmp/agent-9033a1c79303"
    # Not one of the names that thread.show_file hides.
    refute Ontic.Tools.Thread.secret?(path <> "/chart.html")
  end
end
