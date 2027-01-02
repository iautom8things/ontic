defmodule Ontic.Runtime.HookPlan do
  @moduledoc "Session-only Codex settings. No provider config files are written."
  alias Ontic.Harness.Models.Refresh

  @external_resource "priv/bin/ontic-gate"
  @digest :crypto.hash(:sha256, File.read!(@external_resource))
  # hooks/list returns this hash for the exact command and default timeout.
  @hash "sha256:443b5df3467da80d39b3f80f3e4d561e4c8b6bee5a2e104de413eafc73fb14a5"
  @command ~s(exec "$ONTIC_GATE_BIN")
  # The hashes of the hooks in own_argv/2, as hooks/list returned them.
  @own_hashes %{
    every: "sha256:2dac07bb4a16b8be382d1f34302716df3743597ef2727b7184653d13303a7a00",
    mcp: "sha256:05f87e7016aeba5d1fb3a766074e13d82fc8de8a573dc4cd711817e5f04b2e25"
  }

  def path, do: Application.app_dir(:ontic, "priv/bin/ontic-gate")

  def intact? do
    with {:ok, bytes} <- File.read(path()) do
      :crypto.hash(:sha256, bytes) == @digest and
        Enum.all?([path(), "/usr/bin/jq", "/usr/bin/curl"], &(System.find_executable(&1) != nil))
    else
      _ -> false
    end
  end

  # Strip only Ontic/mcpd secret env vars so dev tools keep their environment.
  @excluded_env ~w(ONTIC_MCP_TOKEN ONTIC_GATE_TOKEN ONTIC_MCPD_TOKEN ONTIC_MCPD_SESSION_TOKEN MCPD_*)

  # Each thread and turn names its own approval policy. Codex exits on
  # "untrusted" here, though a thread still takes it.
  def argv(permission \\ :ask) do
    sandbox = if permission == :run_free, do: "danger-full-access", else: "workspace-write"

    [
      "-c",
      ~s(sandbox_mode="#{sandbox}"),
      "-c",
      ~s(approval_policy="on-request"),
      "-c",
      ~s(hooks.PreToolUse=[{hooks=[{type="command",command=#{Jason.encode!(@command)}}]}]),
      "-c",
      "hooks.state={#{ours(@hash)}}",
      "-c",
      ~s(shell_environment_policy.inherit="all"),
      "-c",
      ~s(shell_environment_policy.exclude=#{Jason.encode!(@excluded_env)}),
      # Codex trusts a new folder as its first thread starts there. The project's own
      # settings load then, after hooks/list, and could turn every hook off.
      "-c",
      "features.hooks=true",
      "-c",
      "features.apps=false",
      "-c",
      "check_for_update_on_startup=false"
    ] ++ workspace(permission)
  end

  # Codex adds the user's own [sandbox_workspace_write] to every thread. Its extra
  # folders become workspace roots in Run free too, and sandbox?/3 refuses them in
  # both settings. Network access it refuses in Ask alone.
  defp workspace(:run_free), do: ["-c", "sandbox_workspace_write.writable_roots=[]"]

  defp workspace(_ask) do
    [
      "-c",
      "sandbox_workspace_write.writable_roots=[]",
      "-c",
      "sandbox_workspace_write.network_access=false"
    ]
  end

  defp ours(hash),
    do: ~s("/<session-flags>/config.toml:pre_tool_use:0:0"={trusted_hash="#{hash}"})

  @typedoc """
  The calls Ontic's hook sees in a session with the owner's own MCP servers: every
  one, as in any session of the starter registry, or the MCP calls alone, where the
  rest asks over the app-server.
  """
  @type calls :: :every | :mcp

  @doc """
  The hook of a session that loads the owner's own MCP servers, with the hooks whose
  keys are `off` turned off. A hook that crashes or runs out of time blocks the call:
  without `onFailure`, Codex lets it run.
  """
  @spec own_argv(calls(), [String.t()]) :: [String.t()]
  def own_argv(calls, off \\ []) do
    matcher = if calls == :mcp, do: ~s(matcher="mcp__.*",), else: ""
    command = Jason.encode!(@command)

    # A project's settings can turn hooks off once Codex trusts the folder.
    [
      "-c",
      "features.hooks=true",
      "-c",
      ~s(hooks.PreToolUse=[{#{matcher}hooks=[{type="command",command=#{command},onFailure="block"}]}]),
      "-c",
      "hooks.state={#{Enum.join(Enum.map(off, &off/1) ++ [ours(@own_hashes[calls])], ",")}}"
    ]
  end

  defp off(key), do: "#{Jason.encode!(key)}={enabled=false}"

  @doc """
  Whether the hook of `own_argv/2` would run, and none beside it that is
  `in_the_way?/2`.
  """
  @spec trusted?(term(), calls()) :: boolean()
  def trusted?(%{"data" => [%{"errors" => [], "hooks" => hooks}]}, calls) when is_list(hooks) do
    hash = @own_hashes[calls]

    {ours, others} =
      hooks
      |> Enum.reject(&match?(%{"enabled" => false}, &1))
      |> Enum.split_with(&(&1["source"] == "sessionFlags"))

    match?(
      [
        %{
          "eventName" => "preToolUse",
          "enabled" => true,
          "trustStatus" => "trusted",
          "currentHash" => ^hash,
          "command" => @command
        }
      ],
      ours
    ) and not Enum.any?(others, &in_the_way?(&1, calls)) and intact?()
  end

  def trusted?(_no_answer, _calls), do: false

  # Tools of Codex's own. A hook that names only these never meets an MCP call.
  @own_tools ~w(Bash apply_patch Edit Write)

  @doc """
  Whether a hook beside Ontic's must not run beside Ontic's: one that calls an MCP
  tool itself, or one that can change an MCP call after Ontic looked at it.
  """
  @spec in_the_way?(map(), calls()) :: boolean()
  def in_the_way?(_hook, :every), do: true

  def in_the_way?(%{"handlerType" => "command", "eventName" => event} = hook, :mcp)
      when event in ~w(preToolUse permissionRequest),
      do: Enum.any?(String.split(hook["matcher"] || "", "|"), &(&1 not in @own_tools))

  def in_the_way?(hook, :mcp), do: hook["handlerType"] != "command"

  @doc "Whether Ontic's own hook is the only one that would run."
  def trusted?(%{"data" => [%{"errors" => [], "hooks" => hooks}]}) when is_list(hooks) do
    match?(
      [
        %{
          "eventName" => "preToolUse",
          "enabled" => true,
          "trustStatus" => "trusted",
          "source" => "sessionFlags",
          "currentHash" => @hash,
          "command" => @command
        }
      ],
      Enum.reject(hooks, &match?(%{"enabled" => false}, &1))
    ) and intact?()
  end

  def trusted?(_), do: false

  @doc """
  The flags that leave this session with no hook of the user's own settings,
  and with no MCP server of theirs but the ones in `mounts`. Their files stay
  as they are.
  """
  # Codex merges an empty mcp_servers table into the user's settings.
  # Ask the CLI to resolve the effective config without starting any server.
  def isolate(exe, env, cwd, mounts \\ [], flags \\ []) do
    with {:ok, entries} <- servers(exe, env, cwd, flags),
         true <- Enum.all?(entries, &safe_name?/1) do
      {:ok,
       Enum.flat_map(entries, fn %{"name" => name} ->
         if name in mounts, do: [], else: ["-c", "mcp_servers.#{name}.enabled=false"]
       end) ++ (exe |> Refresh.hooks(env, cwd) |> without_hooks())}
    else
      _ -> {:error, :native_mcp_config}
    end
  end

  @doc "Every MCP server Codex would load in `cwd` with `flags`, as it lists them. None starts."
  @spec servers(Path.t(), list(), Path.t(), [String.t()], timeout()) ::
          {:ok, [map()]} | {:error, :not_listed}
  def servers(exe, env, cwd, flags \\ [], timeout \\ 5000) do
    with {:ok, {{json, _stderr}, 0}} <-
           Ontic.Ops.Cmd.run_group(
             exe,
             ["-c", "check_for_update_on_startup=false"] ++ flags ++ ["mcp", "list", "--json"],
             separate_stderr?: true,
             env: env,
             cd: cwd,
             timeout: timeout
           ),
         {:ok, entries} when is_list(entries) <- Jason.decode(json) do
      {:ok, entries}
    else
      _ -> {:error, :not_listed}
    end
  end

  @doc false
  # The last hooks.state wins whole, so it carries Ontic's own trust again. With
  # no answer nothing is switched off, and trusted?/1 still refuses the session.
  def without_hooks({:ok, %{"data" => rows}}) when is_list(rows) do
    keys = for %{"hooks" => hooks} <- rows, %{"key" => key} <- hooks, uniq: true, do: key
    off = Enum.map(keys, &off/1)
    if off == [], do: [], else: ["-c", "hooks.state={#{Enum.join(off ++ [ours(@hash)], ",")}}"]
  end

  def without_hooks(_no_answer), do: []

  @doc "Whether the name of a server Codex listed fits a `-c` flag, and is not Ontic's."
  def safe_name?(%{"name" => name}) when is_binary(name),
    do: name != "ontic" and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, name)

  def safe_name?(_), do: false

  def account(%{"account" => %{"type" => type}}) when type in ["chatgpt", "apiKey"],
    do: "Signed in"

  def account(%{"account" => nil}), do: "Sign in required"
  def account(_), do: "Unknown"

  def sandbox?(result, cwd, permission \\ :ask)

  def sandbox?(%{"cwd" => "/" <> _} = result, "/" <> _ = cwd, :run_free) do
    with {:ok, root} <- Ontic.Ops.Disk.realpath(cwd),
         %{} = thread <- Map.get(result, "thread", %{}),
         environments when is_list(environments) <- Map.get(thread, "environments", []) do
      Enum.all?([result, thread | environments], &workspace?(&1, root))
    else
      _ -> false
    end
  end

  def sandbox?(
        %{
          "cwd" => "/" <> _,
          "approvalPolicy" => "on-request",
          "approvalsReviewer" => "user",
          "sandbox" => %{
            "type" => "workspaceWrite",
            "networkAccess" => false,
            "writableRoots" => []
          }
        } = result,
        "/" <> _ = cwd,
        _permission
      ) do
    with {:ok, root} <- Ontic.Ops.Disk.realpath(cwd),
         %{} = thread <- Map.get(result, "thread", %{}),
         environments when is_list(environments) <- Map.get(thread, "environments", []) do
      Enum.all?([result, thread | environments], &workspace?(&1, root))
    else
      _ -> false
    end
  end

  def sandbox?(_, _, _), do: false

  defp workspace?(%{} = scope, root) do
    with [path] <- Map.get(scope, "runtimeWorkspaceRoots", [root]) do
      Enum.all?([path, Map.get(scope, "cwd", root)], fn
        ^root -> true
        "/" <> _ = dir -> Ontic.Ops.Disk.realpath(dir) == {:ok, root}
        _ -> false
      end)
    else
      _ -> false
    end
  end

  defp workspace?(_, _), do: false

  def token(id, hash),
    do:
      :crypto.mac(:hmac, :sha256, hash, "ontic-gate/v1/" <> id)
      |> Base.url_encode64(padding: false)
end
