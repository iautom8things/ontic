defmodule Ontic.Mcp.Transport do
  @moduledoc "One MCP session per call. A lost response never triggers a second request."

  # What the server may answer. The first one is asked for.
  @versions ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  @timeout to_timeout(second: 5)

  def call(_, _, arguments) when not is_non_struct_map(arguments),
    do: {:error, :invalid_arguments}

  def call(transport, name, arguments) do
    run(transport, fn session ->
      with {:ok, result, _} <-
             request(session, 2, "tools/call", %{name: name, arguments: arguments}),
           false <- Map.get(result, "isError", false),
           do: {:ok, result}
    end)
  end

  @doc "The tools the server at `transport` lists, as it describes them."
  @spec tools(tuple()) :: {:ok, [map()]} | {:error, atom()}
  def tools(transport), do: run(transport, &pages(&1, 2, %{}, []))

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

      _ ->
        :error
    end
  end

  # A trickle of response bytes keeps Finch's inactivity timer alive.
  defp run({:http, _} = transport, work) do
    task = Task.async(fn -> exchange(transport, work) end)

    case Task.yield(task, @timeout) do
      {:ok, result} ->
        result

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  defp run(transport, work), do: exchange(transport, work)

  defp exchange(transport, work) do
    with {:ok, conn} <- open(transport) do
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
          _ -> {:error, :unknown}
        end
      after
        if is_port(conn), do: close(conn)
      end
    end
  rescue
    _ -> {:error, :unknown}
  catch
    :exit, _ -> {:error, :unknown}
  end

  # Over HTTP each request after the first names the version both sides speak.
  defp agree({url, headers}, version), do: {url, [{"mcp-protocol-version", version} | headers]}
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

  defp open(transport) do
    if valid?(transport), do: connect(transport), else: {:error, :invalid_mount}
  end

  defp connect({:stdio, executable, args}) do
    unset =
      for {name, _} <- System.get_env(),
          name not in ~w(PATH HOME LANG),
          do: {String.to_charlist(name), false}

    # The shell only redirects stderr. Executable and arguments are positional.
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        {:line, 1_048_576},
        {:env, unset},
        {:args,
         [
           "-c",
           ~S(exec /usr/bin/env -i "PATH=$PATH" "HOME=$HOME" "LANG=$LANG" "$@" 2>/dev/null),
           "ontic-mcp",
           executable | args
         ]}
      ])

    {:ok, port}
  end

  defp connect({:http, url}),
    do: {:ok, {url, [{"accept", "application/json, text/event-stream"}]}}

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

  defp send_message(port, id, msg) when is_port(port) do
    Port.command(port, [Jason.encode!(msg), "\n"])

    if id do
      receive do
        {^port, {:data, {:eol, line}}} -> result(Jason.decode!(line), id, port)
        {^port, _} -> :error
      after
        @timeout -> :error
      end
    else
      :ok
    end
  end

  defp send_message({url, headers}, id, msg) do
    case Req.post(url,
           headers: headers,
           json: msg,
           retry: false,
           redirect: false,
           receive_timeout: @timeout,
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

        result(body, id, {url, headers})

      _ ->
        :error
    end
  end

  defp result(%{"jsonrpc" => "2.0", "id" => id, "result" => result} = reply, id, conn)
       when is_non_struct_map(reply) and is_non_struct_map(result),
       do: {:ok, result, conn}

  defp result(_, _, _), do: :error
end
