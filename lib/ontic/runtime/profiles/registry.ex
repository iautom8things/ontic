defmodule Ontic.Runtime.Profiles.Registry do
  @moduledoc "Read-only profile registry lookup."
  import Ontic.Runtime.Profiles, only: [registry_path: 1]

  def list(harness) do
    case read(harness) do
      {:ok, profiles} -> profiles |> Map.keys() |> Enum.sort()
      _ -> []
    end
  end

  def fetch(harness, name) do
    with {:ok, profiles} <- read(harness) do
      case profiles do
        %{^name => %{"config_dir" => dir} = entry} when is_binary(dir) ->
          with {:ok, home} <- expand(dir),
               do: {:ok, %{home: home, env_home: home, env: env(entry)}}

        _ ->
          {:error, {:unknown_profile, harness, name}}
      end
    end
  end

  @doc "The homes of the profiles the profile manager put aside."
  def archived_homes(harness) do
    case read(harness, "archived_profiles") do
      {:ok, profiles} ->
        for {_name, %{"config_dir" => dir}} when is_binary(dir) <- profiles,
            {:ok, home} <- [expand(dir)],
            do: home

      _ ->
        []
    end
  end

  def read(harness, key \\ "profiles") do
    case :prim_file.read_file(registry_path(harness)) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{^key => profiles}} when is_map(profiles) -> {:ok, profiles}
          _ -> {:ok, %{}}
        end

      {:error, _} ->
        {:error, {:no_registry, harness}}
    end
  end

  defp env(%{"env" => env}) when is_map(env) do
    env
    |> Enum.filter(fn {k, v} -> is_binary(k) and is_binary(v) end)
    |> Enum.sort()
  end

  defp env(_entry), do: []

  # config_dir may start with a tilde or name variables, as the registries
  # write it.
  defp expand(dir) do
    variables = ~r/\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))/
    # The folders Ontic keeps from its commands (ChildEnv.forget_own_places/0).
    env = Map.merge(Ontic.Env.get(:own_folders, %{}), System.get_env())

    missing =
      Regex.scan(variables, dir)
      |> Enum.find_value(fn
        [_, "", name] -> if not Map.has_key?(env, name), do: name
        [_, name] -> if not Map.has_key?(env, name), do: name
      end)

    if missing do
      {:error, {:unset_profile_variable, missing}}
    else
      path =
        Regex.replace(variables, dir, fn _, braced, bare ->
          Map.fetch!(env, if(braced == "", do: bare, else: braced))
        end)

      {:ok, Path.expand(path)}
    end
  end
end
