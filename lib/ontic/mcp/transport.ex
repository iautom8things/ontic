defmodule Ontic.Mcp.Transport do
  @moduledoc "One MCP session per call. A lost response never triggers a second request."

  alias Ontic.Ops.Cmd

  # What the server may answer. The first one is asked for.
  @versions ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  @timeout to_timeout(second: 5)
  @read_timeout to_timeout(second: 30)
  # How long a server may take to leave once its input is closed. One that sends an
  # approved draft may still be at it, and nothing sends that draft again.
  @grace to_timeout(second: 1)
  @draft_grace to_timeout(second: 60)
  @max_line 1_048_576
  @max_error 1_000

  def call(_, _, arguments) when not is_non_struct_map(arguments),
    do: {:error, :invalid_arguments}

  def call(transport, name, arguments) do
    transport
    |> run(setting(:draft_grace, @draft_grace), fn session ->
      with {:ok, result, _} <-
             request(session, 2, "tools/call", %{name: name, arguments: arguments}),
           false <- Map.get(result, "isError", false),
           do: {:ok, result}
    end)
    |> own_words()
  end

  @doc """
  One read for an agent. It has 30 seconds from the start of the server to its
  answer, in a process of its own. `{:tool, text}` holds the server's own words
  about what went wrong, at most 1,000 characters of them, and `:too_long` says
  that a line of a stdio server was over 1 MiB.
  """
  @spec read(tuple(), String.t(), term()) ::
          {:ok, map()} | {:error, {:tool, String.t()} | :too_long | :timeout | atom()}
  def read(_, _, arguments) when not is_non_struct_map(arguments),
    do: {:error, :invalid_arguments}

  def read(transport, name, arguments) do
    timeout = setting(:read_timeout, @read_timeout)

    within(timeout, fn ->
      exchange(transport, timeout, @grace, fn session ->
        case request(session, 2, "tools/call", %{name: name, arguments: arguments}) do
          {:ok, %{"isError" => true} = result, _} -> {:error, {:tool, error_text(result)}}
          {:ok, result, _} -> {:ok, result}
          error -> error
        end
      end)
    end)
  end

  defp setting(key, default), do: Keyword.get(Ontic.Env.get(__MODULE__, []), key, default)

  defp error_text(%{"content" => content}) when is_list(content) do
    for(%{"type" => "text", "text" => text} when is_binary(text) <- content, do: text)
    |> Enum.join("\n")
    |> cut()
  end

  defp error_text(_result), do: ""

  defp cut(text) do
    text = String.trim(text)

    if String.length(text) > @max_error,
      do: String.slice(text, 0, @max_error) <> "…",
      else: text
  end

  # A server's words go to the agent that asked, never into a log or onto a page.
  defp own_words({:error, {:tool, _text}}), do: {:error, :unknown}
  defp own_words(result), do: result

  @doc "The tools the server at `transport` lists, as it describes them."
  @spec tools(tuple()) :: {:ok, [map()]} | {:error, atom()}
  def tools(transport), do: transport |> run(@grace, &pages(&1, 2, %{}, [])) |> own_words()

  defp pages(_session, id, _params, _tools) when id > 20, do: {:error, :too_many_tools}

  defp pages(session, id, params, tools) do
    case request(session, id, "tools/list", params) do
      {:ok, %{"tools" => page} = result, session} when is_list(page) ->
        case result["nextCursor"] do
          cursor when is_binary(cursor) and cursor != "" ->
            pages(session, id + 1, %{cursor: cursor}, tools ++ page)

          _last ->
            {:ok, tools ++ page}
        end

      other ->
        other
    end
  end

  # A trickle of response bytes keeps Finch's inactivity timer alive.
  defp run({:http, _} = transport, grace, work),
    do: within(@timeout, fn -> exchange(transport, @timeout, grace, work) end)

  defp run(transport, grace, work),
    do: within(:infinity, fn -> exchange(transport, @timeout, grace, work) end)

  # The work has a process of its own. The port of a stdio server is linked to it, and a server
  # that quits before it read a request ends that port with `:epipe`.
  defp within(timeout, work) do
    task = Task.async(work)

    case Task.yield(task, timeout) do
      {:ok, result} ->
        result

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  # `timeout` is how long one answer may take.
  defp exchange(transport, timeout, grace, work) do
    with {:ok, conn} <- open(transport, timeout, grace) do
      try do
        init = %{
          protocolVersion: hd(@versions),
          capabilities: %{},
          clientInfo: %{name: "ontic", version: "1"}
        }

        with {:ok, %{"protocolVersion" => version}, session} when version in @versions <-
               request(conn, 1, "initialize", init),
             session = agree(session, version),
             :ok <- request(session, nil, "notifications/initialized", %{}),
             {:ok, result} <- work.(session) do
          {:ok, result}
        else
          {:error, {:tool, _text}} = error -> error
          {:error, late_or_long} = error when late_or_long in [:timeout, :too_long] -> error
          _ -> {:error, :unknown}
        end
      after
        with {port, _timeout} when is_port(port) <- conn, do: close(port)
      end
    end
  rescue
    _ -> {:error, :unknown}
  catch
    :exit, _ -> {:error, :unknown}
  end

  # Over HTTP each request after the first names the version both sides speak.
  defp agree({url, headers, timeout}, version),
    do: {url, [{"mcp-protocol-version", version} | headers], timeout}

  defp agree(port, _version), do: port

  def valid?({:stdio, "/" <> _ = executable, args}), do: valid_args?([executable | args])

  def valid?({:http, url}) do
    with true <- valid_string?(url),
         {:ok, %URI{userinfo: nil} = uri} <- URI.new(url) do
      uri.scheme in ["http", "https"] and uri.host in ["127.0.0.1", "::1", "localhost"] and
        is_integer(uri.port) and uri.port in 1..65_535
    else
      _ -> false
    end
  end

  def valid?(_), do: false

  defp valid_args?([]), do: true
  defp valid_args?([arg | rest]), do: valid_string?(arg) and valid_args?(rest)
  defp valid_args?(_), do: false

  defp valid_string?(value),
    do: is_binary(value) and String.valid?(value) and not String.contains?(value, <<0>>)

  defp open(transport, timeout, grace) do
    if valid?(transport), do: connect(transport, timeout, grace), else: {:error, :invalid_mount}
  end

  defp connect({:stdio, executable, args}, timeout, grace) do
    Process.flag(:trap_exit, true)

    unset =
      for {name, _} <- System.get_env(),
          name not in ~w(PATH HOME LANG),
          do: {String.to_charlist(name), false}

    # The shell only redirects stderr. Executable and arguments are positional.
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        {:line, @max_line},
        {:env, unset},
        {:args,
         [
           "-c",
           ~S(exec /usr/bin/env -i "PATH=$PATH" "HOME=$HOME" "LANG=$LANG" "$@" 2>/dev/null),
           "ontic-mcp",
           executable | args
         ]}
      ])

    with {:os_pid, pid} <- Port.info(port, :os_pid),
         do: spawn(fn -> see_off(port, pid, grace) end)

    {:ok, {port, timeout}}
  end

  defp connect({:http, url}, timeout, _grace),
    do: {:ok, {url, [{"accept", "application/json, text/event-stream"}], timeout}}

  # The port closes when the call is over, when it ran out of time and when the
  # caller died. A server that does not leave then is ended with the children it
  # started: it leads a process group of its own. Nobody waits for this.
  defp see_off(port, pid, grace) do
    ref = :erlang.monitor(:port, port)
    started = List.keyfind(group(pid), pid, 0)

    receive do
      {:DOWN, ^ref, :port, _port, _reason} -> :ok
    end

    with :still_there <- leaves(pid, started, grace),
         :still_there <- signal(pid, "-TERM", started) do
      signal(pid, "-KILL", started)
    end
  end

  defp signal(pid, name, started) do
    Cmd.run_leaf("/bin/kill", [name, "--", "-#{pid}"], timeout: @timeout, stderr_to_stdout: true)
    leaves(pid, started, @grace)
  end

  defp leaves(pid, started, left) do
    pause = if left > @timeout, do: 1_000, else: min(left, 100)
    Process.sleep(pause)

    cond do
      not ours?(pid, group(pid), started) -> :gone
      left <= pause -> :still_there
      true -> leaves(pid, started, left - pause)
    end
  end

  # The number of a group stays taken while one member lives. Only once all are gone
  # can another program get it, and that one started at another time.
  defp ours?(_pid, [], _started), do: false

  defp ours?(pid, members, started) do
    case List.keyfind(members, pid, 0) do
      nil -> true
      leader -> leader == started
    end
  end

  # `pid` and the members of the group it leads, each with its start time.
  defp group(pid) do
    case Cmd.run_leaf("/bin/ps", ["-A", "-o", "pid=,pgid=,lstart="], timeout: @timeout) do
      {:ok, {out, 0}} ->
        for line <- String.split(out, "\n"),
            [member, group | start] <- [String.split(line)],
            # Right after its start the server may not lead its group yet.
            Integer.to_string(pid) in [member, group],
            do: {String.to_integer(member), start}

      _failed ->
        []
    end
  end

  defp close(port) do
    ref = :erlang.monitor(:port, port)

    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    receive do
      {:DOWN, ^ref, :port, ^port, _} -> drain(port)
    end
  end

  defp drain(port) do
    receive do
      {^port, _} -> drain(port)
      {:EXIT, ^port, _} -> drain(port)
    after
      0 -> :ok
    end
  end

  defp request(conn, id, method, params) do
    msg = %{jsonrpc: "2.0", method: method, params: params}
    send_message(conn, id, if(id, do: Map.put(msg, :id, id), else: msg))
  end

  defp send_message({port, timeout} = conn, id, msg) do
    Port.command(port, [Jason.encode!(msg), "\n"])

    if id do
      receive do
        {^port, {:data, {:eol, line}}} -> result(Jason.decode!(line), id, conn)
        {^port, {:data, {:noeol, _part}}} -> {:error, :too_long}
        {^port, _} -> :error
        # The server quit, or whoever asked is gone.
        {:EXIT, _port_or_caller, _reason} -> :error
      after
        timeout -> {:error, :timeout}
      end
    else
      :ok
    end
  end

  defp send_message({url, headers, timeout}, id, msg) do
    case Req.post(url,
           headers: headers,
           json: msg,
           retry: false,
           redirect: false,
           receive_timeout: timeout,
           connect_options: [timeout: @timeout]
         ) do
      {:ok, %{status: 202}} when is_nil(id) ->
        :ok

      {:ok, %{status: 200, body: body} = response} when not is_nil(id) ->
        headers =
          if id == 1 do
            session =
              for value <- Req.Response.get_header(response, "mcp-session-id"),
                  do: {"mcp-session-id", value}

            session ++ headers
          else
            headers
          end

        result(body, id, {url, headers, timeout})

      _ ->
        :error
    end
  end

  defp result(%{"jsonrpc" => "2.0", "id" => id, "result" => result} = reply, id, conn)
       when is_non_struct_map(reply) and is_non_struct_map(result),
       do: {:ok, result, conn}

  defp result(%{"id" => id, "error" => %{"message" => text}}, id, _conn) when is_binary(text),
    do: {:error, {:tool, cut(text)}}

  defp result(_, _, _), do: :error
end
