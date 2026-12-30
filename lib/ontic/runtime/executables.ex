defmodule Ontic.Runtime.Executables do
  @moduledoc "Resolve host pins and legacy shims or the native binary of a harness that HostCatalog found ready."
  alias Ontic.Runtime.{Profiles, Launch}
  @shims %{claude: "claude", codex: "codex", antigravity: "agy"}
  @names Map.put(@shims, :grok, "grok")
  defp config, do: Ontic.Env.get(Launch, [])

  @doc "The command that starts `harness`, as the owner types it."
  @spec name(atom()) :: String.t()
  def name(harness), do: Map.fetch!(@names, harness)

  def resolve(harness) do
    cond do
      disabled_on_starter?(harness) ->
        {:error, {:native_unavailable, harness}}

      harness == :codex and Profiles.native_policy?(harness) and
          not Ontic.Runtime.HookPlan.intact?() ->
        {:error, {:native_unavailable, harness}}

      Profiles.native?() ->
        with %{ready: true} <- Profiles.Native.report(harness),
             {:ok, exe, _stat} <- candidate(harness) do
          {:ok, exe}
        else
          _ -> {:error, {:native_unavailable, harness}}
        end

      true ->
        case pin(harness) do
          nil -> registry_binary(harness, &Ontic.Ops.Disk.realpath/1)
          path -> with {:ok, exe, _} <- verify(path), do: {:ok, exe}
        end
    end
  end

  defp disabled_on_starter?(harness) do
    Ontic.Instances.starter?() and Ontic.Instances.Harnesses.off?(harness)
  end

  defp pin(harness), do: Ontic.Env.get(__MODULE__, [])[harness]

  def candidate(harness \\ :codex, realpath \\ &Ontic.Ops.Disk.realpath/1) do
    case pin(harness) do
      nil -> service_binary(harness, realpath)
      path -> verify(path, realpath)
    end
  end

  defp registry_binary(harness, realpath) do
    # Grok's legacy path is a host default, not a starter pin.
    if Ontic.Instances.starter?() and (harness == :grok or is_nil(shim_dir())) do
      with {:ok, exe, _} <- service_binary(harness, realpath), do: {:ok, exe}
    else
      legacy(harness)
    end
  end

  defp service_binary(harness, realpath) do
    name = Map.fetch!(@names, harness)

    dirs =
      case Ontic.Env.get(:service_path) do
        nil ->
          [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            Path.join(Ontic.Paths.home(), ".local/bin")
          ]

        path ->
          String.split(path, ":", trim: true)
      end

    Enum.find_value(dirs, {:error, {:no_executable, harness}}, fn dir ->
      case verify(Path.join(dir, name), realpath) do
        {:ok, _, _} = ok -> ok
        _ -> nil
      end
    end)
  end

  @doc "Check registry launch paths in the catalog's own task, without borrowing a gate reader."
  def catalog_installed?(harness) do
    case pin(harness) do
      nil ->
        with {:ok, path} <- registry_binary(harness, &Ontic.Ops.Disk.raw_realpath/1) do
          match?({:ok, _}, executable_stat(path))
        else
          _ -> false
        end

      path ->
        match?({:ok, _, _}, verify(path, &Ontic.Ops.Disk.raw_realpath/1))
    end
  end

  @doc """
  Whether the program itself is on this machine, for the catalog's own task. A shim stands
  there without its program too, so it is asked, and says exit 127 when it finds none.
  Any other answer, or none in time, proves nothing, so the file counts.
  """
  @spec program_installed?(Ontic.Harness.harness()) :: boolean()
  def program_installed?(harness) do
    here? =
      if Profiles.native?(),
        do: match?({:ok, _, _}, candidate(harness, &Ontic.Ops.Disk.raw_realpath/1)),
        else: catalog_installed?(harness)

    here? and not empty_shim?(pin(harness) || registry_shim(harness))
  end

  defp registry_shim(harness) do
    with false <- Profiles.native?(), {:ok, path} <- legacy(harness), do: path, else: (_ -> nil)
  end

  # Only a file that says it answers this question is asked. The program itself would start.
  defp empty_shim?(path) do
    with "/" <> _ <- path,
         {:ok, head} <- Ontic.HostCatalog.read_head(path, 65_536),
         true <- String.starts_with?(head, "#!") and head =~ "AGENT_SHIM_RESOLVE" do
      env = [{"AGENT_SHIM_RESOLVE", "1"}]
      match?({:ok, {_, 127}}, Ontic.Ops.Cmd.run_group(path, [], env: env, timeout: 3_000))
    else
      _ -> false
    end
  end

  defp verify(path), do: verify(path, &Ontic.Ops.Disk.realpath/1)

  defp verify("/" <> _ = path, realpath) do
    with {:ok, exe} <- realpath.(path),
         false <- checkout?(Path.dirname(exe)),
         {:ok, stat} <- executable_stat(exe) do
      {:ok, exe, Map.take(stat, [:inode, :size, :mtime, :ctime])}
    else
      _ -> {:error, :unsafe_executable}
    end
  end

  defp verify(_, _), do: {:error, :unsafe_executable}

  # Match the Unix executable check in :os.find_executable without using the file server.
  defp executable_stat(path) do
    with {:ok, info} <- :prim_file.read_file_info(path, time: :posix),
         %{type: :regular, mode: mode} = stat <- File.Stat.from_record(info),
         true <- Bitwise.band(mode, 0o111) != 0 do
      {:ok, stat}
    else
      _ -> {:error, :unsafe_executable}
    end
  end

  # Homebrew itself is a git checkout. Its packages live under these roots.
  defp checkout?(dir) when dir in ~w(/opt/homebrew/Caskroom /opt/homebrew/Cellar), do: false
  defp checkout?("/"), do: false

  defp checkout?(dir),
    do: File.exists?(Path.join(dir, ".git"), [:raw]) or checkout?(Path.dirname(dir))

  defp legacy(:grok) do
    case Keyword.get(config(), :grok) do
      "/" <> _ = path -> {:ok, path}
      _ -> {:error, {:no_executable, :grok}}
    end
  end

  defp legacy(harness) do
    case shim_dir() do
      "/" <> _ = dir -> {:ok, Path.join(dir, Map.fetch!(@shims, harness))}
      _ -> {:error, {:no_shim_dir, harness}}
    end
  end

  defp shim_dir do
    Keyword.get_lazy(config(), :shim_dir, fn ->
      case Ontic.Env.get(Ontic.Ops.Health, [])[:shims] do
        [shim | _] when is_binary(shim) -> Path.dirname(shim)
        _ -> nil
      end
    end)
  end
end
