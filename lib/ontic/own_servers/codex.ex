defmodule Ontic.OwnServers.Codex do
  @moduledoc """
  How a Codex session loads the owner's own MCP servers (ontic.runtime.own_servers.codex_start).
  It asks Codex itself what it would load and run, and starts none of it.

  Codex runs a tool its server marks as reading, and one the owner's settings approve,
  without a request. So Ontic's hook before a tool stands in every such session and
  asks the gate about each MCP call. Four things could get past it:

    * A hook of the owner's that calls an MCP tool itself, or that changes a call after
      Ontic looked at it, is off for the session. A hook the machine's administrator set
      cannot be turned off, and then the servers stay off.
    * Codex trusts a folder by itself once a session ran there, so its trust proves
      nothing. Whatever server the project's settings add or change is off for the session.
      The folder stays as trusted as it was, since Codex reads the AGENTS.md of no other.
    * Codex tells the hook no exact server name, only one with "_" for other characters.
      A server that name could mistake for another stays out.
    * ChatGPT apps stay off, as in every session.

  It also asks Codex which file each server is from. Those that stand in the owner's own
  config and in no other layer are `local` (ontic.runtime.own_servers.local). One of a
  plugin or of the machine's administrator is not, nor is any when Codex does not say.

  When Codex does not answer, or does not take the hook, the servers stay off and the
  thread says why.
  """
  alias Ontic.Harness.Codex
  alias Ontic.Harness.Models.Refresh
  alias Ontic.OwnServers.{Digest, SettingsFile}
  alias Ontic.Runtime.{ChildEnv, CodexProject, HookPlan, Launch}

  # Codex looks up each remote server's login for its list.
  @list_wait to_timeout(second: 10)

  @type plan :: %{
          required(:on?) => boolean(),
          required(:note) => String.t() | nil,
          optional(:names) => [String.t()],
          optional(:local) => [String.t()],
          optional(:digests) => Ontic.OwnServers.Allowances.digests(),
          optional(:settings) => %{(:shared | String.t()) => String.t()} | nil,
          optional(:calls) => HookPlan.calls()
        }

  @doc "What a launch carries until `prepare/1` asked Codex."
  @spec plan() :: plan()
  def plan, do: %{on?: true, note: nil}

  @doc "`launch` with the owner's servers and Ontic's hook, or the launch with them off and why."
  @spec prepare(Launch.t()) :: {:ok, Launch.t()} | {:off, Launch.t()}
  def prepare(%Launch{} = launch) do
    calls = if launch.native?, do: :every, else: :mcp
    env = if launch.native?, do: ChildEnv.native(launch.profile_home), else: launch.env
    folders = CodexProject.folders(launch.cwd)
    apps = ["-c", "features.apps=false"]
    # Read before Codex reads it, so a change in between counts as one.
    settings = settings(launch)

    with :ok <- intact(),
         {:ok, off, stopped?} <-
           hooks(launch, env, apps ++ CodexProject.trust(folders, "trusted"), calls),
         flags = apps ++ HookPlan.own_argv(calls, off),
         {:ok, names, digests, project, unsure} <- servers(launch, env, flags, folders) do
      note = note(stopped?, names(project), names(unsure))

      {:ok,
       %{
         launch
         | argv: launch.argv ++ flags ++ Enum.flat_map(project ++ unsure, &disabled/1),
           env: launch.env ++ gate_env(launch),
           codex_mcp_plan: %{
             Codex.mcp_plan(launch.profile_home, launch.mcpd_mounts)
             | disabled: []
           },
           own_servers: %{
             on?: true,
             names: names,
             local: for({{name, _source}, _digest} <- digests, do: name),
             digests: Map.filter(digests, &elem(&1, 1)),
             settings: settings,
             calls: calls,
             note: note
           }
       }}
    else
      {:off, why} ->
        note = "Your MCP servers stay off in this session: #{why}."
        {:off, %{launch | own_servers: %{on?: false, note: note}}}
    end
  end

  @doc """
  How each local server is set up (`Ontic.OwnServers.Digest`), as Codex said at the start.
  Asking it again would start a program. So Ontic compares what the owner's config.toml says
  of each server with what it said then, and one it says anything else of has none.
  """
  @spec digests(Launch.t()) :: Ontic.OwnServers.Allowances.digests()
  def digests(%Launch{own_servers: %{digests: digests, settings: %{} = settings}} = launch) do
    now = settings(launch)

    if now != nil and now[:shared] == settings[:shared],
      do: Map.filter(digests, fn {{name, _source}, _} -> now[name] == settings[name] end),
      else: %{}
  end

  def digests(_launch), do: %{}

  # Codex itself notes here which folders it trusts, and that says nothing about a server.
  @trust ~r/^\[projects\.[^\n]*\]\n(?:trust_level = "[a-z]+"\n?)?/m
  @table ~r/^(?=[ \t]*\[)/m
  @server ~r/\A[ \t]*\[mcp_servers\.(?:"([^"\\\n]+)"|([A-Za-z0-9_-]+))(?:\.[^\n]*)?\][ \t]*(?:#[^\n]*)?(?:\n|\z)/

  # What config.toml says in the tables of each server, and under `:shared` all it says
  # elsewhere that could be about any. Codex and the owner change the rest at any time, such as
  # the model. Hashes alone, since the file can hold secrets.
  defp settings(%{profile_home: "" <> _ = home}) do
    with {:ok, text} <- SettingsFile.settled(fn -> toml(Path.join(home, "config.toml")) end) do
      text
      |> String.replace(@trust, "")
      |> tables()
      |> Enum.group_by(&about/1)
      |> Map.delete(:no_server)
      |> Map.new(fn {about, tables} -> {about, hash(tables)} end)
    else
      _none_or_unreadable -> nil
    end
  end

  defp settings(_launch), do: nil

  # In a text over several lines a line can look like a table, so such a file counts as a whole.
  defp tables(text) do
    if String.contains?(text, [~s("""), "'''"]),
      do: ["mcp_servers\n" <> text],
      else: String.split(text, @table)
  end

  # The server a table belongs to. A backslash can spell a name another way, and a profile can
  # bring servers.
  defp about(table) do
    case Regex.run(@server, table, capture: :all_but_first) do
      [_ | _] = names ->
        List.last(names)

      nil ->
        if String.contains?(table, ["mcp", "\\"]) or table =~ ~r/^[ \t]*["']?profile\b/m,
          do: :shared,
          else: :no_server
    end
  end

  defp hash(tables) do
    lines =
      tables |> Enum.join("\n") |> String.split("\n") |> Enum.reject(&(String.trim(&1) == ""))

    :sha256 |> :crypto.hash(Enum.join(lines, "\n")) |> Base.encode16()
  end

  # An empty file can be one that is being written. A disk that does not answer in time is
  # not asked again.
  defp toml(path) do
    case Ontic.Ops.Disk.read(path, timeout: 2_000) do
      {:ok, ""} -> :unreadable
      {:ok, text} -> {:ok, text}
      {:error, :eio} -> :unreadable
      {:error, _none_or_no_answer} -> :none
    end
  end

  # jq before 1.7 rounds a large number, and a yes for one would hold for the next.
  defp intact do
    if HookPlan.intact?() and jq_exact?(),
      do: :ok,
      else:
        {:off,
         "Ontic's hook, which asks you before they act, needs jq 1.7 or newer and curl in /usr/bin"}
  end

  defp jq_exact? do
    number = "9007199254740993"

    match?(
      {:ok, {^number <> _, 0}},
      Ontic.Ops.Cmd.run_leaf("/usr/bin/jq", ["-cn", number], timeout: 2000)
    )
  end

  # A session of the starter registry has these already.
  defp gate_env(%{native?: true}), do: []

  defp gate_env(launch) do
    {_name, token} = List.keyfind(launch.env, "ONTIC_MCP_TOKEN", 0)
    [{"ONTIC_GATE_BIN", HookPlan.path()}, {"ONTIC_GATE_TOKEN", token}]
  end

  ## Hooks

  # The keys to turn off, and whether one of them would have run.
  defp hooks(launch, env, start, calls) do
    flags = start ++ HookPlan.own_argv(calls)

    with {:ok, %{"data" => [%{"errors" => [], "hooks" => hooks}]}} when is_list(hooks) <-
           Refresh.hooks(launch.executable, env, launch.cwd, flags) do
      {ours, others} = Enum.split_with(hooks, &(&1["source"] == "sessionFlags"))
      stopped = Enum.filter(others, &HookPlan.in_the_way?(&1, calls))

      cond do
        Enum.any?(stopped, &(&1["isManaged"] == true)) ->
          {:off,
           "a hook this machine's administrator set could call them or change a call without asking Ontic"}

        not HookPlan.trusted?(%{"data" => [%{"errors" => [], "hooks" => ours}]}, calls) ->
          {:off, not_taken()}

        true ->
          runs? = &match?(%{"enabled" => true, "trustStatus" => "trusted"}, &1)
          {:ok, Enum.map(stopped, & &1["key"]), calls == :mcp and Enum.any?(stopped, runs?)}
      end
    else
      {:ok, %{"data" => [%{"errors" => [_ | _]}]}} -> {:off, "Codex could not read all its hooks"}
      _no_answer -> {:off, not_taken()}
    end
  end

  defp not_taken, do: "Codex did not take Ontic's hook, which asks you before they act"

  ## Servers

  # The owner's servers to load, how the local ones of them are set up, those of the project
  # and those with an unsure name.
  defp servers(launch, env, flags, folders) do
    list = fn level ->
      flags = flags ++ CodexProject.trust(folders, level)
      HookPlan.servers(launch.executable, env, launch.cwd, flags, @list_wait)
    end

    layers = fn ->
      flags = flags ++ CodexProject.trust(folders, "trusted")
      Refresh.config(launch.executable, env, launch.cwd, flags)
    end

    [own, all, config] =
      [fn -> list.("untrusted") end, fn -> list.("trusted") end, layers]
      |> Enum.map(&Task.async/1)
      |> Task.await_many(:infinity)

    with [{:ok, own}, {:ok, all}] <- [own, all],
         # A server Codex cannot start for its name ends a session of the starter registry.
         true <- not launch.native? or Enum.all?(all, &HookPlan.safe_name?/1) do
      mounts = ["ontic" | launch.mcpd_mounts]
      own = Enum.map(own, &definition/1)
      {own, project} = all |> found(mounts) |> Enum.split_with(&(definition(&1) in own))
      own = Enum.reject(own, &(&1["name"] in mounts))

      case Enum.filter(names(project), &(&1 in mounts)) do
        [] ->
          taken = names(own) ++ mounts
          {sure, unsure} = Enum.split_with(own, &own_name?(&1["name"], taken))

          local =
            for entry <- sure, definition = local(entry, config), into: %{} do
              {{entry["name"], "user"}, Digest.of("user", [definition])}
            end

          {:ok, names(sure), local, project, unsure}

        # Its calls would pass for the agent's own mount.
        [mount | _] ->
          {:off, "the project's Codex settings add or change #{mount}, which only Ontic may set"}
      end
    else
      _no_list -> {:off, "Codex did not list them"}
    end
  end

  # Ontic's own counts too: what a project's settings say about it stays beside the
  # address Ontic gives.
  defp found(entries, mounts) do
    Enum.filter(
      entries,
      &(&1["enabled"] == true and (HookPlan.safe_name?(&1) or &1["name"] in mounts))
    )
  end

  # What the owner's own config says of the server Codex listed, when no other layer that
  # counts says anything about it.
  defp local(%{"name" => name, "transport" => transport}, {:ok, %{"layers" => [_ | _] = layers}}) do
    {own, others} =
      layers
      |> Enum.reject(& &1["disabledReason"])
      |> Enum.split_with(&match?(%{"name" => %{"type" => "user"}}, &1))

    case Enum.flat_map(own, &defined(&1, name)) do
      [%{} = server] ->
        if Enum.all?(others, &(defined(&1, name) == [])) and
             Enum.all?(~w(command url), &(server[&1] == transport[&1])),
           do: server

      _none_or_several ->
        nil
    end
  end

  defp local(_entry, _no_answer), do: nil

  defp defined(%{"config" => %{"mcp_servers" => %{} = servers}}, name),
    do: servers |> Map.take([name]) |> Map.values()

  defp defined(_layer, _name), do: []

  # Whether its login still holds can change from one look to the next.
  defp definition(entry), do: Map.delete(entry, "auth_status")

  defp names(entries), do: Enum.map(entries, & &1["name"])

  # Codex calls a tool mcp__<server>__<tool>. With one "_" at a time in a name, and none
  # at its ends, the first "__" is where the tool starts.
  defp own_name?(name, all) do
    called = called(name)

    called =~ ~r/\A[A-Za-z0-9]+(_[A-Za-z0-9]+)*\z/ and
      Enum.count(all, &(called(&1) == called)) == 1 and
      not Enum.any?(all, &String.starts_with?(called(&1), called <> "__"))
  end

  @doc "`name`, a server's or a tool's, as Codex writes it in a call."
  @spec called(String.t()) :: String.t()
  def called(name), do: String.replace(name, ~r/[^A-Za-z0-9_]/, "_")

  # Codex wants a transport for each server it is told about, also for one that a
  # project's settings bring in only once the folder is trusted.
  defp disabled(%{"name" => name, "transport" => transport}) do
    how =
      if transport["type"] == "stdio", do: ~s(command="true"), else: ~s(url="http://127.0.0.1:1")

    ["-c", "mcp_servers.#{name}={#{how},enabled=false}"]
  end

  defp note(stopped?, project, unsure) do
    [
      stopped? &&
        "Codex hooks that could call an MCP tool or change a call without asking you are off in this session.",
      project != [] &&
        "MCP servers that the project's settings add or change are left out: #{Enum.join(project, ", ")}.",
      unsure != [] &&
        "MCP servers left out, since Ontic could mistake their names for another's: #{Enum.join(unsure, ", ")}."
    ]
    |> Enum.filter(& &1)
    |> case do
      [] -> nil
      lines -> Enum.join(lines, " ")
    end
  end
end
