defmodule Ontic.Mcpd.Policy do
  @moduledoc """
  The mounted MCP tools' policy. Sessions snapshot the installed manifest at
  open. Classification uses only that snapshot and the session domain.
  """

  alias Ontic.Autonomy
  alias Ontic.Instances.Config
  alias Ontic.Ops.Disk

  @interactive [
    {"mcpd-selftest", "gated_echo"},
    {"slack", "slack_reaction_add"},
    {"slack", "slack_reaction_remove"}
  ]
  @lifecycle %{"mcpd-selftest" => ~w(hold hold_release)}
  @outbound ~w(slack jira mcpd-questions)
  @rivals ~w(rival-mcp rival-mcp-openai)
  @artifact_delete ~r/(^|_)(delete|remove)(_|$)/

  @type snapshot :: map()
  @type route :: :allow | :outbox | :relay | :artifact_delete | :hold

  @doc "Loads the released tool annotations, reusing the snapshot for an unchanged file."
  @spec snapshot() :: snapshot()
  def snapshot do
    Ontic.Env.get(__MODULE__, [])
    |> Keyword.get_lazy(:tools_path, fn ->
      Path.join(Ontic.Paths.home(), ".local/lib/mcpd/current/share/tools.json")
    end)
    |> snapshot()
  end

  @doc false
  @spec snapshot(Path.t()) :: snapshot()
  def snapshot(path) do
    cached = :persistent_term.get({__MODULE__, path}, nil)

    with {:ok, %{type: :regular, mtime: mtime, size: size}} <- Disk.stat(path) do
      key = {mtime, size}

      case cached do
        {^key, tools} -> tools
        _ -> load(path, key, cached)
      end
    else
      _ -> fallback(cached)
    end
  end

  defp load(path, {mtime, size} = key, cached) do
    with {:ok, bytes} <- Disk.read(path, []),
         {:ok, manifest} when is_map(manifest) <- Jason.decode(bytes),
         {:ok, %{mtime: ^mtime, size: ^size}} <- Disk.stat(path) do
      snapshot = policy_hints(manifest)

      if map_size(snapshot) == 0 and match?({_prev_key, prev} when map_size(prev) > 0, cached) do
        fallback(cached)
      else
        :persistent_term.put({__MODULE__, path}, {key, snapshot})
        snapshot
      end
    else
      _ -> fallback(cached)
    end
  end

  defp fallback({_key, tools}) when is_map(tools) and map_size(tools) > 0, do: tools
  defp fallback(_cached), do: %{}

  defp policy_hints(manifest) do
    for {server, tools} <- manifest, is_map(tools), into: %{} do
      hints =
        for {tool, %{"annotations" => annotations}} <- tools,
            is_map(annotations),
            into: %{} do
          {tool, %{"annotations" => Map.take(annotations, ["readOnlyHint", "destructiveHint"])}}
        end

      {server, hints}
    end
  end

  @doc """
  Routes a tool on a server the session mounts.

  Accepts optional `opts` (keyword list or map with `:autonomy` and `:input`)
  so opt-in autonomy grants allow matching Slack/Jira writes directly instead
  of routing them to `:outbox`.
  """
  @spec route(String.t(), String.t(), :work | :personal | nil, snapshot(), keyword() | map()) ::
          route()
  def route(server, tool, domain, tools, opts \\ [])

  def route("relay", _tool, _domain, _tools, _opts), do: :relay

  def route("exoterm-artifacts", tool, _domain, _tools, _opts) do
    if tool =~ @artifact_delete, do: :artifact_delete, else: :allow
  end

  # Personal read cursor with zero coworker visibility.
  def route("slack", "slack_mark_read", _domain, _tools, _opts), do: :allow

  def route(server, tool, _domain, tools, opts) do
    hints = annotations(tools, server, tool)
    {autonomy, input} = extract_opts(opts)

    cond do
      hints["readOnlyHint"] == true -> :allow
      read_only_override?(server, tool, input) -> :allow
      {server, tool} in @interactive or {server, tool} in Config.host().mcpd_approved() -> :allow
      server in @outbound and Autonomy.allows_mcp?(autonomy, server, tool, input) -> :allow
      server in @outbound -> :outbox
      server in @rivals and hints != nil -> :allow
      hints["destructiveHint"] == false and tool in lifecycle(server) -> :allow
      true -> :hold
    end
  end

  @doc "Whether `server` has the name of one whose writes go to the outbox."
  @spec outbox?(String.t()) :: boolean()
  def outbox?(server), do: String.downcase(server) in @outbound

  defp lifecycle(server),
    do: Map.get(@lifecycle, server) || Map.get(Config.host().mcpd_lifecycle(), server, [])

  defp read_only_override?("slack", "slack_usergroups_me", input) when is_map(input) do
    action = Map.get(input, "action") || Map.get(input, :action)
    is_binary(action) and String.downcase(String.trim(action)) == "list"
  end

  defp read_only_override?(_server, _tool, _input), do: false

  @doc "Routes a mounted tool with explicit `autonomy` grants and tool `input`."
  @spec route(
          String.t(),
          String.t(),
          :work | :personal | nil,
          snapshot(),
          map() | nil,
          map() | nil
        ) :: route()
  def route(server, tool, domain, tools, autonomy, input) do
    route(server, tool, domain, tools, autonomy: autonomy, input: input)
  end

  defp extract_opts(opts) when is_list(opts),
    do: {Keyword.get(opts, :autonomy), Keyword.get(opts, :input, %{})}

  defp extract_opts(%{autonomy: autonomy} = opts),
    do: {autonomy, Map.get(opts, :input, %{})}

  defp extract_opts(%{} = autonomy),
    do: {autonomy, %{}}

  defp extract_opts(_other), do: {nil, %{}}

  defp annotations(tools, server, tool) do
    with %{^server => %{^tool => %{"annotations" => hints}}} when is_map(hints) <- tools do
      hints
    else
      _ -> nil
    end
  end
end
