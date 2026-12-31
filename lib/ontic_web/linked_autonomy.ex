defmodule OnticWeb.LinkedAutonomy do
  @moduledoc """
  The autonomy settings of a project on a linked machine
  (ontic.web.project.req.linked_autonomy).

  `OnticWeb.Peer.ProjectController` answers with `answer/2` and `run/3`, for a project of a
  domain the link serves. `read/2` and `save/4` ask it from the other side.

  Only a link that manages the machine changes them (`OnticWeb.Peer.Scope.manages?/1`).
  Over a link for one domain nothing tells of the other one: whether the project may cross to it
  or is shared with its machines is left out.
  """
  alias Ontic.{Autonomy, Projects}
  alias OnticWeb.{LinkedAsk, LinkedProjects}

  @part "autonomy"
  @what "autonomy settings"
  @of_other ~w(cross_domain linked_messages)

  @type found :: %{settings: map(), writes?: boolean(), stale?: boolean()}

  ## The machine that answers

  @doc "The settings of project `slug` here. One the link may not see is `:none`."
  @spec answer(String.t(), LinkedProjects.domains(), boolean()) :: {:ok, map()} | :none
  def answer(slug, domains, manages?) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains),
         do: {:ok, to_json(project, domains, manages?)}
  end

  defp to_json(project, domains, manages?),
    do: %{"settings" => seen(project, domains), "writes" => manages?}

  defp seen(project, domains) do
    settings = Autonomy.effective(project, nil)
    if length(Enum.uniq(domains)) == 2, do: settings, else: Map.drop(settings, @of_other)
  end

  @doc """
  Saves the `changes` of the owner, each with what it was. When one of them is something else by
  now nothing is saved, and the answer says `stale`.
  """
  @spec run(String.t(), map(), LinkedProjects.domains(), boolean()) ::
          {:ok, map()} | {:error, String.t()} | :none
  def run(slug, %{"changes" => %{} = changes}, domains, manages?) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains),
         true <- manages? || {:error, "This link may only look at them."},
         seen = seen(project, domains),
         {:ok, changes} <- read_changes(changes, seen) do
      if Enum.all?(changes, fn {key, {was, now}} -> seen[key] in [was, now] end),
        do: save_here(project, changes, domains),
        else: {:ok, project |> to_json(domains, true) |> Map.put("stale", true)}
    end
  end

  def run(_slug, _params, _domains, _manages?),
    do: {:error, "This machine does not know that action."}

  defp read_changes(changes, seen) do
    read =
      for {key, %{"was" => was, "now" => now}} <- changes, seen[key] != nil, do: {key, {was, now}}

    if read != [] and length(read) == map_size(changes),
      do: {:ok, read},
      else: {:error, "This machine does not know all of these settings."}
  end

  defp save_here(project, changes, domains) do
    now = Map.new(changes, fn {key, {_was, now}} -> {key, now} end)

    case Projects.update_autonomy(
           :owner,
           project,
           project.autonomy |> Autonomy.normalize() |> Map.merge(now)
         ) do
      {:ok, saved} -> {:ok, to_json(saved, domains, true)}
      {:error, why} when is_binary(why) -> {:error, why}
      _failed -> {:error, "Could not save autonomy settings."}
    end
  end

  ## The machine that asks

  @doc "The settings of project `slug` of the machine `name`, or why they are not shown."
  @spec read(String.t(), String.t()) ::
          {:ok, found()} | {:gone, String.t()} | {:error, String.t()}
  def read(name, slug) do
    with {:ok, json} <- LinkedProjects.ask(name, slug, @part, @what), do: {:ok, found(json)}
  end

  @doc "Sends what the owner changed, once. `settings` are those the owner saw."
  @spec save(String.t(), String.t(), map(), map()) :: {:ok, found()} | {:error, String.t()}
  def save(name, slug, settings, now) do
    changes = for {key, value} <- now, into: %{}, do: {key, %{was: settings[key], now: value}}

    case LinkedAsk.post(name, LinkedProjects.path(slug, @part), %{changes: changes}) do
      {:ok, %{"settings" => %{}} = json} -> {:ok, found(json)}
      {:ok, _unreadable} -> {:error, LinkedAsk.undone(name, :late)}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  defp found(json) do
    %{
      settings: Autonomy.normalize(json["settings"]),
      writes?: json["writes"] == true,
      stale?: json["stale"] == true
    }
  end
end
