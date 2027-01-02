defmodule OnticWeb.LinkedProjectEdit do
  @moduledoc """
  Edit, Archive and Restore for a project on a linked machine
  (ontic.web.project.req.linked_edit).

  `OnticWeb.Peer.ProjectController` answers with `answer/2` and `run/3`, in the domains the link
  serves. `read/2`, `save/4` and `archive/3` ask it from the other side.

  A save carries the changed fields alone, each with what it was. One that changed there meanwhile
  is `stale`, and then nothing is saved.
  """
  alias Ontic.Fleet.{Protocol, Reach, Store}
  alias Ontic.{Handover, Projects}
  alias Ontic.Projects.{Project, VaultFolder}
  alias Ontic.Repos.{Browser, Catalog}
  alias OnticWeb.{LinkedAsk, LinkedProjects}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ProjectLive.Form

  @fields ~w(name slug description kind domain lead_agent_id parent_id workdir handover_from)a
  @labels %{
    name: "Name",
    slug: "Short name",
    description: "Description",
    kind: "Kind",
    domain: "Domain",
    lead_agent_id: "PM",
    parent_id: "Part of",
    workdir: "Working folder",
    handover_from: "Takes over from"
  }
  # The same for every folder, so it tells nothing of the other domain.
  @not_over_link "This folder cannot be used over this link. Pick another one, or set it on the machine itself."

  @type options :: [{String.t(), String.t()}]
  @type found :: %{
          project: Project.t(),
          leads: options(),
          parents: options(),
          domains: [String.t()],
          stale: [String.t()]
        }

  ## The machine that answers

  @doc "The form of project `slug` here. One the link may not see is `:none`."
  @spec answer(String.t(), LinkedProjects.domains()) :: {:ok, map()} | :none
  def answer(slug, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains),
         do: {:ok, project |> seen(domains) |> to_json(project)}
  end

  # What the form shows over this link. A PM, a parent or a folder of the other domain reads as
  # none, and stays as it is until the owner picks another.
  defp seen(project, domains) do
    only = only(domains)

    leads =
      for a <- Form.leads(project),
          only == nil or Scope.agent_domain(a) == only,
          do: {a.name, a.id}

    parents = for p <- Form.parents(project), p.domain in domains, do: {p.name, p.id}
    values = Form.values(project)

    hidden =
      for {field, true} <- [
            lead_agent_id: only != nil and not offers?(leads, values.lead_agent_id),
            parent_id: only != nil and not offers?(parents, values.parent_id),
            workdir: values.workdir != "" and not Scope.folder?(only, values.workdir)
          ],
          into: %{},
          do: {field, ""}

    %{
      values: values |> Map.take(@fields) |> Map.merge(hidden),
      leads: leads,
      parents: parents,
      domains: Enum.map(domains, &to_string/1),
      only: only
    }
  end

  defp only(domains), do: with([_one, _other] <- Enum.uniq(domains), do: nil, else: ([d] -> d))
  defp offers?(options, id), do: id == "" or List.keymember?(options, id, 1)

  defp to_json(seen, project) do
    %{
      "project" => Map.new(seen.values, fn {field, value} -> {to_string(field), value} end),
      "leads" => pairs(seen.leads),
      "parents" => pairs(seen.parents),
      "domains" => seen.domains,
      "archived" => project.archived_at != nil
    }
  end

  defp pairs(options), do: for({name, id} <- options, do: %{"name" => name, "id" => id})

  @doc """
  Saves the owner's edit from another machine, or archives or restores project `slug`. Answers its
  form as it is then, with the `stale` fields when nothing was saved for them.
  """
  @spec run(String.t(), map(), LinkedProjects.domains()) ::
          {:ok, map()} | {:error, String.t()} | :none
  def run(slug, %{"archive" => archive?}, domains) when is_boolean(archive?) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      act = if archive?, do: &Projects.archive/2, else: &Projects.unarchive/2

      case act.(:owner, project) do
        {:ok, project} -> answer(project.slug, domains)
        {:error, _why} -> {:error, "That did not work. Try again."}
      end
    end
  end

  def run(slug, %{"changes" => %{} = changes}, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains),
         {:ok, changes} <- read_changes(changes) do
      seen = seen(project, domains)

      case for {field, %{was: was, now: now}} <- changes,
               seen.values[field] not in [was, now],
               do: @labels[field] do
        [] -> save_here(project, changes, seen, domains)
        stale -> {:ok, seen |> to_json(project) |> Map.put("stale", Enum.sort(stale))}
      end
    end
  end

  def run(_slug, _params, _domains), do: {:error, "This machine does not know that action."}

  defp read_changes(changes) do
    read =
      for {name, %{"was" => was, "now" => now}} when is_binary(was) and is_binary(now) <- changes,
          field = Enum.find(@fields, &(to_string(&1) == name)),
          into: %{},
          do: {field, %{was: was, now: now}}

    if map_size(read) == map_size(changes),
      do: {:ok, read},
      else: {:error, "This machine does not know all of these fields."}
  end

  defp save_here(project, changes, seen, domains) do
    changeset =
      Form.changeset(project, Map.new(changes, fn {f, %{now: now}} -> {to_string(f), now} end))

    with nil <- refusal(changes, seen) || folder_refusal(changeset, seen.only),
         {:ok, saved} <- update(project, Form.changes(project, changeset), changeset),
         {:ok, _items} <- Handover.open_items(:owner, saved) do
      answer(saved.slug, domains)
    else
      why when is_binary(why) -> {:error, why}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, sentence(changeset, seen.only)}
      {:error, {:domain_rule, why}} -> {:error, why}
      _failed -> {:error, "That did not work. Try again."}
    end
  end

  defp update(_project, _changes, %{valid?: false} = changeset), do: {:error, changeset}
  defp update(project, changes, _changeset) when changes == %{}, do: {:ok, project}
  defp update(project, changes, _changeset), do: Projects.update(:owner, project, changes)

  defp refusal(changes, seen) do
    now = Map.new(changes, fn {field, %{now: now}} -> {field, now} end)

    cond do
      not offers?(seen.leads, now[:lead_agent_id] || "") ->
        "That PM is not there any more. Pick another one."

      not offers?(seen.parents, now[:parent_id] || "") ->
        "That parent project is not there any more. Pick another one."

      (now[:domain] || hd(seen.domains)) not in seen.domains ->
        "Your machine's link does not serve that domain."

      seen.only != nil and now[:workdir] not in [nil, ""] and not its_own?(now.workdir, seen.only) ->
        @not_over_link

      true ->
        nil
    end
  end

  # Whether a link for `only` one domain may have a project work in `folder`: one that is known to
  # be of that domain, by a repo, a project or what the folder picker says of it, and has nothing of
  # the other domain inside. This looks once, at the save. What comes to lie at the path of a folder
  # that is not there yet, such as a link to another one, is not looked at again.
  defp its_own?(folder, only) do
    Scope.folder?(only, folder) and not VaultFolder.near?(folder) and
      not Browser.mixed?(folder, only) and
      (match?(%{domain: ^only}, Catalog.by_path(folder)) or
         Scope.folder?({:opened, only}, folder) or
         Browser.of?(Path.expand(folder), only))
  end

  # The words for this machine's own form name the repo in the folder.
  defp folder_refusal(changeset, only) do
    with "" <> _ = why <- Form.workdir_refusal(changeset),
         do: if(only, do: @not_over_link, else: why)
  end

  defp sentence(%{errors: [{:slug, {_text, opts}} | _more]}, only) when is_list(opts) do
    cond do
      opts[:constraint] != :unique -> "Short name: lowercase letters, digits and dashes."
      only -> "That short name cannot be used. Pick another one."
      true -> "Another project has this short name."
    end
  end

  defp sentence(%{errors: [{field, {text, opts}} | _more]}, _only) do
    text =
      Enum.reduce(opts, text, fn
        {key, value}, text when is_integer(value) or is_binary(value) ->
          String.replace(text, "%{#{key}}", to_string(value))

        _other, text ->
          text
      end)

    "#{@labels[field] || "Project"}: #{text}"
  end

  ## The machine that asks

  @doc "The form of project `slug` of the machine `name`, or why it cannot be edited."
  @spec read(String.t(), String.t()) :: {:ok, found()} | {:error, String.t()}
  def read(name, slug), do: ask(name, slug, &LinkedAsk.get(name, &1))

  @doc "Sends what `changeset` changes in `project`, once. With `stale` fields nothing was saved."
  @spec save(String.t(), String.t(), Project.t(), Ecto.Changeset.t()) ::
          {:ok, found()} | {:error, String.t()}
  def save(name, slug, project, changeset) do
    was = Form.values(project)

    changes =
      for {field, _attr} <- Form.changes(project, changeset),
          now = Ecto.Changeset.get_field(changeset, field) || "",
          into: %{},
          do: {field, %{was: was[field], now: now}}

    ask(name, slug, &LinkedAsk.post(name, &1, %{changes: changes}))
  end

  @doc "Archives or restores project `slug` of the machine `name`."
  @spec archive(String.t(), String.t(), boolean()) :: {:ok, found()} | {:error, String.t()}
  def archive(name, slug, archive?),
    do: ask(name, slug, &LinkedAsk.post(name, &1, %{archive: archive?}))

  # Asks once, and answers with the form as it is there then.
  defp ask(name, slug, how) do
    with nil <- older(name),
         {:ok, %{"project" => %{"name" => "" <> _, "slug" => "" <> _}} = json} <-
           how.(LinkedProjects.path(slug, "edit")) do
      {:ok,
       Map.put(found(json), :stale, for("" <> _ = label <- List.wrap(json["stale"]), do: label))}
    else
      {:error, :late} -> {:error, late(name)}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
      {:ok, _unreadable} -> {:error, late(name)}
      older -> {:error, older}
    end
  end

  defp late(name), do: "#{name} did not answer. Look at the project before you try again."

  defp older(name) do
    with %{status: :online} = peer <- Store.get(name),
         false <- Protocol.takes_acts?(peer) do
      Reach.no_acts(
        name,
        "#{name} runs an older Ontic, so its projects cannot be changed from here. Update it there."
      )
    else
      _new_or_away -> nil
    end
  end

  defp found(%{"project" => values} = json) do
    values = Map.new(@fields, &{&1, text(values[to_string(&1)])})

    project =
      struct!(Project, %{
        values
        | kind: Enum.find(~w(unit initiative program)a, :unit, &(to_string(&1) == values.kind)),
          domain: Enum.find(~w(work personal)a, &(to_string(&1) == values.domain))
      })

    %{
      project: project,
      leads: options(json["leads"]),
      parents: options(json["parents"]),
      domains: for(d <- ~w(work personal), d in List.wrap(json["domains"]), do: d)
    }
  end

  defp options(json),
    do: for(%{"name" => "" <> _ = name, "id" => "" <> _ = id} <- List.wrap(json), do: {name, id})

  defp text(value), do: if(is_binary(value), do: value, else: "")
end
