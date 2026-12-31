defmodule Ontic.Mcp.Servers do
  @moduledoc """
  The local MCP servers the owner added in Settings
  (ontic.platform.local_mcp_servers), in `mcp_servers.json` in the config
  directory: an object that holds, under each server's name,

      {"domains": ["work"], "command": ["/opt/bin/driver", "--quiet"],
       "reads": {"inspect": {"type": "object"}}}

  with `"url": "http://127.0.0.1:8000/mcp"` in place of `command` for one that
  listens on this machine. `writes` and `receipt`, written by hand, mean what
  they mean to `Ontic.Mcp.Mounts`, which reads this file on every use, so a
  change needs no restart.
  """

  alias Ontic.HostFiles
  alias Ontic.Mcp.{Policy, Transport}

  @domains %{"work" => :work, "personal" => :personal}

  # Undo shows for a few seconds. The copy of a removed server goes soon after it.
  @undo_ms to_timeout(minute: 1)

  @type server :: %{
          name: String.t(),
          domains: [:work | :personal],
          run: String.t(),
          reads: %{String.t() => map()}
        }

  @spec path() :: Path.t()
  def path, do: Path.join(Ontic.Paths.config_dir(), "mcp_servers.json")

  @doc "The servers in the file by name, or why it can't be read."
  @spec list() :: {:ok, [server()]} | {:error, String.t()}
  def list do
    with {:ok, servers} <- HostFiles.read_json(path(), %{}) do
      {:ok, for({name, %{} = entry} <- Enum.sort(servers), do: server(name, entry))}
    end
  end

  defp server(name, entry) do
    %{name: name, domains: domains(entry), run: run_text(entry), reads: reads(entry)}
  end

  @doc "The servers as `Ontic.Mcp.Mounts` reads them. A file it can't read has none."
  @spec mounts() :: map()
  def mounts do
    case HostFiles.read_json(path(), %{}) do
      {:ok, servers} ->
        for {name, %{} = entry} <- servers, domain <- domains(entry), into: %{} do
          {{domain, name}, mount(entry)}
        end

      {:error, _reason} ->
        %{}
    end
  end

  defp mount(entry) do
    for {key, name} <- [writes: "writes", receipt: "receipt"],
        Map.has_key?(entry, name),
        into: %{transport: transport(entry), reads: reads(entry)},
        do: {key, entry[name]}
  end

  @doc """
  The transport of what the owner typed: a local http address, or a command
  with its arguments, whose program is looked up on the PATH.
  """
  @spec parse(String.t()) :: {:ok, tuple()} | {:error, String.t()}
  def parse(text) do
    case String.trim(text) do
      "" ->
        {:error, "Enter the command that starts it, or its address on this machine."}

      "http" <> rest = url when binary_part(rest, 0, min(byte_size(rest), 1)) in [":", "s"] ->
        if Transport.valid?({:http, url}),
          do: {:ok, {:http, url}},
          else: {:error, "Use an address on this machine, such as http://127.0.0.1:8000/mcp."}

      command ->
        parse_command(command)
    end
  end

  defp parse_command(command) do
    with [program | args] <- OptionParser.split(command),
         path when is_binary(path) <- System.find_executable(program),
         transport = {:stdio, Path.expand(path), args},
         true <- Transport.valid?(transport) do
      {:ok, transport}
    else
      _none -> {:error, "This machine has no such program. Try its full path."}
    end
  rescue
    _unclosed_quote -> {:error, "A quote in the command is not closed."}
  end

  @doc "Asks the server for its tools. `read_only?` is what the server says of itself."
  @spec tools(tuple()) :: {:ok, [map()]} | {:error, String.t()}
  def tools(transport) do
    case Transport.tools(transport) do
      {:ok, tools} ->
        {:ok,
         for %{"name" => name} = tool <- tools, Policy.valid_name?(name) do
           %{
             name: name,
             description: text(tool["description"]),
             schema: schema(tool["inputSchema"]),
             read_only?: match?(%{"annotations" => %{"readOnlyHint" => true}}, tool)
           }
         end}

      {:error, :timeout} ->
        {:error, "It did not answer within 5 seconds. Try again."}

      {:error, _reason} ->
        {:error, "It started no MCP session. Check that it runs in a terminal, then try again."}
    end
  end

  @doc """
  Whether agents can call `tool` of server `name` as a read. A tool that sends
  something goes through a sign-off instead, and a harness takes a name of at
  most 64 plain characters.
  """
  @spec readable?(String.t(), String.t()) :: boolean()
  def readable?(name, tool) do
    not Ontic.Holds.Draft.outbound_tool?(tool) and
      "local_#{name}_#{tool}" =~ ~r/\A[a-zA-Z0-9_-]{1,64}\z/
  end

  @doc """
  Adds a server, or changes the one with that name when `new?` is false. Its
  other keys stay, and with no `run` so does what starts it.
  """
  @spec save(boolean(), %{
          name: String.t(),
          run: String.t() | nil,
          domains: [String.t()],
          reads: %{String.t() => map()}
        }) :: :ok | {:error, %{atom() => String.t()}}
  def save(new?, server) do
    with :ok <- check(server),
         {:ok, transport} <- parsed(server.run) do
      HostFiles.update_json(path(), %{}, fn servers ->
        cond do
          new? and Map.has_key?(servers, server.name) ->
            {:error, %{name: "A server with that name is here already."}}

          transport == nil and not Map.has_key?(servers, server.name) ->
            {:error, %{base: "That server is not there any more."}}

          true ->
            entry =
              (servers[server.name] || %{})
              |> started_by(transport)
              |> Map.merge(%{"domains" => server.domains, "reads" => server.reads})

            {:ok, Map.put(servers, server.name, entry)}
        end
      end)
    end
    |> case do
      {:error, text} when is_binary(text) -> {:error, %{base: text}}
      result -> result
    end
  end

  @doc "Removes a server. Agents lose its reads at once."
  @spec remove(String.t()) :: :ok | {:error, String.t()}
  def remove(name), do: HostFiles.update_json(path(), %{}, &{:ok, Map.delete(&1, name)})

  @doc "Takes back `remove/1` from the copy it kept."
  @spec restore(String.t()) :: :ok | {:error, String.t()}
  def restore(name) do
    with {:ok, %{^name => entry}} <- HostFiles.read_json(HostFiles.backup(path()), %{}) do
      HostFiles.update_json(path(), %{}, &{:ok, Map.put_new(&1, name, entry)})
    else
      {:ok, _gone} -> {:error, "Ontic no longer has a copy of this server. Add it again."}
      {:error, text} -> {:error, text}
    end
  end

  @doc """
  Removes a server for the owner on another machine. The command can hold a key, so the copy for
  Undo goes a minute later.
  """
  @spec remove_for_now(String.t()) :: :ok | {:error, String.t()}
  def remove_for_now(name) do
    with :ok <- remove(name) do
      {:ok, _pid} =
        Task.Supervisor.start_child(Ontic.Mcp.Tasks, fn ->
          Process.sleep(@undo_ms)
          forget(name)
        end)

      :ok
    end
  end

  @doc "Deletes the copy that `remove/1` kept of `name`, unless the server is back."
  @spec forget(String.t()) :: :ok
  def forget(name) do
    if removed(name), do: File.rm(HostFiles.backup(path()))
    :ok
  end

  @doc "The server `name` that `restore/1` would bring back, or nil."
  @spec removed(String.t()) :: server() | nil
  def removed(name) do
    with {:ok, now} when not is_map_key(now, name) <- HostFiles.read_json(path(), %{}),
         {:ok, %{^name => %{} = entry}} <- HostFiles.read_json(HostFiles.backup(path()), %{}) do
      server(name, entry)
    else
      _none -> nil
    end
  end

  @doc "What is wrong with the name and the domains of a server, by field."
  @spec check(%{:name => String.t(), :domains => [String.t()], optional(any()) => any()}) ::
          :ok | {:error, %{atom() => String.t()}}
  def check(server) do
    errors =
      [
        name:
          if(not (server.name =~ ~r/\A[a-zA-Z0-9-]+\z/), do: "Use letters, digits and dashes."),
        domains: if(server.domains == [], do: "Pick at least one.")
      ]
      |> Enum.reject(fn {_field, error} -> is_nil(error) end)

    if errors == [], do: :ok, else: {:error, Map.new(errors)}
  end

  defp parsed(nil), do: {:ok, nil}

  defp parsed(run) do
    with {:error, text} <- parse(run), do: {:error, %{run: text}}
  end

  defp started_by(entry, nil), do: entry

  defp started_by(entry, transport),
    do: entry |> Map.drop(["command", "url"]) |> Map.merge(transport_entry(transport))

  defp transport_entry({:http, url}), do: %{"url" => url}
  defp transport_entry({:stdio, program, args}), do: %{"command" => [program | args]}

  defp transport(%{"url" => url}), do: {:http, url}
  defp transport(%{"command" => [program | args]}), do: {:stdio, program, args}
  defp transport(_entry), do: nil

  # Quotes an argument the way OptionParser.split/1 reads it back.
  defp run_text(%{"url" => url}) when is_binary(url), do: url

  defp run_text(%{"command" => command}) when is_list(command) do
    command
    |> Enum.filter(&is_binary/1)
    |> Enum.map_join(" ", fn arg ->
      if arg =~ ~r/\A[^\s"'\\]+\z/,
        do: arg,
        else: ~s("#{String.replace(arg, "\"", "\\\"")}")
    end)
  end

  defp run_text(_entry), do: ""

  defp domains(%{"domains" => list}) when is_list(list),
    do: for(d <- list, domain = @domains[d], do: domain)

  defp domains(_entry), do: []

  defp reads(%{"reads" => %{} = reads}), do: reads
  defp reads(_entry), do: %{}

  defp schema(%{} = schema), do: schema
  defp schema(_none), do: %{"type" => "object"}

  defp text(text) when is_binary(text), do: text
  defp text(_none), do: ""
end
