defmodule Ontic.Compat.HostFile do
  @moduledoc """
  Reads `host.json`, the values that are private to one machine, so one public
  build serves every machine (ontic.platform.host_file).

  The file sits beside the instance file and is a JSON object. A key replaces
  the function of the same name in `Ontic.Compat.HostDefaults`, and a key it
  leaves out keeps the public default. config/runtime.exs reads it once, at
  start. An example with every shape is test/fixtures/host.json.

  A file that is there but cannot be used never stops the start. Ontic then runs
  on the last file that worked, which it keeps in the state folder, and Home says
  so (`problem/0`).
  """

  @domains %{"work" => :work, "personal" => :personal}
  @harnesses %{
    "claude" => :claude,
    "codex" => :codex,
    "antigravity" => :antigravity,
    "grok" => :grok
  }

  # A map of words takes one of them, {:list, type} a list, {:map, type} an
  # object with any keys, {:record, fields} an object with exactly these keys
  # and {:tuple, fields} the same, kept as a tuple in this order.
  @place {:tuple, path: :string, domain: @domains}
  @fields [
    hidden_skills: {:list, :string},
    secret_scanner: %{"builtin" => Ontic.Secrets.Builtin, "cli" => Ontic.Secrets.CLI},
    terminal_runners: {:list, :string},
    terminals: {:record, backend: %{"rex" => "rex", "tmux" => "tmux"}},
    default_seed_set: %{"home" => :home, "work" => :work, "starter" => :starter},
    starter_run_free: {:list, :string},
    seed_project:
      {:record,
       project: {:record, slug: :string, name: :string, domain: @domains, handover_from: :string},
       lead:
         {:record,
          slug: :string,
          name: :string,
          kind: %{"chat" => :chat},
          instructions: :string,
          tools: {:list, :string},
          mcpd_mounts: {:list, :string},
          harness: @harnesses,
          model: :string,
          profile: :string,
          permission: %{"ask" => :ask, "run_free" => :run_free}}},
    services: {:map, :string},
    work_mounts: {:list, :string},
    work_skills: {:list, :string},
    mcpd_approved: {:list, {:tuple, server: :string, tool: :string}},
    mcpd_lifecycle: {:map, {:list, :string}},
    ship_label: :string,
    project_label: :string,
    prompt_examples: {:map, :string},
    v1_home_row: :string,
    plain_v1: :string,
    owner: :string,
    label: :string,
    profile: :string,
    mcp_profile: :string,
    project: :string,
    remote: :string,
    github_account: :string,
    known_hosts: {:list, :string},
    work_owners: {:list, :string},
    vault_folder: :string,
    registry: :string,
    diagnose: :string,
    boards: {:list, @place},
    shim_dir: :string,
    repos: {:record, roots: {:list, :string}, domain_rules: {:list, @place}},
    profiles: {:list, {:tuple, harness: @harnesses, name: :string, domain: @domains}}
  ]
  @names Enum.map(@fields, fn {key, _type} -> Atom.to_string(key) end)

  @doc "What Home says about this host's file, or nil when nothing is wrong."
  @spec problem() :: String.t() | nil
  def problem, do: Ontic.Env.get(:host_file_problem)

  @doc """
  The values in the file at `path` and what is wrong with it, if anything.
  `copy` is where the last file that worked is kept.
  """
  @spec read(Path.t(), Path.t()) :: {map(), String.t() | nil}
  def read(path, copy) do
    case load(path) do
      {:ok, body, values, unknown} ->
        kept = keep(copy, body)
        {values, unknown_words(path, unknown) || kept}

      :missing ->
        {%{}, nil}

      {:error, why} ->
        case load(copy) do
          {:ok, _body, values, _unknown} ->
            {values, "#{path} #{why}. Ontic runs on the last copy that worked."}

          _none ->
            {%{}, "#{path} #{why}. Ontic runs on its public defaults."}
        end
    end
  end

  defp load(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{} = json} <- Jason.decode(body),
         {:ok, values} <- values(json) do
      {:ok, body, values, Map.keys(json) -- @names}
    else
      {:error, :enoent} -> :missing
      {:error, reason} when is_atom(reason) -> {:error, "cannot be read (#{reason})"}
      {:error, %Jason.DecodeError{}} -> {:error, "is not valid JSON"}
      {:ok, _not_an_object} -> {:error, "is not a JSON object"}
      {:wrong, key} -> {:error, "has a wrong value for #{key}"}
    end
  end

  defp values(json) do
    Enum.reduce_while(@fields, {:ok, %{}}, fn {key, type}, {:ok, values} ->
      with {:ok, value} <- Map.fetch(json, Atom.to_string(key)),
           {:ok, value} <- cast(type, value) do
        {:cont, {:ok, Map.put(values, key, value)}}
      else
        :error -> {:cont, {:ok, values}}
        :wrong -> {:halt, {:wrong, key}}
      end
    end)
  end

  defp cast(:string, value) when is_binary(value),
    do: if(String.trim(value) == "", do: :wrong, else: {:ok, value})

  defp cast({:list, type}, values) when is_list(values), do: cast_all(values, &cast(type, &1))

  defp cast({:map, type}, %{} = map) do
    with {:ok, values} <- cast_all(Map.values(map), &cast(type, &1)),
         do: {:ok, map |> Map.keys() |> Enum.zip(values) |> Map.new()}
  end

  defp cast({:record, fields}, %{} = map) do
    with {:ok, values} <- cast_fields(fields, map),
         do: {:ok, fields |> Keyword.keys() |> Enum.zip(values) |> Map.new()}
  end

  defp cast({:tuple, fields}, %{} = map) do
    with {:ok, values} <- cast_fields(fields, map), do: {:ok, List.to_tuple(values)}
  end

  defp cast(words, value) when is_map_key(words, value), do: Map.fetch(words, value)
  defp cast(_type, _value), do: :wrong

  defp cast_fields(fields, map),
    do: cast_all(fields, fn {key, type} -> cast(type, map[Atom.to_string(key)]) end)

  defp cast_all(items, cast) do
    results = Enum.map(items, cast)
    if :wrong in results, do: :wrong, else: {:ok, Enum.map(results, &elem(&1, 1))}
  end

  # An older build may meet a newer file, so a key it does not know is no
  # reason to drop the others.
  defp unknown_words(_path, []), do: nil

  defp unknown_words(path, keys),
    do: "#{path} has keys Ontic does not know: #{keys |> Enum.sort() |> Enum.join(", ")}."

  defp keep(copy, body) do
    if File.read(copy) != {:ok, body} do
      new = "#{copy}.#{System.pid()}"

      with :ok <- File.mkdir_p(Path.dirname(copy)),
           :ok <- File.write(new, body),
           :ok <- File.chmod(new, 0o600),
           :ok <- File.rename(new, copy) do
        nil
      else
        {:error, reason} -> "Ontic could not keep a copy of its host file at #{copy} (#{reason})."
      end
    end
  end
end
