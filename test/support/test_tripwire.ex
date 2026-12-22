defmodule Ontic.TestTripwire do
  @moduledoc """
  The check test/test_helper.exs runs before ExUnit starts. A test run stops
  with a non-zero exit when an Ontic.Paths root sits under the OS user's real
  home (looked up from the user database, so a HOME moved to tmp does not hide
  it) or when the :ontic config points at mcpd's port 7425 on loopback: a URL
  string or %URI{}, or a host, hostname or :ip paired with port 7425 in a
  keyword list or a map with atom or string keys, whatever the host's case.
  """

  @mcpd_port 7425
  @loopback ["127.0.0.1", "localhost", "::1", "[::1]"]
  @loopback_ips [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]
  @url ~r{(?:^|[/@])(?:127\.0\.0\.1|localhost|\[::1\]):7425(?:[^0-9]|$)}i

  @doc """
  Halts the VM with status 1, after printing every violation, when there is one.
  """
  def check!(opts \\ []) do
    case violations(opts) do
      [] ->
        :ok

      found ->
        IO.puts(:stderr, message(found))
        System.halt(1)
    end
  end

  @doc """
  Every violation as a line. `opts` replace the inputs: `:roots` (default
  `Ontic.Paths.roots/0`), `:env` (the :ontic application env) and
  `:real_home`.
  """
  def violations(opts \\ []) do
    roots = Keyword.get_lazy(opts, :roots, &Ontic.Paths.roots/0)
    env = Keyword.get_lazy(opts, :env, fn -> Application.get_all_env(:ontic) end)
    real_home = Keyword.get_lazy(opts, :real_home, &real_home/0)

    home_violations(roots, real_home) ++ url_violations(env)
  end

  @doc """
  The OS user's home from the user database, whatever HOME says. `env` is
  passed to the shell that looks it up.
  """
  def real_home(env \\ []) do
    {home, 0} = System.cmd("sh", ["-c", "eval echo ~$(id -un)"], env: env)
    String.trim(home)
  end

  defp message(found) do
    Enum.join(["test_helper: refusing to run tests" | Enum.map(found, &"  #{&1}")], "\n")
  end

  defp home_violations(roots, real_home) do
    for {name, root} <- Enum.sort(roots), under?(root, real_home) do
      "Ontic.Paths #{name} root #{root} sits under the real home #{real_home}"
    end
  end

  defp under?(path, home), do: path == home or String.starts_with?(path, home <> "/")

  defp url_violations(env) do
    env
    |> values()
    |> Enum.flat_map(fn
      {:url, url} ->
        if Regex.match?(@url, url), do: ["#{url} points at mcpd's port 7425"], else: []

      {:host_port, host} ->
        ["#{host}:#{@mcpd_port} in a host and port pair points at mcpd"]
    end)
    |> Enum.uniq()
  end

  # Every string in the env, plus any %URI{}, keyword list, list of pairs or
  # map (atom or string keys) that pairs a loopback host or :ip with port
  # 7425. Hosts compare without case.
  defp values(term) when is_binary(term), do: [{:url, term}]

  defp values(%URI{host: host, port: port} = uri) do
    if loopback?(host) and port == @mcpd_port,
      do: [{:host_port, host}],
      else: [{:url, URI.to_string(uri)}]
  end

  defp values(term) when is_map(term) and not is_struct(term),
    do: pair(Map.to_list(term)) ++ Enum.flat_map(term, fn {k, v} -> values(k) ++ values(v) end)

  defp values(term) when is_list(term) do
    pairs = if Enum.all?(term, &match?({_k, _v}, &1)), do: pair(term), else: []
    pairs ++ Enum.flat_map(term, &values/1)
  end

  defp values(term) when is_tuple(term), do: term |> Tuple.to_list() |> values()
  defp values(_term), do: []

  defp pair(kv) do
    host = Enum.find_value(kv, fn {k, v} -> key(k) in ["host", "hostname", "ip"] && v end)
    port = Enum.find_value(kv, fn {k, v} -> key(k) == "port" && v end)

    if loopback?(host) and port in [@mcpd_port, Integer.to_string(@mcpd_port)],
      do: [{:host_port, host_label(host)}],
      else: []
  end

  defp key(k) when is_atom(k) or is_binary(k), do: to_string(k)
  defp key(_k), do: nil

  defp loopback?(host) when is_binary(host), do: String.downcase(host) in @loopback
  defp loopback?(host) when is_tuple(host), do: host in @loopback_ips
  defp loopback?(_host), do: false

  defp host_label(host) when is_tuple(host), do: host |> :inet.ntoa() |> to_string()
  defp host_label(host), do: host
end
