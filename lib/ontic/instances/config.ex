defmodule Ontic.Instances.Config do
  @moduledoc """
  What this host is (ontic.platform.instance_config): its name, the
  domains it serves, which seed set it runs, which harnesses it has and its
  ports.

  Two files describe it:

    * this host's fleet-host-alias file (`Ontic.Paths.fleet_host_alias/0`),
      the name the owner knows the host by, one line, read only. A missing or
      blank file, or one holding `--`, falls back to the short hostname.
    * `instance` in the release's config directory, a JSON object: `id` (this host's instances
      row UUID), `domains` (`work`, `personal` or both), `seed_set` (`home`,
      `work` or `starter`), `enabled_harnesses`, `tailnet_opt_in`, `pg_port`
      (5432), `browser_port` (4848), `agent_port` (4849),
      `default_domain_focus` (`all`, `work` or `personal`), which only older
      releases read: every page starts at All, and `lifetime`, which is
      `temporary` on a machine the owner will delete
      (ontic.decision.temporary_machine_copies) and `lasting` when missing.

  In `:prod`, config/runtime.exs reads both with `read!/1` and refuses to
  boot when the instance file is missing or wrong; bin/ontic-ship writes it
  once for a host whose database already holds its row. `:dev` and `:test`
  read `config :ontic, Ontic.Instances.Config` over `defaults/0`, so a test
  sets a work host with `Ontic.TestEnv.put/2`.
  """

  @harnesses %{
    "claude" => :claude,
    "codex" => :codex,
    "antigravity" => :antigravity,
    "agy" => :antigravity,
    "grok" => :grok
  }
  @all_harnesses [:claude, :codex, :antigravity, :grok]
  @focuses %{"all" => :all, "work" => :work, "personal" => :personal}

  @lifetimes %{"lasting" => :lasting, "temporary" => :temporary}

  @type harness :: :claude | :codex | :antigravity | :grok
  @type seed_set :: :home | :work | :starter
  @type t :: %{
          id: String.t() | nil,
          name: String.t(),
          domains: [:work | :personal],
          seed_set: seed_set(),
          enabled_harnesses: [harness()],
          tailnet_opt_in: boolean(),
          pg_port: pos_integer(),
          browser_port: pos_integer(),
          agent_port: pos_integer(),
          default_domain_focus: :all | :work | :personal,
          lifetime: :lasting | :temporary
        }

  @doc """
  This host's config: `config :ontic, Ontic.Instances.Config` (what
  config/runtime.exs read in `:prod`, or a test's override) over
  `defaults/0`, named by the fleet alias or the hostname when neither names
  it.
  """
  @spec current() :: t()
  def current,
    do: Map.put_new_lazy(settings(), :name, fn -> host_name(Ontic.Paths.fleet_host_alias()) end)

  @doc "One key of `current/0`. Reading any key but `:name` reads no file."
  @spec get(atom()) :: term()
  def get(:name), do: current().name
  def get(key), do: Map.fetch!(settings(), key)

  defp settings do
    overrides = Map.new(Ontic.Env.get(__MODULE__, []))
    config = Map.merge(defaults(), overrides)

    if Map.has_key?(overrides, :default_domain_focus),
      do: config,
      else: Map.put(config, :default_domain_focus, focus_for(config.domains, config.seed_set))
  end

  @doc """
  The module with this distribution's seed set, seeded project, profile
  table, known hosts, bw boards, first plain chat text and work repo owners: `Ontic.Compat.HostDefaults`, or a test's stand-in.
  """
  @spec host() :: module()
  def host, do: Ontic.Env.get(:host_defaults, Ontic.Compat.HostDefaults)

  @doc """
  Default config: both domains, the distribution's seed set, every harness and
  the release's ports.
  """
  @spec defaults() :: map()
  def defaults do
    %{
      id: nil,
      domains: [:work, :personal],
      seed_set: host().default_seed_set(),
      enabled_harnesses: @all_harnesses,
      tailnet_opt_in: false,
      pg_port: 5432,
      browser_port: 4848,
      agent_port: 4849,
      default_domain_focus: :all,
      lifetime: :lasting
    }
  end

  @doc """
  Reads the instance file and the fleet alias under `home` for
  config/runtime.exs. Raises with a sentence that names the file when the
  instance file is missing or wrong.
  """
  @spec read!(Path.t()) :: t()
  def read!(home) do
    path = Path.join(home, ".config/ontic/instance")

    read_instance!(home, path)
  end

  def read_instance!(home, path) do
    case read(
           path,
           Path.join(home, ".config/#{Ontic.Compat.HostDefaults.registry()}/fleet-host-alias")
         ) do
      {:ok, config} ->
        config

      {:error, reason} ->
        raise "Ontic cannot boot: #{path} #{reason}. bin/ontic-ship writes it on a host " <>
                "whose database already has its instance row; on a new host write it by hand."
    end
  end

  @doc "Reads the instance file at `path` and the fleet alias at `alias_path`."
  @spec read(Path.t(), Path.t()) :: {:ok, t()} | {:error, String.t()}
  def read(path, alias_path) do
    with {:ok, body} <- file(path),
         {:ok, json} <- json(body) do
      parse(json, host_name(alias_path))
    end
  end

  @doc "Parses a decoded instance file. `name` is the host's name."
  @spec parse(map(), String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(json, name) when is_map(json) do
    with {:ok, id} <- id(json["id"]),
         {:ok, domains} <- domains(json["domains"]),
         {:ok, seed_set} <-
           one_of(
             json,
             "seed_set",
             %{"home" => :home, "work" => :work, "starter" => :starter},
             nil
           ),
         {:ok, harnesses} <- harnesses(json["enabled_harnesses"]),
         {:ok, focus} <-
           one_of(json, "default_domain_focus", @focuses, focus_for(domains, seed_set)),
         {:ok, pg_port} <- port(json, "pg_port", 5432),
         {:ok, browser_port} <- port(json, "browser_port", 4848),
         {:ok, agent_port} <- port(json, "agent_port", 4849),
         {:ok, tailnet} <- boolean(json, "tailnet_opt_in"),
         {:ok, lifetime} <- one_of(json, "lifetime", @lifetimes, :lasting) do
      {:ok,
       %{
         id: id,
         name: name,
         domains: domains,
         seed_set: seed_set,
         enabled_harnesses: harnesses,
         tailnet_opt_in: tailnet,
         pg_port: pg_port,
         browser_port: browser_port,
         agent_port: agent_port,
         default_domain_focus: focus,
         lifetime: lifetime
       }}
    end
  end

  def parse(_json, _name), do: {:error, "is not a JSON object"}

  @doc """
  The name the owner knows this host by: the fleet alias file's first line, or
  the short hostname when the file is missing, blank or holds `--`.
  """
  @spec host_name(Path.t()) :: String.t()
  def host_name(alias_path) do
    case File.read(alias_path) do
      {:ok, body} ->
        case body |> String.split("\n") |> hd() |> String.trim() do
          name when name in ["", "--"] -> hostname()
          name -> name
        end

      {:error, _reason} ->
        hostname()
    end
  end

  defp hostname do
    {:ok, name} = :inet.gethostname()
    name |> List.to_string() |> String.split(".") |> hd()
  end

  defp focus_for([:work], _seed_set), do: :work
  defp focus_for([:personal], :starter), do: :personal
  defp focus_for(_domains, _seed_set), do: :all

  defp file(path) do
    case File.read(path) do
      {:ok, body} -> {:ok, body}
      {:error, reason} -> {:error, "is missing (#{:file.format_error(reason)})"}
    end
  end

  defp json(body) do
    case Jason.decode(body) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:error, "is not valid JSON"}
    end
  end

  defp id(nil), do: {:error, "has no id, the UUID of this host's instances row"}

  defp id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "has an id that is not a UUID"}
    end
  end

  defp domains(list) when is_list(list) and list != [] do
    parsed = for d <- list, do: Map.get(%{"work" => :work, "personal" => :personal}, d)

    if nil in parsed,
      do: {:error, "lists a domain other than work and personal"},
      else: {:ok, Enum.filter([:work, :personal], &(&1 in parsed))}
  end

  defp domains(_other), do: {:error, "needs domains: work, personal or both"}

  defp harnesses(nil), do: {:ok, @all_harnesses}

  defp harnesses(list) when is_list(list) do
    parsed = for h <- list, do: Map.get(@harnesses, h)

    if nil in parsed,
      do: {:error, "lists a harness other than claude, codex, antigravity and grok"},
      else: {:ok, Enum.filter(@all_harnesses, &(&1 in parsed))}
  end

  defp harnesses(_other), do: {:error, "needs enabled_harnesses as a list"}

  defp one_of(json, key, values, default) do
    case {json[key], default} do
      {nil, nil} -> {:error, "needs #{key}: #{values |> Map.keys() |> Enum.join(" or ")}"}
      {nil, default} -> {:ok, default}
      {value, _} when is_map_key(values, value) -> {:ok, Map.fetch!(values, value)}
      _ -> {:error, "has a #{key} other than #{values |> Map.keys() |> Enum.join(" or ")}"}
    end
  end

  defp port(json, key, default) do
    case Map.get(json, key, default) do
      port when is_integer(port) and port in 1..65_535 -> {:ok, port}
      _ -> {:error, "has a #{key} that is not a port number"}
    end
  end

  defp boolean(json, key) do
    case Map.get(json, key, false) do
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, "has a #{key} that is not true or false"}
    end
  end
end
