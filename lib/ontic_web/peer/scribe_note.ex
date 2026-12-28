defmodule OnticWeb.Peer.ScribeNote do
  @moduledoc """
  A Scribe note that waits here, as another of the owner's machines sees and
  decides it (ontic.attention.remote_approvals). Its text goes only to a machine
  whose link serves the project's domain, and only such a machine may answer it.
  `local_only` stays in the detail, so a machine on an older Ontic, which cannot
  show the text, still offers nothing.
  """
  alias Ontic.{Attention, Pending, Projects, Repo}
  alias Ontic.Attention.Row
  alias Ontic.Fleet.Remote
  alias OnticWeb.ThreadLive.Home

  @bare %{"local_only" => true}

  @doc "What the other machine draws of the note."
  @spec detail(Pending.Item.t()) :: map()
  def detail(item), do: Map.put(@bare, "note", item.summary)

  @doc "A snapshot's waiting item without the note's text when `key_focus` does not serve it."
  @spec withhold(map(), atom()) :: map()
  def withhold(%{"detail" => %{"note" => _}, "domain" => domain} = json, key_focus)
      when key_focus != :all and key_focus != domain,
      do: %{json | "detail" => @bare, "digest" => Remote.digest(@bare)}

  def withhold(json, _key_focus), do: json

  @doc "The answer to a decision on a note outside `domains`, or nil."
  @spec refusal(String.t(), [atom()]) :: {integer(), map()} | nil
  def refusal("item-" <> id, domains) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{refs: %{"scribe_proposal" => _}, project_id: project_id} <- Pending.get(uuid),
         project = Repo.get(Projects.Project, project_id),
         false <- project != nil and project.domain in domains do
      {403, %{error: "This note is outside the allowed domains."}}
    else
      _served_or_other -> nil
    end
  end

  def refusal(_id, _domains), do: nil

  @doc "Approve or Skip, with the reason in words when nothing changed."
  @spec decide(Row.t(), String.t(), term()) :: {:ok, term()} | {:error, term()}
  def decide(%Row{data: %{item: item}}, "approve", actor) do
    with {:error, reason} when reason in [:stale_evidence, :already_recorded] <-
           Attention.approve_proposal(item.id, :personal, actor: actor),
         do: {:error, {:refused, Home.message(reason)}}
  end

  def decide(%Row{data: %{item: item}}, "settle", actor),
    do: Attention.skip(item.id, actor: actor)
end
