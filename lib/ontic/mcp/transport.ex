defmodule Ontic.Mcp.Transport do
  @moduledoc "One MCP session per call. A lost response never triggers a second request."

  # What the server may answer. The first one is asked for.
  @versions ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  @timeout to_timeout(second: 5)
  @read_timeout to_timeout(second: 30)
  @max_line 1_048_576
  @max_error 1_000

  def call(_, _, arguments) when not is_non_struct_map(arguments),
    do: {:error, :invalid_arguments}

  def call(transport, name, arguments) do
    transport
    |> run(fn session ->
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
    timeout = Keyword.get(Ontic.Env.get(__MODULE__, []), :read_timeout, @read_timeout)

    within(timeout, fn ->
      exchange(transport, timeout, fn session ->
        case request(session, 2, "tools/call", %{name: name, arguments: arguments}) do
          {:ok, %{"isError" => true} = result, _} -> {:error, {:tool, error_text(result)}}
          {:ok, result, _} -> {:ok, result}
          error -> error
        end
      end)
    end)
  end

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
  def tools(transport), do: transport |> run(&pages(&1, 2, %{}, [])) |> own_words()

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
  defp run({:http, _} = transport, work),
    do: within(@timeout, fn -> exchange(transport, @timeout, work) end)

  defp run(transport, work), do: exchange(transport, @timeout, work)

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
  defp exchange(transport, timeout, work) do
    with {:ok, conn} <- open(transport, timeout) do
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
          {:error, :too_long} = error -> error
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

  defp open(transport, timeout) do
    if valid?(transport), do: connect(transport, timeout), else: {:error, :invalid_mount}
  end

  defp connect({:stdio, executable, args}, timeout) do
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

    {:ok, {port, timeout}}
  end

  defp connect({:http, url}, timeout),
    do: {:ok, {url, [{"accept", "application/json, text/event-stream"}], timeout}}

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
      after
        timeout -> :error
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
