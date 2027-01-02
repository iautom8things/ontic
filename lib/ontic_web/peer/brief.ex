defmodule OnticWeb.Peer.Brief do
  @moduledoc """
  What this machine says of itself to a linked one that it only connects to and that reads no
  snapshot here (`Ontic.Fleet.Line`, kind `machine`). It has the names and values of the
  snapshot, and only what a card there needs to offer an update or a move to this machine, and the
  page of the chief of staff to offer the one here (`Ontic.Fleet.Asked`).
  """
  alias Ontic.{Instances, Projects}
  alias Ontic.Fleet.Protocol
  alias Ontic.Projects.Repository
  alias OnticWeb.Peer.ReadController

  @doc "It over a link for `domains`, with the projects of `domain`."
  @spec answer([:work | :personal], :work | :personal) :: map()
  def answer(domains, domain) do
    %{
      "instance_id" => Instances.local!().id,
      "protocol_version" => Protocol.version(),
      "updates" => ReadController.updates_json(domains),
      "leads" => projects(domain),
      "capabilities" => %{"chief_here" => Ontic.Agents.Rest.here?()}
    }
  end

  defp projects(domain) do
    projects = for project <- Projects.list(as: :owner), project.domain == domain, do: project
    repositories = Repository.all(projects)

    for project <- projects do
      Map.merge(
        %{"slug" => project.slug, "name" => project.name, "domain" => project.domain},
        Repository.wire(repositories[project.id])
      )
    end
  end
end
