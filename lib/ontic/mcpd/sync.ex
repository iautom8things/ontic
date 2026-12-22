defmodule Ontic.Mcpd.Sync do
  @moduledoc """
  Bridges Ontic's live per-project/per-agent autonomy state into `mcpd`:

    * `extra_claims/2` returns the optional Tier B `X-Mcpd-Ontic-Session`
      claims (`"ag"`, `"pr"`, `"auto"`) merged by `Ontic.Runtime` when signing
      a harness launch token.
    * `active_entries/0` builds the `"active"` list for
      `POST /ontic/sessions/reconcile`, including each live session's current
      `"autonomy"` grants (always carrying `"scopes"` so an empty list triggers
      instant revocation in `mcpd`).
    * `trigger/0` notifies `Ontic.Mcpd.Poller` to reconcile live session grants
      with `mcpd` immediately when project or agent autonomy changes.
  """

  alias Ontic.{Agents, Autonomy, Repo, Runtime}
  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Mcpd.Poller
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session

  @doc """
  Extra signed claims merged into Tier B `X-Mcpd-Ontic-Session` tokens:
  `%{"ag" => agent_slug, "pr" => project_slug, "auto" => mcpd_grants}`.

  Omits `"ag"` or `"pr"` when unavailable and always includes `"auto"` in the
  exact wire format `mcpd` expects.
  """
  @spec extra_claims(Version.t() | map() | nil, Project.t() | map() | nil) :: map()
  def extra_claims(version, project \\ nil) do
    effective = Autonomy.effective(project, version)

    %{"auto" => Autonomy.to_mcpd_grants(effective)}
    |> maybe_put("ag", agent_slug(version))
    |> maybe_put("pr", project_slug(project))
  end

  @doc """
  Active session entries for `POST /ontic/sessions/reconcile`, pairing every
  live `mcpd` session's `sid` and `jti` with its current live `autonomy` grants.
  """
  @spec active_entries() :: [map()]
  def active_entries do
    for {sid, jti} <- Runtime.active_mcpd_sessions() do
      autonomy = live_autonomy(sid)

      %{
        "sid" => sid,
        "jti" => jti,
        "autonomy" => Autonomy.to_mcpd_grants(autonomy)
      }
    end
  end

  @doc """
  Triggers an immediate session-autonomy sync with `mcpd` when the poller is
  running. Never blocks the caller and safely no-ops when the poller is off.
  """
  @spec trigger() :: :ok
  def trigger do
    case Process.whereis(Poller) do
      nil -> :ok
      _pid -> Poller.sync_sessions()
    end
  end

  defp live_autonomy(sid) do
    case Rows.autonomy(sid) do
      %{} = autonomy ->
        autonomy

      nil ->
        try do
          sid
          |> then(&Repo.get(Session, &1))
          |> Autonomy.for_session()
        rescue
          _ -> Autonomy.defaults()
        end
    end
  end

  defp agent_slug(%Version{agent: %Agent{slug: slug}}) when is_binary(slug) and slug != "",
    do: slug

  defp agent_slug(%Version{agent_id: id}) when is_binary(id) do
    case Agents.get(id) do
      %Agent{slug: slug} when is_binary(slug) and slug != "" -> slug
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp agent_slug(%{agent_slug: slug}) when is_binary(slug) and slug != "", do: slug

  defp agent_slug(%{agent_id: id}) when is_binary(id) do
    case Agents.get(id) do
      %Agent{slug: slug} when is_binary(slug) and slug != "" -> slug
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp agent_slug(_version), do: nil

  defp project_slug(%Project{slug: slug}) when is_binary(slug) and slug != "", do: slug
  defp project_slug(%{slug: slug}) when is_binary(slug) and slug != "", do: slug
  defp project_slug(_project), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value) when is_binary(value), do: Map.put(map, key, value)
end
