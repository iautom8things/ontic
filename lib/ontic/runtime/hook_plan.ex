defmodule Ontic.Runtime.HookPlan do
  @moduledoc "Session-only Codex settings. No provider config files are written."
  alias Ontic.Harness.Models.Refresh

  @external_resource "priv/bin/ontic-gate"
  @digest :crypto.hash(:sha256, File.read!(@external_resource))
  # hooks/list returns this hash for the exact command and default timeout.
  @hash "sha256:443b5df3467da80d39b3f80f3e4d561e4c8b6bee5a2e104de413eafc73fb14a5"
  @command ~s(exec "$ONTIC_GATE_BIN")
  @ours ~s("/<session-flags>/config.toml:pre_tool_use:0:0"={trusted_hash="#{@hash}"})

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

  def argv(permission \\ :ask)

  def argv(:run_free) do
    [
      "-c",
      ~s(sandbox_mode="danger-full-access"),
      "-c",
      ~s(approval_policy="never"),
      "-c",
      ~s(hooks.PreToolUse=[{hooks=[{type="command",command=#{Jason.encode!(@command)}}]}]),
      "-c",
      "hooks.state={#{@ours}}",
      "-c",
      ~s(shell_environment_policy.inherit="all"),
      "-c",
      ~s(shell_environment_policy.exclude=#{Jason.encode!(@excluded_env)}),
      "-c",
      "features.apps=false",
      "-c",
      "check_for_update_on_startup=false"
    ]
  end

  def argv(_permission) do
    [
      "-c",
      ~s(sandbox_mode="workspace-write"),
      "-c",
      ~s(approval_policy="on-request"),
      "-c",
      ~s(hooks.PreToolUse=[{hooks=[{type="command",command=#{Jason.encode!(@command)}}]}]),
      "-c",
      "hooks.state={#{@ours}}",
      "-c",
      ~s(shell_environment_policy.inherit="all"),
      "-c",
      ~s(shell_environment_policy.exclude=#{Jason.encode!(@excluded_env)}),
      "-c",
      "features.apps=false",
      "-c",
      "check_for_update_on_startup=false"
    ]
  end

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
  The flags that leave this session with no MCP server and no hook of the
  user's own settings. Their files stay as they are.
  """
  # Codex merges an empty mcp_servers table into the user's settings.
  # Ask the CLI to resolve the effective config without starting any server.
  def isolate(exe, env, cwd) do
    with {:ok, {{json, _stderr}, 0}} <-
           Ontic.Ops.Cmd.run_group(
             exe,
             ["-c", "check_for_update_on_startup=false", "mcp", "list", "--json"],
             separate_stderr?: true,
             env: env,
             cd: cwd,
             timeout: 5000
           ),
         {:ok, entries} when is_list(entries) <- Jason.decode(json),
         true <- Enum.all?(entries, &safe_name?/1) do
      {:ok,
       Enum.flat_map(entries, fn %{"name" => name} ->
         ["-c", "mcp_servers.#{name}.enabled=false"]
       end) ++ (exe |> Refresh.hooks(env, cwd) |> without_hooks())}
    else
      _ -> {:error, :native_mcp_config}
    end
  end

  @doc false
  # The last hooks.state wins whole, so it carries Ontic's own trust again. With
  # no answer nothing is switched off, and trusted?/1 still refuses the session.
  def without_hooks({:ok, %{"data" => rows}}) when is_list(rows) do
    keys = for %{"hooks" => hooks} <- rows, %{"key" => key} <- hooks, uniq: true, do: key
    off = Enum.map(keys, &"#{Jason.encode!(&1)}={enabled=false}")
    if off == [], do: [], else: ["-c", "hooks.state={#{Enum.join(off ++ [@ours], ",")}}"]
  end

  def without_hooks(_no_answer), do: []

  defp safe_name?(%{"name" => name}) when is_binary(name),
    do: name != "ontic" and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, name)

  defp safe_name?(_), do: false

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
