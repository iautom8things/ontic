defmodule Ontic.OwnServers.SettingsFile do
  @moduledoc """
  Reads a JSON file that says which MCP servers a program has.

  A file that gives a key twice in one object is `:twice`: Jason keeps the first and the
  programs the last, so nobody can tell which of the two counts.

  A program can be writing its file while Ontic reads it. So `settled/1` looks again shortly
  after, and only a file that stays unreadable counts as such.
  """
  alias Jason.OrderedObject

  # In ms, between one look and the next.
  @waits [20, 60, 120]

  @doc "What `path` says, `:none` with no such file, or why Ontic cannot go by it."
  @spec read(Path.t()) :: {:ok, map()} | :none | :twice | :unreadable
  def read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %OrderedObject{} = object} <- Jason.decode(text, objects: :ordered_objects) do
      plain(object)
    else
      {:error, reason} when reason in [:enoent, :enotdir] -> :none
      _unreadable -> :unreadable
    end
  end

  @doc "`object` and all in it as plain maps, unless one of them has a key twice."
  @spec plain(OrderedObject.t()) :: {:ok, map()} | :twice
  def plain(%OrderedObject{} = object) do
    {:ok, map(object)}
  catch
    :twice -> :twice
  end

  defp map(%OrderedObject{values: values}) do
    map = Map.new(values, fn {key, value} -> {key, map(value)} end)
    if map_size(map) == length(values), do: map, else: throw(:twice)
  end

  defp map(list) when is_list(list), do: Enum.map(list, &map/1)
  defp map(text_or_number), do: text_or_number

  @doc "The answer of `look`, which runs again shortly after while it says `:unreadable`."
  @spec settled((-> answer)) :: answer when answer: term()
  def settled(look), do: settled(look, @waits)

  defp settled(look, []), do: look.()

  defp settled(look, [ms | waits]) do
    with :unreadable <- look.() do
      Ontic.Env.get(:own_servers_pause, &Process.sleep/1).(ms)
      settled(look, waits)
    end
  end
end
