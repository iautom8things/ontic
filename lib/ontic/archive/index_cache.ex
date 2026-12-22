defmodule Ontic.Archive.IndexCache do
  @moduledoc "A shared byte-offset index for the 16 most recently opened archives."
  use GenServer

  @limit 16

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Reuse a frozen file's index while its recorded digest and file metadata agree."
  def open(archive_id, files, build) do
    with {:ok, signature} <- signature(files) do
      key = {archive_id, signature}

      case GenServer.call(__MODULE__, {:get, key}) do
        nil -> build_once(key, files, build)
        entry -> {:ok, entry}
      end
    end
  end

  defp build_once({archive_id, before} = key, files, build) do
    :global.trans(
      {{__MODULE__, archive_id}, self()},
      fn ->
        case GenServer.call(__MODULE__, {:get, key}) do
          nil ->
            with entries when is_list(entries) <- build.(files),
                 {:ok, ^before} <- signature(files) do
              {:ok, GenServer.call(__MODULE__, {:store, key, entries}, :infinity)}
            else
              {:ok, _after} ->
                {:error, :changed}

              error ->
                error
            end

          entry ->
            {:ok, entry}
        end
      end,
      [node()]
    )
  end

  defp signature(files) do
    Enum.reduce_while(files, {:ok, []}, fn file, {:ok, acc} ->
      case Ontic.Archive.ArchiveFile.checked_stat(file) do
        {:ok, %{type: :regular} = stat} ->
          {:cont,
           {:ok, [{file.path, stat.size, stat.mtime, file.sha256, stat.inode, stat.ctime} | acc]}}

        {:ok, _other} ->
          {:halt, {:error, :enoent}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  def row(key, position), do: lookup({key, position})
  def position(key, uuid), do: lookup({key, {:uuid, uuid}})
  def present?(key), do: :ets.member(__MODULE__, {key, :present})
  def invalidate(key), do: GenServer.call(__MODULE__, {:invalidate, key})

  defp lookup(index) do
    case :ets.lookup(__MODULE__, index) do
      [{^index, value}] -> {:ok, value}
      [] -> :error
    end
  end

  @impl GenServer
  def init(nil) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, []}
  end

  @impl GenServer
  def handle_call({:get, key}, _from, lru) do
    case List.keytake(lru, key, 0) do
      {{^key, entry}, rest} -> {:reply, entry, [{key, entry} | rest]}
      nil -> {:reply, nil, lru}
    end
  end

  def handle_call({:store, {archive_id, _} = key, rows}, _from, lru) do
    token = make_ref()

    rows
    |> Enum.with_index()
    |> Enum.each(fn {{_path, _offset, _bytes, uuid} = row, i} ->
      :ets.insert(__MODULE__, [{{token, i}, row}, {{token, {:uuid, uuid}}, i}])
    end)

    :ets.insert(__MODULE__, {{token, :present}, true})
    entry = %{token: token, fingerprint: key, count: length(rows)}

    {old_versions, rest} = Enum.split_with(lru, fn {{id, _}, _entry} -> id == archive_id end)
    {keep, evicted} = Enum.split([{key, entry} | rest], @limit)
    Enum.each(old_versions ++ evicted, fn {_key, old} -> delete(old.token) end)
    {:reply, entry, keep}
  end

  def handle_call({:invalidate, token}, _from, lru) do
    delete(token)
    {:reply, :ok, Enum.reject(lru, fn {_key, entry} -> entry.token == token end)}
  end

  defp delete(token) do
    :ets.match_delete(__MODULE__, {{token, :_}, :_})
  end
end
