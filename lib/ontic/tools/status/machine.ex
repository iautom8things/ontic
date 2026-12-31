defmodule Ontic.Tools.Status.Machine do
  @moduledoc """
  What `status.machine` answers (ontic.tools.status_machine): the build that runs here, the
  update that waits, the health fields and mcpd with its mounts. It reads and changes nothing.
  """
  alias Ontic.{Domains, HostCatalog, Instances, Updates}
  alias Ontic.HostCatalog.Mcp
  alias Ontic.Ops.Health

  # The harness report of a starter names logins of both domains, and the build stands above.
  @not_health [:readiness, :sha, :pid]

  @doc "This machine. A `work?` session hears of no personal mount or login."
  @spec read(boolean()) :: map()
  def read(work?) do
    {_status, health} = Health.report()

    updates()
    |> uncounted(work? and :personal in Instances.local_domains())
    |> Map.merge(%{
      machine: Instances.name(),
      health: Map.drop(health, @not_health),
      mcpd: mcpd(if(work?, do: :work))
    })
  end

  @doc """
  This machine for a link that serves `domain` alone: the mounts and logins of that domain, how
  each health field is without its reason, which can name anything here, and never how many work.
  """
  @spec for_domain(:work | :personal) :: map()
  def for_domain(domain) do
    {_status, health} = Health.report()

    health =
      for {field, value} <- Map.drop(health, @not_health),
          field == :failing or is_binary(value) or is_boolean(value),
          into: %{},
          do: {field, if(is_binary(value), do: value |> String.split(":") |> hd(), else: value)}

    updates()
    |> uncounted(true)
    |> Map.merge(%{machine: Instances.name(), health: health, mcpd: mcpd(domain)})
  end

  defp updates do
    case Updates.Machine.status() do
      nil ->
        found = Updates.snapshot()

        %{
          runs: Map.take(found.current, [:version, :sha, :built_at]),
          updates: %{phase: found.phase, waiting: found.target, error: found.error}
        }

      status ->
        # How many agents a restart met counts those of both domains.
        last = status.last && Map.delete(status.last, :agents)

        updates =
          status
          |> Map.take([:automatic, :paused_until, :work, :waiting])
          |> Map.put(:last, last)

        %{runs: status.runs, updates: updates}
    end
  end

  # The updater counts the sessions of both domains while it waits for them.
  defp uncounted(%{updates: %{waiting: %{why: :quiet}}} = read, true),
    do: put_in(read.updates.waiting.text, nil)

  defp uncounted(read, _alone?), do: read

  defp mcpd(domain) do
    HostCatalog.ensure_fresh()
    host = HostCatalog.snapshot()
    logins = Domains.snapshot(nil)

    %{
      switched_off: host.mcpd_off?,
      read: host.checked_at != nil and host.mounts_error == nil,
      checked_at: host.checked_at,
      mounts:
        for %{profiles: fence} = mount <- host.mounts, Mcp.serves?(fence, domain, logins) do
          %{
            name: mount.name,
            profiles: fence && Enum.filter(fence, &Mcp.serves?([&1], domain, logins))
          }
        end
    }
  end
end
