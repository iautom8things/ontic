defmodule Ontic.LinuxPlatformTest do
  use OnticWeb.ConnCase, async: true
  @moduletag :host
  if :os.type() != {:unix, :linux}, do: @moduletag(skip: "Linux host")

  alias Ontic.{Archive, Paths}
  alias Ontic.Runtime.Reaper
  alias OnticWeb.Plugs.{TailnetUser, TrustedProxy}

  @tag spec: "ontic.platform.linux_host"
  test "pidfd reaper refuses numeric signal fallback, kills setsid child, and spares unrelated shells" do
    fallback_script = """
    import errno, os, runpy, sys
    main = runpy.run_path(sys.argv[1])["main"]
    def forbidden(*args):
        raise AssertionError("unexpected numeric signal")
    os.kill = forbidden
    for reason in (errno.ENOSYS, errno.EPERM, errno.ESRCH):
        def blocked(pid):
            raise OSError(reason, "blocked")
        os.pidfd_open = blocked
        assert main(["999:42"]) == (0 if reason == errno.ESRCH else reason)
    del os.pidfd_open
    assert main(["999:42"]) == errno.ENOSYS
    """

    helper = Application.app_dir(:ontic, "priv/bin/ontic-reap.py")
    assert {_, 0} = System.cmd("/usr/bin/python3", ["-IS", "-c", fallback_script, helper])

    id = Ecto.UUID.generate()
    cwd = Ontic.TestTmp.dir!("checkout")

    script = """
    import os, pty, subprocess
    terminal, master = pty.fork()
    if terminal == 0:
        os.write(1, b"ready")
        os.execl("/bin/sleep", "sleep", "60")
    os.read(master, 5)
    child = subprocess.Popen(["/bin/sleep", "60"], start_new_session=True,
      env=dict(os.environ, ONTIC_SESSION="#{id}"))
    print(child.pid, flush=True)
    try:
        assert child.wait(timeout=15) == -9
        assert os.waitpid(terminal, os.WNOHANG) == (0, 0)
    finally:
        child.kill()
        if os.waitpid(terminal, os.WNOHANG) == (0, 0):
            os.kill(terminal, 9)
            os.waitpid(terminal, 0)
        os.close(master)
    """

    shell =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        cd: cwd,
        args: ["-c", script]
      ])

    assert_receive {^shell, {:data, bytes}}
    pid = String.to_integer(String.trim(bytes))
    assert [%{pid: ^pid}] = Reaper.leftovers(id, cwd, nil)
    {procs, _, _} = Reaper.Proc.snapshot("/proc", false)
    stale = update_in(procs, [pid, :start], &(&1 + 1))
    assert Reaper.Proc.signal([pid], stale, 2000) == MapSet.new()
    assert [%{pid: ^pid}] = Reaper.reap(id, cwd)
    assert_receive {^shell, {:exit_status, 0}}
    assert [] == Reaper.leftovers(id, cwd, nil)
  end

  @tag spec: "ontic.platform.linux_host"
  @tag spec: "ontic.platform.trusted_proxy"
  test "host archive detects rewritten transcripts and mobile ingress requires opt-in before login redirect" do
    root = Ontic.TestTmp.dir!("linux-archive")
    Ontic.TestEnv.put(Paths, Keyword.put(Ontic.Env.get(Paths), :state, root))
    project = Ontic.Projects.get_by_slug("triage", as: :owner)
    src = Path.join(root, "a.jsonl")
    File.write!(src, "{}\n")
    backend = Archive.Freeze.default(:os.type())
    assert backend == Archive.Freeze.Verified
    assert {:ok, %{files: [file]}} = Archive.import(project, [src], freeze: backend)
    assert Bitwise.band(File.stat!(file.path).mode, 0o777) == 0o444
    assert {:ok, _} = Ontic.Backfill.Reader.file_records(file)
    File.chmod!(file.path, 0o600)
    File.write!(file.path, "[]\n")
    assert {:error, _} = Ontic.Backfill.Reader.file_records(file)

    secret = String.duplicate("a", 32)

    conn =
      %{build_conn() | host: "phone.example", port: 443}
      |> put_req_header("x-forwarded-proto", "https")
      |> put_req_header("x-ontic-proxy-token", secret)

    assert response(get(conn, "/"), 403)

    Ontic.TestEnv.put(TailnetUser,
      trusted_proxy: TrustedProxy.config!("https://phone.example", secret)
    )

    assert redirected_to(get(conn, "/")) == "/login"
  end
end
