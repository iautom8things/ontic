defmodule OnticWeb.LinkedServers do
  @moduledoc """
  The local MCP servers of a linked machine (ontic.web.shell.req.linked_mcp_servers), which
  `OnticWeb.LinkedSettings` carries.

  What starts a server can hold a key. Of a saved one only the program's name and the names of the
  variables it sets go over the link. One that the owner types here goes to that machine once, which
  saves it in the same step in which it asks for the tools. So nothing here keeps it, and what fails
  is typed again.
  """
  require Logger

  alias Ontic.{Domains, Instances, Paths}
  alias Ontic.Mcp.Servers
  alias OnticWeb.LinkedAsk

  @path "/peer/v1/operator/settings/servers"
  @domains [:work, :personal]
  @failed "It could not do that. Try again."
  @gone "That server is not there any more."
  @stale "That changed since. Look at it again."

  @type server :: %{
          name: String.t(),
          domains: [Domains.domain()],
          runs: String.t(),
          sets: [String.t()],
          reads: [String.t()],
          seen: String.t()
        }
  @type tool :: %{
          name: String.t(),
          description: String.t(),
          schema: map() | nil,
          read_only?: boolean()
        }
  @type errors :: %{atom() => String.t()}

  ## The machine that answers

  @doc "The servers this machine tells a link with `only` one domain or, with nil, both."
  @spec answer(Domains.domain() | nil) :: map()
  def answer(only) do
    domains = if only, do: [only], else: Instances.local_domains()

    case Servers.list() do
      {:ok, servers} ->
        %{
          "domains" => domains,
          "list" => for(server <- servers, within?(server, only), do: json(server))
        }

      {:error, why} ->
        %{"domains" => domains, "error" => Paths.names_only(why)}
    end
  end

  defp within?(_server, nil), do: true
  defp within?(server, only), do: server.domains == [only]

  defp json(server) do
    {runs, sets} = shown(server.run)

    %{
      "name" => server.name,
      "domains" => server.domains,
      "runs" => runs,
      "sets" => sets,
      "reads" => Map.keys(server.reads),
      "seen" => seen(server)
    }
  end

  # Its arguments, the values it sets and the rest of an address stay here.
  defp shown("http" <> _ = run) do
    case URI.parse(run) do
      %URI{scheme: "http", host: "" <> _ = host, port: port} -> {"#{host}:#{port}", []}
      _program -> program(run)
    end
  end

  defp shown(run), do: program(run)

  defp program(run) do
    case OptionParser.split(run) do
      [program | args] ->
        {sets, rest} = Enum.split_while(args, &(&1 =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*=/))

        case {Path.basename(program), rest} do
          {"env", [started | _args]} when sets != [] ->
            {Path.basename(started), Enum.map(sets, &(&1 |> String.split("=") |> hd()))}

          {name, _args} ->
            {name, []}
        end

      [] ->
        {"", []}
    end
  end

  # A plain digest would let the other machine try commands against it.
  defp seen(server) do
    key = OnticWeb.Endpoint.config(:secret_key_base)

    :hmac
    |> :crypto.mac(:sha256, key, :erlang.term_to_binary(server, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  @doc """
  One change of the owner over a link with `only` one domain. `ask` answers the server's tools, and
  saves it first when it is new or starts another way. A crash would write what they typed into the
  log, so none gets out.
  """
  @spec run(map(), Domains.domain() | nil) :: {:ok, map()} | {:error, errors()}
  def run(params, only) do
    guarded(fn ->
      with {:error, errors} <- act(params, only),
           do: {:error, Map.new(errors, fn {field, why} -> {field, Paths.names_only(why)} end)}
    end)
  end

  defp guarded(act) do
    act.()
  catch
    kind, _reason ->
      Logger.error("a change of an MCP server from a linked machine failed (#{kind})")
      {:error, %{base: @failed}}
  end

  defp act(%{"set" => "ask", "name" => name} = params, only) when is_binary(name) do
    typed = if is_binary(params["run_token"]), do: params["run_token"]
    server = %{name: name, run: typed, domains: domains(params, only)}

    with {:ok, was} <- saved(params, only),
         :ok <- Servers.check(server),
         :ok <- free(was, name),
         {:ok, transport} <- at_run(Servers.parse(typed || was[:run] || "")),
         {:ok, tools} <- at_run(Servers.tools(transport)),
         :ok <- keep(was, server, tools) do
      {:ok,
       %{"tools" => tools, "server" => Enum.find_value(list(), &(&1.name == name && json(&1)))}}
    end
  end

  defp act(%{"set" => "save", "name" => name, "reads" => %{} = reads} = params, only) do
    with {:ok, %{} = was} <- saved(params, only) do
      # The page has no schema of a tool that it did not ask for again.
      reads =
        for {tool, schema} <- reads,
            Servers.readable?(name, tool),
            schema = schema || was.reads[tool],
            is_map(schema),
            into: %{},
            do: {tool, schema}

      done(
        Servers.save(false, %{
          name: name,
          run: nil,
          domains: domains(params, only),
          reads: reads
        })
      )
    end
  end

  defp act(%{"set" => "remove", "name" => name} = params, only) do
    with {:ok, %{}} <- saved(params, only), do: name |> Servers.remove_for_now() |> done()
  end

  defp act(%{"set" => "restore", "name" => name}, only) do
    case Servers.removed(name) do
      %{} = server ->
        if within?(server, only),
          do: name |> Servers.restore() |> done(),
          else: {:error, %{base: @gone}}

      nil ->
        {:error, %{base: "Ontic no longer has a copy of this server. Add it again."}}
    end
  end

  defp act(_params, _only), do: {:error, %{base: @failed}}

  # The server as the page showed it, or nil for a new one.
  defp saved(%{"name" => name, "seen" => "" <> _ = seen}, only) do
    case Enum.find(list(), &(&1.name == name and within?(&1, only))) do
      nil -> {:error, %{base: @gone}}
      server -> if seen(server) == seen, do: {:ok, server}, else: {:error, %{base: @stale}}
    end
  end

  defp saved(%{"set" => "ask"}, _only), do: {:ok, nil}
  defp saved(_params, _only), do: {:error, %{base: @gone}}

  defp free(nil, name) do
    if Enum.any?(list(), &(&1.name == name)),
      do: {:error, %{name: "Take another name."}},
      else: :ok
  end

  defp free(_was, _name), do: :ok

  # Until the owner ticks its tools, a new one gives agents none, and one that starts another way
  # those they had ticked and it still has.
  defp keep(_was, %{run: nil}, _tools), do: :ok

  defp keep(was, server, tools) do
    reads =
      for tool <- tools, was && was.reads[tool.name], into: %{}, do: {tool.name, tool.schema}

    Servers.save(was == nil, Map.put(server, :reads, reads))
  end

  defp list do
    case Servers.list() do
      {:ok, servers} -> servers
      {:error, _why} -> []
    end
  end

  # A machine for one domain takes a server for that one alone.
  defp domains(params, only) do
    allowed = if only, do: [only], else: Instances.local_domains()

    for domain <- allowed,
        to_string(domain) in List.wrap(params["domains"]),
        do: to_string(domain)
  end

  defp at_run({:ok, _it} = ok), do: ok
  defp at_run({:error, why}), do: {:error, %{run: why}}

  defp done(:ok), do: {:ok, %{}}
  defp done({:error, %{} = errors}), do: {:error, errors}
  defp done({:error, why}), do: {:error, %{base: why}}

  ## The machine that asks

  @doc "What another machine told, or nil from an older Ontic."
  @spec parsed(term()) ::
          %{domains: [atom()], servers: {:ok, [server()]} | {:error, String.t()}} | nil
  def parsed(%{"domains" => domains, "error" => "" <> _ = why}),
    do: %{domains: named(domains), servers: {:error, why}}

  def parsed(%{"domains" => domains, "list" => list}) when is_list(list),
    do: %{
      domains: named(domains),
      servers: {:ok, for(row <- list, server = server(row), do: server)}
    }

  def parsed(_older), do: nil

  defp server(%{"name" => "" <> _ = name, "seen" => "" <> _ = seen} = row) do
    %{
      name: name,
      domains: named(row["domains"]),
      runs: if(is_binary(row["runs"]), do: row["runs"], else: ""),
      sets: words(row["sets"]),
      reads: words(row["reads"]),
      seen: seen
    }
  end

  defp server(_row), do: nil

  defp tool(%{"name" => "" <> _ = name} = row) do
    %{
      name: name,
      description: if(is_binary(row["description"]), do: row["description"], else: ""),
      schema: if(is_map(row["schema"]), do: row["schema"], else: %{"type" => "object"}),
      read_only?: row["read_only?"] == true
    }
  end

  defp tool(_row), do: nil

  defp named(domains),
    do: Enum.filter(@domains, &(to_string(&1) in List.wrap(domains)))

  defp words(words), do: for("" <> _ = word <- List.wrap(words), do: word)

  @doc "Asks the server for its tools on `machine`, which saves what is new of it first."
  @spec ask(String.t(), map()) :: {:ok, server(), [tool()]} | {:error, errors()}
  def ask(machine, params) do
    with {:ok, %{"tools" => tools, "server" => row}} when is_list(tools) <-
           send_once(machine, Map.put(params, :set, "ask")),
         %{} = server <- server(row) do
      {:ok, server, for(row <- tools, tool = tool(row), do: tool)}
    else
      {:error, errors} -> {:error, errors}
      _other -> {:error, %{base: "#{machine} runs another version of Ontic. Update both."}}
    end
  end

  @doc "Sends one change to `machine`, once."
  @spec change(String.t(), map()) :: :ok | {:error, errors()}
  def change(machine, params), do: with({:ok, _done} <- send_once(machine, params), do: :ok)

  defp send_once(machine, params) do
    guarded(fn ->
      case LinkedAsk.post(machine, @path, params, wait: :long) do
        {:ok, %{"errors" => %{} = errors}} ->
          {:error,
           for(
             field <- [:base, :name, :run, :domains],
             "" <> _ = why <- [errors[to_string(field)]],
             into: %{},
             do: {field, why}
           )}

        {:ok, body} ->
          {:ok, body}

        {:error, why} ->
          {:error, %{base: LinkedAsk.undone(machine, why)}}
      end
    end)
  end
end
