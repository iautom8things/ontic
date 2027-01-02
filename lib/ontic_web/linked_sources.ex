defmodule OnticWeb.LinkedSources do
  @moduledoc """
  The sources of a project on a linked machine, and the file of one
  (ontic.web.project.req.linked_sources). `OnticWeb.Peer.ProjectController` answers with `answer/3` and
  `file/3`, in the domains the link serves. `read/3` and `fetch/4` ask it from the other side.

  A link for one domain gets no source of a project of the other domain, and no file in a folder it
  may not read. A file goes over only from the folders and the uploads of its source's own project,
  or from the vault when the link serves both domains, and never when it can hold secrets
  (`Ontic.Tools.Thread.secret?/1`). It goes over as it is, and this machine makes the page of it, as
  it does for its own (`Ontic.Files.page/1`).
  """
  alias Ontic.{Files, Paths, Projects, Repo}
  alias Ontic.Fleet.Remote
  alias Ontic.Ontology.Source
  alias Ontic.Projects.Project
  alias Ontic.Tools.Thread
  alias OnticWeb.LinkedProjects
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ProjectLive.Facts

  @what "sources"
  @kinds Ecto.Enum.values(Source, :kind)

  @type row :: %{
          source: %{id: String.t(), kind: atom(), gone_at: true | nil},
          label: String.t(),
          count: non_neg_integer(),
          open: {:file | :archive | :link, String.t()} | nil
        }

  ## The machine that answers

  @doc "One page of the sources of project `slug` here, after the cursor `after`."
  @spec answer(String.t(), map(), LinkedProjects.domains()) :: {:ok, map()} | :none
  def answer(slug, params, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      limit = Facts.sources_limit()
      only = LinkedProjects.only(domains)
      page = Facts.sources_page(project, cursor(params["after"]), limit, only)

      {:ok,
       %{
         "rows" => for(row <- page, do: row_json(row, only)),
         "total" => with([%{total: total} | _] <- page, do: total, else: (_ -> 0)),
         "next" => if(length(page) == limit, do: next(List.last(page).source))
       }}
    end
  end

  defp row_json(%{source: source, count: count}, only) do
    %{
      "id" => source.id,
      "kind" => source.kind,
      "label" => Facts.dated_label(source),
      "count" => count,
      "gone" => source.gone_at != nil,
      "open" => open(source, only)
    }
  end

  defp open(%Source{kind: :archive_turn, locator: locator}, _only) do
    locator = locator || %{}
    ["archive", locator["first_uuid"] || locator["uuid"] || ""]
  end

  defp open(source, only) do
    case {if(offered?(source, only), do: Files.href(source)), source.url} do
      {"/files/" <> file, _url} -> ["file", source.id, called(source), offset(file)]
      {nil, "https://" <> _ = url} -> ["link", url]
      _none -> nil
    end
  end

  # No Open for what `file/3` would refuse, as far as the path tells without a look at the disk.
  defp offered?(%Source{kind: :artifact, locator: %{"path" => path}}, only)
       when is_binary(path) do
    not Thread.secret_name?(path) and
      (only == nil or not Files.allowed?(path, [Paths.vault_dir()]))
  end

  defp offered?(%Source{kind: :upload, title: title}, _only) when is_binary(title),
    do: not Thread.secret_name?(title)

  defp offered?(_source, _only), do: true

  # The name alone, never the folder.
  defp called(%Source{kind: :upload, title: title}) when is_binary(title),
    do: Path.basename(title)

  defp called(%Source{locator: %{"path" => path}}) when is_binary(path), do: Path.basename(path)
  defp called(_source), do: "file"

  defp offset(file) do
    with [_id, offset] <- String.split(file, "#o-"),
         do: String.to_integer(offset),
         else: (_ -> nil)
  end

  defp next(source),
    do: Enum.join([DateTime.to_iso8601(source.inserted_at), source.kind, source.locator_key], "|")

  defp cursor(value) when is_binary(value) do
    with [at, kind, key] <- String.split(value, "|", parts: 3),
         {:ok, at, 0} <- DateTime.from_iso8601(at),
         kind when kind != nil <- Enum.find(@kinds, &(to_string(&1) == kind)) do
      {at, kind, key}
    else
      _other -> nil
    end
  end

  defp cursor(_first), do: nil

  @doc "The file of the source `id` that project `slug` here lists, with its name."
  @spec file(String.t(), String.t(), LinkedProjects.domains()) ::
          {:ok, Files.file()} | {:error, String.t()} | :none
  def file(slug, id, domains) do
    only = LinkedProjects.only(domains)

    with {:ok, _project} <- LinkedProjects.shared(slug, domains),
         {:ok, id} <- Ecto.UUID.cast(id),
         %Source{} = source <- Repo.get(Source, id),
         from = source.project_id && Projects.get(source.project_id, as: :owner),
         true <- only == nil or (from != nil and match?({:ok, _}, seen(from, only))),
         true <- not match?({:opened, _}, only) or Facts.seen_source_ids([id], only) == [id],
         {:ok, file} <- Files.resolve(id),
         true <- Files.allowed?(file.path, roots(from, only)),
         false <- secret?(source, file),
         true <- Enum.all?(folders(from, file.path), &Scope.folder?(only, &1)) do
      {:ok, file}
    else
      {:error, {_why, words}} -> {:error, words}
      _hidden_or_gone -> :none
    end
  end

  # The file of an opened project's source can also be of a project of the link's own domain.
  defp seen(project, {:opened, only} = reach) do
    with :none <- LinkedProjects.shared(project.slug, [only]),
         do: LinkedProjects.shared(project.slug, reach)
  end

  defp seen(project, only), do: LinkedProjects.shared(project.slug, [only])

  # Where a file may lie for a link, which is less than what /files serves here (`Files.roots/1`).
  defp roots(project, only) do
    uploads = project && Paths.uploads_dir(Project.folder(project))
    vault = if only == nil, do: Paths.vault_dir()

    for root <- [uploads, vault | Files.repos(project)],
        is_binary(root),
        {:ok, real} <- [Files.realpath(root)],
        do: real
  end

  # By the real path, by the path as it is written down, and by the name an upload had.
  defp secret?(source, file) do
    given = if source.kind == :artifact, do: source.locator["path"], else: file.path
    Thread.secret?(file.path) or Thread.secret?(given) or Thread.secret_name?(file.name)
  end

  # The project's own folders that the file lies in. An upload lies in none.
  defp folders(project, path) do
    for root <- Files.repos(project),
        {:ok, real} <- [Files.realpath(root)],
        Files.allowed?(path, [real]),
        do: real
  end

  ## The machine that asks

  @doc "One page of the sources of project `slug` of the machine `name`, after `next`."
  @spec read(String.t(), String.t(), String.t() | nil) ::
          {:ok, %{rows: [row()], total: non_neg_integer(), next: String.t() | nil}}
          | {:gone, String.t()}
          | {:error, String.t()}
  def read(name, slug, next) do
    params = if next, do: [after: next], else: []

    with {:ok, json} <- LinkedProjects.ask(name, slug, "sources", @what, params) do
      rows =
        for %{"id" => "" <> _ = id, "label" => "" <> _ = label} = row <- List.wrap(json["rows"]),
            {:ok, id} <- [Ecto.UUID.cast(id)] do
          %{
            source: %{id: id, kind: kind(row["kind"]), gone_at: if(row["gone"] == true, do: true)},
            label: label,
            count: if(is_integer(row["count"]), do: row["count"], else: 0),
            open: href(row["open"], name, slug)
          }
        end

      {:ok,
       %{
         rows: rows,
         total: if(is_integer(json["total"]), do: json["total"], else: length(rows)),
         next: if(is_binary(json["next"]), do: json["next"])
       }}
    end
  end

  # A kind that only a newer Ontic has reads as one added by hand.
  defp kind(name), do: Enum.find(@kinds, :manual, &(to_string(&1) == name))

  defp href(["file", "" <> _ = id, "" <> _ = called, offset], name, slug) do
    at = if is_integer(offset), do: offset
    query = URI.encode_query([name: called] ++ if(at, do: [at: at], else: []))
    segment = URI.encode(id, &URI.char_unreserved?/1)
    {:file, "#{page(name, slug)}/files/#{segment}?#{query}#{at && "#o-#{at}"}"}
  end

  defp href(["archive", uuid], name, slug) when is_binary(uuid),
    do: {:archive, page(name, slug) <> "/archive" <> if(uuid == "", do: "", else: "#r-" <> uuid)}

  defp href(["link", "https://" <> _ = url], _name, _slug), do: {:link, url}
  defp href(_none, _name, _slug), do: nil

  defp page(name, slug), do: Remote.project_path(name, slug)

  @doc """
  Reads the file of the source `id` there into `path`. One that `Ontic.Files` would not read
  whole is `{:error, :too_large}`, since `path` is on a disk that may be small.
  """
  @spec fetch(String.t(), String.t(), String.t(), Path.t()) :: :ok | {:error, term()}
  def fetch(name, slug, id, path) do
    url = LinkedProjects.path(slug, "sources") <> "/" <> URI.encode(id, &URI.char_unreserved?/1)
    Remote.get_source_file(name, url, path, Files.page_bytes())
  end
end
