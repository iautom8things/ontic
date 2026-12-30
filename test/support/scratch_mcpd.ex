defmodule Ontic.ScratchMcpd do
  @moduledoc """
  mcpd for Ontic's tests, in two forms, neither of them the live daemon on
  7425 (ontic.outbox.goldens_pinned, ontic.decision.test_tiers):

    * `stub!/1` (CI): a Req.Test stub for `Ontic.Req` that answers mcpd's
      MCP endpoint and its `/ontic/*` routes from the pinned goldens in
      test/fixtures/mcpd/, checks the bearer the way mcpd does, and tells the
      test about every `tools/call` and `/ontic` request. No socket opens.
    * `new!/1` and `start!/1` (`make e2e` on homebox): a scratch daemon
      from stage M's release (`MCPD_E2E_RELEASE`, or the installed
      ~/.local/lib/mcpd/current) on a free port with its own config dir,
      state dir and release tmp, an opener that opens nothing, and the test
      VM's Erlang install counted as an Ontic release, so mcpd verifies this
      VM's pid as client ontic. It is killed when the test exits.
  """
  import ExUnit.Assertions

  @fixtures "test/fixtures/mcpd"
  @key "test-ontic-key-not-a-secret"
  @token "mcpd-test-client-token"
  @base_url "http://127.0.0.1:47425"

  @doc "test/fixtures/mcpd, Ontic's copy of mcpd's goldens."
  @spec fixtures() :: Path.t()
  def fixtures, do: Path.expand(@fixtures)

  @doc "One golden, decoded: `golden!(\"cards_list\")`."
  @spec golden!(String.t()) :: map()
  def golden!(name),
    do: fixtures() |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()

  @doc "The client token the stub takes."
  @spec token() :: String.t()
  def token, do: @token

  @doc "The test key the goldens' bearer derives from (bearer.json)."
  @spec key() :: String.t()
  def key, do: @key

  ## The stub

  @doc """
  Stubs `Ontic.Req` with an mcpd that answers from the goldens and returns
  the client options that reach it: `[base_url:, dir:, token:]`, with
  `dir` a tmp mcpd config dir holding ontic.key.

  Every `tools/call` reaches the calling test as `{:mcpd, :tools_call,
  call}` and every `/ontic` request as `{:mcpd, :ontic, request}`, each a
  map with `:method`, `:path`, `:headers` and `:body` (a tools/call adds
  `:mount`, `:name`, `:arguments` and `:meta`). Handlers, each optional:

    * `:tools_call` - `fn call -> result` with the MCP result map, or
      `{:transport_error, reason}`. By default the call waits until the
      test releases it: the call's process sends `{:mcpd, :waiting, pid,
      call}` and waits for `{:release, result}`.
    * `:cards` - `fn -> body | {status, body}`; default the cards_list golden.
    * `:decide` - `fn body -> {status, body}`; default the golden whose
      request body equals it, else an approve answer naming the hold.
    * `:outcome` - `fn ref -> body`; default `unknown`.
    * `:close_session` - `fn sid, body -> {status, body}`; defaults to the close goldens.
    * `:reconcile_sessions` - `fn body -> {status, body}`; defaults to the reconcile golden.

  `:cards`, `:decide` and `:outcome` may answer `{:transport_error, reason}`
  for an mcpd that cannot be reached.
    * `:bearer` - the bearer mcpd takes; default the one the key derives.

  The Sender's calls still running when the test exits are stopped.
  """
  @spec stub!(map()) :: keyword()
  def stub!(handlers \\ %{}) do
    dir = Ontic.TestTmp.dir!("mcpd-config")
    File.write!(Path.join(dir, "ontic.key"), @key <> "\n")
    test = self()
    bearer = Map.get(handlers, :bearer, Ontic.Mcpd.Keys.derive(@key))

    Req.Test.stub(Ontic.Req, fn conn -> handle(conn, test, handlers, bearer) end)

    ExUnit.Callbacks.on_exit(fn -> kill_sender_tasks_for(test) end)

    [base_url: @base_url, dir: dir, token: @token]
  end

  defp kill_sender_tasks_for(caller) do
    for pid <- Task.Supervisor.children(Ontic.Holds.Sender),
        owned_by?(pid, caller),
        do: Process.exit(pid, :kill)
  end

  defp owned_by?(pid, caller) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} -> caller in Keyword.get(dict, :"$callers", [])
      nil -> false
    end
  end

  @doc "Lets `pid` (a poller started by the test) reach the test's stub."
  @spec allow(pid()) :: :ok
  def allow(pid) do
    ExUnit.Callbacks.on_exit(fn -> kill_sender_tasks_for(pid) end)
    Req.Test.allow(Ontic.Req, self(), pid)
  end

  @doc "An MCP tools/call result with one text block."
  @spec result(String.t(), boolean()) :: map()
  def result(text, error? \\ false),
    do: %{"content" => [%{"type" => "text", "text" => text}], "isError" => error?}

  defp handle(conn, test, handlers, bearer) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = if raw == "", do: nil, else: Jason.decode!(raw)

    request = %{
      method: conn.method,
      path: conn.request_path,
      headers: Map.new(conn.req_headers),
      body: body
    }

    case conn.path_info do
      ["mcp", mount] -> mcp(conn, test, mount, request, handlers)
      ["ontic" | route] -> ontic(conn, test, route, request, handlers, bearer)
      _other -> Plug.Conn.send_resp(conn, 404, "")
    end
  end

  defp mcp(conn, _test, mount, %{body: %{"method" => "initialize", "id" => id}}, _handlers) do
    conn
    |> Plug.Conn.put_resp_header("mcp-session-id", "mcpd-session-#{mount}")
    |> rpc(id, %{"protocolVersion" => "2025-11-25", "capabilities" => %{"tools" => %{}}})
  end

  defp mcp(conn, _test, _mount, %{body: %{"method" => "notifications/initialized"}}, _handlers),
    do: Plug.Conn.send_resp(conn, 202, "")

  defp mcp(
         conn,
         test,
         mount,
         %{body: %{"method" => "tools/call", "id" => id}} = request,
         handlers
       ) do
    params = request.body["params"]

    call =
      Map.merge(request, %{
        mount: mount,
        name: params["name"],
        arguments: params["arguments"],
        meta: get_in(params, ["_meta", "ontic"])
      })

    send(test, {:mcpd, :tools_call, call})

    case Map.get(handlers, :tools_call, &wait(test, &1)).(call) do
      {:transport_error, reason} ->
        Req.Test.transport_error(conn, reason)

      result ->
        message = Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result})

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, "event: message\ndata: #{message}\n\n")
    end
  end

  defp wait(test, call) do
    send(test, {:mcpd, :waiting, self(), call})
    ref = Process.monitor(test)

    # A call the test never answered ends with the test, quietly, so no
    # settle runs after the test's database owner is gone.
    receive do
      {:release, result} -> result
      {:DOWN, ^ref, :process, _pid, _reason} -> exit(:shutdown)
    end
  end

  defp rpc(conn, id, result),
    do: Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => id, "result" => result})

  defp ontic(conn, test, route, request, handlers, bearer) do
    send(test, {:mcpd, :ontic, request})

    if request.headers["authorization"] == "Bearer " <> bearer do
      case route(route, request, handlers) do
        {:transport_error, reason} ->
          Req.Test.transport_error(conn, reason)

        {status, body} ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(status, Jason.encode!(body))
      end
    else
      wrong = golden!("wrong_bearer")["response"]

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(wrong["status"], wrong["body"])
    end
  end

  defp route(["cards"], _request, handlers) do
    case Map.get(handlers, :cards, fn -> golden!("cards_list")["response"]["body"] end).() do
      {:transport_error, reason} -> {:transport_error, reason}
      {status, body} -> {status, body}
      body -> {200, body}
    end
  end

  defp route(["cards", "decide"], %{body: body}, handlers) do
    Map.get(handlers, :decide, &decide_golden/1).(body)
  end

  defp route(["holds", ref], _request, handlers) do
    case Map.get(handlers, :outcome, &%{"hold" => &1, "state" => "unknown"}).(ref) do
      {:transport_error, reason} -> {:transport_error, reason}
      body -> {200, body}
    end
  end

  defp route(["sessions", sid, "close"], %{body: body}, handlers) do
    Map.get(handlers, :close_session, &close_golden/2).(sid, body)
  end

  defp route(["sessions", "reconcile"], %{body: body}, handlers) do
    Map.get(handlers, :reconcile_sessions, fn _body -> response("session_reconcile") end).(body)
  end

  defp close_golden(sid, _body) do
    case Ecto.UUID.cast(sid) do
      {:ok, _sid} -> response("session_close")
      :error -> response("session_bad_request")
    end
  end

  defp response(name) do
    %{"status" => status, "body" => body} = golden!(name)["response"]
    {status, body}
  end

  @decides ~w(decide_approve_by_hold decide_bad_request decide_digest_mismatch decide_not_found
              decide_reject_by_card decide_reject_by_hold decide_short_name_missing decide_short_name_wrong
              decide_withdraw_by_hold)

  @doc "The golden answer to a decide body, or an approve naming its hold."
  @spec decide_golden(map()) :: {pos_integer(), map()}
  def decide_golden(body) do
    Enum.find_value(@decides, fn name ->
      golden = golden!(name)

      if golden["request"]["body"] == body,
        do: {golden["response"]["status"], golden["response"]["body"]}
    end) ||
      {200,
       %{
         "ok" => true,
         "card" => body["card"],
         "hold" => body["hold"],
         "decision" => body["decision"]
       }}
  end

  ## The scratch daemon

  @enforce_keys [:release, :dir, :port]
  defstruct [:release, :dir, :port, :pid]

  @type t :: %__MODULE__{
          release: Path.t(),
          dir: Path.t(),
          port: pos_integer(),
          pid: String.t() | nil
        }

  @doc """
  A scratch daemon's dirs under `dir` on a free port, not started: a config
  dir with a fresh client token, admin token and UI key, and only the
  `mcpd-selftest` mount.
  """
  @spec new!(Path.t()) :: t()
  def new!(dir) do
    release =
      System.get_env("MCPD_E2E_RELEASE") ||
        Path.join(Ontic.TestTripwire.real_home(), ".local/lib/mcpd/current")

    assert File.exists?(Path.join(release, "bin/mcpd")), "no mcpd release at #{release}"

    config = Path.join(dir, "config")
    File.mkdir_p!(config)
    File.chmod!(config, 0o700)

    for name <- ~w(token admin.token ui.key) do
      path = Path.join(config, name)
      File.write!(path, Base.encode16(:crypto.strong_rand_bytes(32), case: :lower))
      File.chmod!(path, 0o600)
    end

    File.write!(Path.join(config, "config.json"), ~s({"mounts": {"mcpd-selftest": {}}}))
    port = free_port()
    refute port == 7425
    %__MODULE__{release: release, dir: dir, port: port}
  end

  @doc "Starts the daemon, waits for /healthz and kills it when the test exits."
  @spec start!(t()) :: t()
  def start!(%__MODULE__{} = scratch) do
    log = Path.join(scratch.dir, "daemon.log")

    {pid, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          ~s(nohup "$0" start >>"$1" 2>&1 </dev/null & echo $!),
          Path.join(scratch.release, "bin/mcpd"),
          log
        ],
        env: env(scratch)
      )

    scratch = %{scratch | pid: String.trim(pid)}

    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("kill", ["-KILL", scratch.pid], stderr_to_stdout: true)
    end)

    deadline = System.monotonic_time(:millisecond) + 30_000
    wait_healthy!(scratch, deadline, log)
    scratch
  end

  defp wait_healthy!(scratch, deadline, log) do
    case Req.get(base_url(scratch) <> "/healthz", retry: false, receive_timeout: 1_000) do
      {:ok, %{status: 200}} ->
        :ok

      _not_yet ->
        if System.monotonic_time(:millisecond) > deadline do
          tail = log |> File.read!() |> String.split("\n") |> Enum.take(-40) |> Enum.join("\n")
          flunk("scratch mcpd never answered /healthz. The end of its log:\n" <> tail)
        end

        Process.sleep(200)
        wait_healthy!(scratch, deadline, log)
    end
  end

  @doc "The client options that reach the scratch daemon."
  @spec client_opts(t()) :: keyword()
  def client_opts(scratch), do: [base_url: base_url(scratch), dir: config_dir(scratch)]

  @doc "The scratch daemon's base URL."
  @spec base_url(t()) :: String.t()
  def base_url(scratch), do: "http://127.0.0.1:#{scratch.port}"

  @doc "Its config dir, where token and ontic.key live."
  @spec config_dir(t()) :: Path.t()
  def config_dir(scratch), do: Path.join(scratch.dir, "config")

  @doc "Its approval audit lines, decoded."
  @spec audit(t()) :: [map()]
  def audit(scratch) do
    path = Path.join([scratch.dir, "state", "audit.jsonl"])

    if(File.exists?(path), do: File.read!(path), else: "")
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, %{} = entry} -> [entry]
        _ -> []
      end
    end)
  end

  # The release keeps its own tmp; the test VM's Erlang install counts as
  # an Ontic release; the opener opens nothing on the desktop.
  defp env(scratch) do
    otp_root = :code.root_dir() |> List.to_string() |> Path.dirname()
    tmp = Path.join(scratch.dir, "release-tmp")
    File.mkdir_p!(tmp)

    [{"RELEASE_SYS_CONFIG", sys_config!(scratch, otp_root)} | daemon_env(scratch, tmp)]
  end

  defp daemon_env(scratch, tmp) do
    [
      {"MCPD_PORT", to_string(scratch.port)},
      {"MCPD_CONFIG_DIR", config_dir(scratch)},
      {"MCPD_STATE_DIR", Path.join(scratch.dir, "state")},
      {"RELEASE_TMP", tmp}
    ]
  end

  # The release's own sys.config with two keys changed: the dir whose
  # beam.smp counts as an Ontic release, and an opener that opens nothing.
  defp sys_config!(scratch, otp_root) do
    [source] = Path.wildcard(Path.join(scratch.release, "releases/*/sys.config"))
    {:ok, [config]} = :file.consult(String.to_charlist(source))

    config =
      update_in(config, [Access.filter(&match?({:mcpd, _}, &1)), Access.elem(1)], fn mcpd ->
        mcpd
        |> Keyword.update!(Mcpd.Core.Principals, &Keyword.put(&1, :ontic_releases, otp_root))
        |> Keyword.update!(Mcpd.Core.Opener, &Keyword.put(&1, :command, ["/usr/bin/true"]))
      end)

    path = Path.join(scratch.dir, "sys")
    File.write!(path <> ".config", :io_lib.format(~c"~p.~n", [config]))
    path
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
