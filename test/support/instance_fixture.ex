defmodule Ontic.InstanceFixture do
  @moduledoc """
  Writes the instance file config/runtime.exs reads in `:prod`
  (`Ontic.Instances.Config`) into a tmp home: a home host serving both
  domains unless `attrs` says otherwise.
  """

  @home %{
    "id" => "0193a000-0000-7000-8000-000000000001",
    "domains" => ["work", "personal"],
    "seed_set" => "home",
    "enabled_harnesses" => ["claude", "codex", "antigravity", "grok"],
    "tailnet_opt_in" => true
  }

  @doc "Writes `<home>/.config/ontic/instance`; returns its path."
  @spec write!(Path.t(), map()) :: Path.t()
  def write!(home, attrs \\ %{}) do
    path = Path.join(home, ".config/ontic/instance")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(Map.merge(@home, attrs)))
    path
  end

  @doc "Read a production boot fixture without the XDG directories of the host or what an Ontic session sets."
  def runtime(home, overrides \\ %{}) do
    env =
      ~w(XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME XDG_CACHE_HOME ONTIC_PROFILES_ROOT ONTIC_SHIM_DIR ONTIC_BW_BOARDS
         ONTIC_CLAUDE_BIN ONTIC_CODEX_BIN ONTIC_ANTIGRAVITY_BIN ONTIC_AGY_BIN ONTIC_GROK_BIN
         ONTIC_GITHUB_PERSONAL_ACCOUNT ONTIC_GITHUB_WORK_ACCOUNT)
      |> Map.new(&{&1, nil})
      |> Map.put("HOME", home)
      |> Map.merge(overrides)

    previous = Map.new(env, fn {name, _} -> {name, System.get_env(name)} end)

    try do
      apply_env(env)
      read_runtime()
    after
      apply_env(previous)
    end
  end

  @doc "Reads config/runtime.exs as a release does, in the OS environment as it is."
  def read_runtime do
    host_file = Application.get_env(:ontic, :host_file, %{})

    try do
      Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)
    after
      Application.put_env(:ontic, :host_file, host_file)
    end
  end

  defp apply_env(vars) do
    Enum.each(vars, fn
      {key, nil} -> System.delete_env(key)
      {key, value} -> System.put_env(key, value)
    end)
  end
end
