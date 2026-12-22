defmodule Ontic.HostCatalog.Mcp do
  @moduledoc """
  The mcpd mounts this machine serves, read for `Ontic.HostCatalog`: the
  mount names in mcpd's released mounts.json, whether its disabled switch
  exists, and the profiles each mount is fenced to, from
  `.mounts.<name>.profiles` in mcpd's config.json.

  The fences only shape hints on the agent pages; mcpd enforces them.
  config.json holds credentials too, so the scan keeps only the fence lists
  and never logs the file or a decode error, which would carry its bytes.
  It never reads mcpd's token.
  """

  @limit 262_144

  @type mount :: %{name: String.t(), profiles: [String.t()] | nil}

  @doc """
  The mounts in name order, each with its fence or nil, and whether mcpd is
  switched off. `paths` holds `:mounts`, `:disabled` and `:config`.
  """
  @spec scan(%{mounts: Path.t(), disabled: Path.t(), config: Path.t()}, Ontic.HostCatalog.io()) ::
          {:ok, %{mounts: [mount()], off?: boolean()}} | {:error, term()}
  def scan(paths, io) do
    off? =
      match?({:ok, _}, io.(paths.disabled, fn -> :prim_file.read_link_info(paths.disabled) end))

    fences = fences(paths.config, io)

    with {:ok, %{"mounts" => mounts}} <- json(paths.mounts, io),
         names when is_list(names) <- names(mounts) do
      mounts = for name <- Enum.sort(names), do: %{name: name, profiles: Map.get(fences, name)}
      {:ok, %{mounts: mounts, off?: off?}}
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :unreadable}
    end
  end

  defp names(mounts) when is_map(mounts), do: mounts |> Map.keys() |> Enum.filter(&is_binary/1)

  defp names(mounts) when is_list(mounts),
    do: for(%{"name" => name} <- mounts, is_binary(name), do: name)

  defp names(_mounts), do: nil

  defp fences(path, io) do
    case json(path, io) do
      {:ok, %{"mounts" => mounts}} when is_map(mounts) ->
        for {name, %{"profiles" => profiles}} <- mounts,
            is_list(profiles),
            into: %{},
            do: {name, Enum.filter(profiles, &is_binary/1)}

      _none ->
        %{}
    end
  end

  defp json(path, io) do
    case Ontic.HostCatalog.read_head(path, @limit, io) do
      {:ok, bytes} when byte_size(bytes) >= @limit ->
        {:error, :too_large}

      {:ok, bytes} ->
        case Jason.decode(bytes) do
          {:ok, map} when is_map(map) -> {:ok, map}
          _error -> {:error, :unreadable}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
