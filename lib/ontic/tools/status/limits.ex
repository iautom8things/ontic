defmodule Ontic.Tools.Status.Limits do
  @moduledoc """
  What `status.usage` answers (ontic.tools.status_usage): how full each login of this machine
  is, from the measurement the Usage page reads.
  """
  alias Ontic.Usage

  @type domain :: :work | :personal

  @doc "The logins of this machine. A `work?` session hears of none that is marked personal."
  @spec read(boolean()) :: map()
  def read(work?) do
    measured = Usage.windows()

    %{
      logins: logins(measured, &(not work? or &1 != :personal), & &1),
      not_read:
        for(%{error: "" <> _} = entry <- measured, do: Map.take(entry, [:harness, :error]))
    }
  end

  @doc """
  What another machine hears, only the logins marked `only` when it may hear of one domain. One
  that nobody marked may be of the other, so it stays here. `only_marked` says so in every such
  answer, whatever there is, and an error goes without its words.
  """
  @spec read_for(domain() | nil) :: map()
  def read_for(only) do
    measured = Usage.windows()

    %{
      logins:
        logins(measured, &(only in [nil, &1]), fn _words -> "It could not be read there." end),
      not_read: for(%{error: "" <> _, harness: harness} <- measured, do: %{harness: harness}),
      only_marked: only
    }
    |> compact()
  end

  defp logins(measured, visible?, words) do
    for %{profiles: profiles} <- measured, profile <- profiles, visible?.(profile.domain) do
      compact(%{
        harness: profile.harness,
        login: profile.profile,
        domain: profile.domain,
        checked_at: profile.fetched_at,
        error: profile.error && words.(profile.error),
        windows: for(window <- Usage.visible_limits(profile), do: window(window))
      })
    end
  end

  defp window(window) do
    compact(%{
      window: window.window,
      limit: if(window.limit != "default", do: window.limit),
      state: window.state,
      used_percent: window.used,
      resets_at: window.ends_at
    })
  end

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
end
