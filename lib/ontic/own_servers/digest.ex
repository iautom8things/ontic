defmodule Ontic.OwnServers.Digest do
  @moduledoc """
  A digest of how a program's own server is set up, so a yes for it holds only while that
  stays the same (ontic.runtime.own_servers.same_setup).

  It covers where the server is from, its command, every argument, the folder it starts in,
  its address, the command that gives its headers, and the names of its environment
  variables and headers, with the variable that holds its bearer token. The values of
  those are often secrets, so they never go in, and neither does what the command says.
  """

  @urls ~w(url serverUrl httpUrl)
  @headers ~w(headers http_headers env_http_headers)
  # The folder, the command Claude or Codex runs for the headers, and the name of a variable.
  @texts ~w(cwd headersHelper http_headers_helper bearer_token_env_var)

  @doc "Every key of a definition that the digest reads."
  @spec keys() :: [String.t()]
  def keys, do: ~w(command args env env_vars) ++ @urls ++ @headers ++ @texts

  @doc """
  The digest of a server from `source`, or nil when its setup cannot be read. Give every
  definition that could be the one the program takes: a change to any of them counts.
  """
  @spec of(String.t(), [term()]) :: String.t() | nil
  def of(source, [_ | _] = definitions) do
    parts = Enum.map(definitions, &parts/1)

    if Enum.all?(parts) do
      :sha256 |> :crypto.hash(Jason.encode!([source | parts])) |> Base.encode16(case: :lower)
    end
  end

  def of(_source, []), do: nil

  defp parts(%{} = definition) do
    command = definition["command"]
    args = definition["args"] || []
    urls = given(definition, @urls)
    texts = given(definition, @texts)

    with true <- command != nil or urls != [],
         true <- is_nil(command) or is_binary(command),
         true <- texts?(args) and texts?(Enum.map(urls ++ texts, &List.last/1)),
         {:ok, env} <- names(definition, ["env"]),
         {:ok, passed} <- passed(definition["env_vars"]),
         {:ok, headers} <- names(definition, @headers) do
      [command, args, urls, texts, Enum.sort(env ++ passed), headers]
    else
      _unreadable -> nil
    end
  end

  defp parts(_definition), do: nil

  defp given(definition, keys), do: for(key <- keys, text = definition[key], do: [key, text])

  defp texts?(list), do: is_list(list) and Enum.all?(list, &is_binary/1)

  defp names(definition, keys) do
    maps = for key <- keys, map = definition[key], do: map

    if Enum.all?(maps, &is_map/1),
      do: {:ok, maps |> Enum.flat_map(&Map.keys/1) |> Enum.sort()},
      else: :error
  end

  # Codex also names variables it passes on from its own environment.
  defp passed(nil), do: {:ok, []}

  defp passed(vars) when is_list(vars) do
    names = Enum.map(vars, fn var -> if is_map(var), do: var["name"], else: var end)
    if texts?(names), do: {:ok, names}, else: :error
  end

  defp passed(_vars), do: :error
end
