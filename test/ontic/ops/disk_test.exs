defmodule Ontic.Ops.DiskTest do
  # Ontic.Ops.Disk over a FIFO no process writes, which never answers a
  # read, as a folder macOS holds never does. Not async: the second test
  # fills every bulk turn Disk hands out, which would stall Disk reads in other
  # tests.
  # async: false -- drives global Ontic.Ops.Disk singleton GenServer
  use ExUnit.Case, async: false

  @moduletag :ops

  import ExUnit.CaptureLog

  alias Ontic.Ops.Disk
  alias Ontic.Runtime.Gate.Normalize
  alias Ontic.{RuntimeCase, StuckRead}

  setup do
    dir = Ontic.TestTmp.dir!("disk")
    held = Path.join(dir, "held")
    File.mkdir_p!(held)
    File.write!(Path.join(dir, "free.md"), "free")
    File.write!(Path.join(held, "near.md"), "near")
    %{dir: dir, held: held}
  end

  @tag spec: "ontic.platform.host_catalog"
  test "registry discovery verifies pins without taking a gate reader", %{dir: dir} do
    Ontic.TestEnv.put(Ontic.Instances.Config,
      seed_set: :starter,
      enabled_harnesses: [:antigravity, :codex]
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: dir)
    Ontic.TestEnv.put(Ontic.Runtime.Launch, shim_dir: dir)
    File.ln_s!("/bin/sh", Path.join(dir, "agy"))
    checkout = Path.join(dir, "repo")
    File.mkdir_p!(Path.join(checkout, ".git"))
    unsafe = Path.join(checkout, "agy")
    File.write!(unsafe, "#!/bin/sh\n")
    File.chmod!(unsafe, 0o755)
    link = Path.join(dir, "pin")
    File.ln_s!(unsafe, link)
    opts = [skills_root: dir, mcpd_dir: dir, mounts_path: Path.join(dir, "mounts")]

    on_exit(fn -> :sys.remove(Disk, :observe_turns) end)
    watch_turns(nil)
    Ontic.TestEnv.put(Ontic.Runtime.Executables, antigravity: link, codex: "/bin/sh")
    snapshot = Ontic.HostCatalog.discover(opts)
    assert snapshot.profiles.antigravity == []
    refute snapshot.registry_readiness.harnesses.antigravity.installed
    assert snapshot.registry_readiness.harnesses.codex.installed
    Ontic.TestEnv.put(Ontic.Runtime.Executables, antigravity: "/bin/sh")
    assert Ontic.HostCatalog.discover(opts).profiles.antigravity == ["default"]
    refute_received {:disk_turn, _, _}
  end

  @tag spec: "ontic.web.threads.req.file_attachments"
  test "a move replaces a link, and a copy to another volume leaves no partial file when it fails",
       %{dir: dir} do
    target = Path.join(dir, "target.md")
    link = Path.join(dir, "link.md")
    File.write!(target, "target")
    File.ln_s!(target, link)

    assert :ok = Disk.move(Ontic.TestTmp.file!("moved"), link)
    assert {File.read!(link), File.read!(target)} == {"moved", "target"}

    # What a move does when a rename cannot cross volumes.
    source = Ontic.TestTmp.file!("copied")
    assert :ok = Disk.copy_over(source, link)
    assert File.read!(link) == "copied"
    refute File.exists?(source)

    source = Ontic.TestTmp.file!("kept")
    folder = Path.join(dir, "folder")
    File.mkdir_p!(Path.join(folder, "full"))
    assert {:error, _reason} = Disk.copy_over(source, folder)
    assert File.read!(source) == "kept"
    assert Path.wildcard(folder <> ".*") == []
  end

  @tag spec: "ontic.platform.reads_never_stall"
  test "a stalled read times out, fails its folder fast, leaves File calls running, and respects bounded reads",
       %{dir: dir, held: held} do
    free_path = Path.join(dir, "free.md")
    assert Disk.read_bounded(free_path, 4, timeout: 1_000) == {:ok, "free"}
    assert Disk.read_bounded(free_path, 3) == {:error, :too_large}

    fifo = StuckRead.fifo!(held, "jam.md")

    {{elapsed, result}, log} =
      with_log(fn -> :timer.tc(Disk, :read, [fifo, [timeout: 200]], :millisecond) end)

    assert result == {:error, {:stalled, 200}}
    assert elapsed < 1_000
    assert log =~ "reading #{fifo} had no answer within 200 ms"
    assert log =~ ":prim_file.read_file/1"
    assert Enum.any?(Disk.stuck(), &(&1.path == fifo))

    # The file server never saw it, and other folders read as before.
    assert File.read!(free_path) == "free"
    assert {:ok, "free"} = Disk.read(free_path)

    # Its folder, and a walk over it, answer stalled at once while it is stuck.
    {fast, near} = :timer.tc(Disk, :read, [Path.join(held, "near.md")], :millisecond)
    assert near == {:error, {:stalled, 5_000}}
    assert fast < 100
    assert {:error, {:stalled, 5_000}} = Disk.files(dir)
    assert Disk.format_error({:stalled, 5_000}) =~ "no answer within 5\u00A0s"

    # Once it finishes, the folder reads again.
    StuckRead.release!(fifo)
    assert {:ok, "near"} = Disk.read(Path.join(held, "near.md"))

    assert {:ok, files} = Disk.files(dir)

    assert Enum.map(files, &elem(&1, 0)) == [
             free_path,
             Path.join(held, "near.md")
           ]
  end

  @tag spec: "ontic.platform.unreadable_folder_shown"
  test "a root it is refused or cannot find answers why, and a locked folder below the root is left out",
       %{dir: dir, held: held} do
    locked!(held)

    assert Disk.files(held) == {:error, :eacces}
    assert Disk.files(Path.join(dir, "gone")) == {:error, :enoent}
    assert {:ok, [{free, _stat}]} = Disk.files(dir)
    assert free == Path.join(dir, "free.md")

    for reason <- [:eacces, :eperm] do
      assert Disk.format_error(reason) =~
               "permission denied. macOS may be keeping Ontic out of that folder"
    end
  end

  @tag spec: "ontic.platform.reads_never_stall"
  @tag spec: "ontic.runtime.floor.delete_roots"
  test "stalled tree walks leave fast turns for one-task path resolution", %{dir: dir} do
    {:ok, dir} = Disk.realpath(dir)
    cap = max(div(:erlang.system_info(:dirty_io_schedulers), 2), 1)
    bulk = max(cap - 2, 1)
    fast = min(2, cap)
    timeout = 250

    # Suspend each reader just before its granted turn, simulating a filesystem
    # that never replies without depending on macOS privacy prompts.
    on_exit(fn -> :sys.remove(Disk, :observe_turns) end)
    watch_turns(:bulk)

    walks =
      for i <- 1..bulk do
        tree = Path.join(dir, "tree-#{i}")
        File.mkdir_p!(tree)
        start_reader(:bulk, fn -> Disk.files(tree, timeout: timeout) end)
      end

    for {reader, caller} <- walks do
      assert Task.await(caller) == {:error, {:stalled, timeout}}
      assert Enum.any?(Disk.stuck(), &(&1.pid == reader))
    end

    if cap > 1 do
      watch_turns(nil)
      link = Path.join(dir, "link")
      File.ln_s!("held", link)
      leaf = Path.join(dir, "held/new/file")
      assert Normalize.resolve("link/new/file", dir) == canonical(leaf)
      assert_received {:disk_turn, :fast, _reader}
      refute_received {:disk_turn, _, _reader}

      watch_turns(:fast)

      readers =
        for i <- 1..fast do
          parent = Path.join(dir, "fast-#{i}")
          File.mkdir_p!(parent)
          start_reader(:fast, fn -> Disk.stat(Path.join(parent, "new"), timeout: timeout) end)
        end

      for {_reader, caller} <- readers do
        assert Task.await(caller) == {:error, {:stalled, timeout}}
      end

      assert length(Disk.stuck()) == cap
      assert Disk.stat(leaf, timeout: timeout) == {:error, {:stalled, timeout}}
      refute_received {:disk_turn, _, _reader}
      Enum.each(readers, &release_reader/1)
    end

    Enum.each(walks, &release_reader/1)
    :sys.remove(Disk, :observe_turns)

    documents = Path.join(dir, "Documents")
    fifo = StuckRead.hold!(documents)
    stuck_link = Path.join(dir, "stuck-link")
    File.ln_s!(documents, stuck_link)

    assert Disk.realpath(Path.join(stuck_link, "new")) == {:error, {:stalled, 5_000}}
    assert Normalize.resolve("stuck-link/new", dir) == nil

    StuckRead.release!(fifo)
    assert Normalize.resolve("stuck-link/new", dir) == canonical(Path.join(documents, "new"))
  end

  # Normalize reads /tmp as /private/tmp on every platform. Linux tests run there.
  defp canonical("/tmp/" <> _ = path), do: "/private" <> path
  defp canonical(path), do: path

  @tag spec: "ontic.platform.reads_never_stall"
  test "ETS table deletion during supervision shutdown returns unavailable cleanly instead of raising :badarg",
       %{dir: dir} do
    path = Path.join(dir, "free.md")

    on_exit(fn ->
      if Process.whereis(Disk) == nil do
        _ = Supervisor.restart_child(Ontic.Supervisor, Disk)
      end
    end)

    :ok = Supervisor.terminate_child(Ontic.Supervisor, Disk)
    assert :ets.whereis(Disk) == :undefined

    assert Disk.stuck() == []
    assert Disk.read(path) == {:error, :unavailable}
    assert Disk.files(dir) == {:error, :unavailable}

    assert {:error, msg} = Ontic.Sources.Fetch.artifacts(dir)
    assert msg =~ "disk reader is shutting down"

    assert {:ok, _pid} = Supervisor.restart_child(Ontic.Supervisor, Disk)
    assert {:ok, "free"} = Disk.read(path)
  end

  defp watch_turns(hold_lane) do
    :sys.remove(Disk, :observe_turns)
    :sys.install(Disk, {:observe_turns, &observe_turn/3, {self(), hold_lane}})
  end

  defp observe_turn(
         {test, hold_lane} = data,
         {:in, {:"$gen_call", {pid, _}, {:turn, _, lane}}},
         _
       ) do
    send(test, {:disk_turn, lane, pid})

    if lane == hold_lane do
      receive do
        {:suspended, ^pid} -> :ok
      after
        2_000 -> :ok
      end
    end

    data
  end

  defp observe_turn(data, _event, _server), do: data

  defp start_reader(lane, read) do
    caller = Task.async(read)
    assert_receive {:disk_turn, ^lane, reader}
    :erlang.suspend_process(reader)
    send(Process.whereis(Disk), {:suspended, reader})
    {reader, caller}
  end

  defp release_reader({reader, _caller}) do
    ref = Process.monitor(reader)
    :erlang.resume_process(reader)
    assert_receive {:DOWN, ^ref, :process, ^reader, :normal}
    assert RuntimeCase.eventually(fn -> Enum.all?(Disk.stuck(), &(&1.pid != reader)) end)
  end

  defp locked!(dir) do
    File.chmod!(dir, 0o000)
    on_exit(fn -> File.chmod(dir, 0o755) end)
  end
end
