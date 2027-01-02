defmodule Ontic.Projects.LinkedFolder do
  @moduledoc """
  Which folders a link may have a project work in (ontic.web.project.req.linked_edit,
  ontic.agents.project_setup). The files of that folder go over the link.

  A link for both domains may take any. One for a single domain takes no folder near the notes
  vault, and, unless this machine holds nothing of the other domain (`OnticWeb.Peer.Scope.sees_all?/1`),
  only one that is known to be of its domain, with nothing of the other one inside.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Projects.{Project, VaultFolder}
  alias Ontic.Repo
  alias Ontic.Repos.Browser
  alias OnticWeb.Peer.Scope

  @type domains :: [Browser.domain()]

  @doc """
  Whether a link for `domains` may take `folder`. This looks once. What comes to lie at the path of a
  folder that is not there yet, such as a link to another one, is not looked at again.
  """
  @spec allowed?(Path.t(), domains()) :: boolean()
  def allowed?(folder, domains) do
    folder = Path.expand(folder)
    clear?(folder, domains) and (Scope.sees_all?(domains) or known?(folder, domains))
  end

  @doc "Whether `folder` has nothing that is not the link's: for one whose domain is settled already."
  @spec clear?(Path.t(), domains()) :: boolean()
  def clear?(folder, domains) do
    case Enum.uniq(domains) do
      [only] ->
        not VaultFolder.near?(folder) and
          (Scope.sees_all?([only]) or not Browser.mixed?(folder, only))

      _both ->
        true
    end
  end

  defp known?(folder, [only | _]) do
    Repo.exists?(from p in Project, where: p.domain == ^only and p.workdir == ^folder) or
      Browser.of?(folder, only)
  end
end
