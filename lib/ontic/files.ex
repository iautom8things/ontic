defmodule Ontic.Files do
  @moduledoc """
  What /files/:source_id serves (ontic.web.project.req.files_allowlist): the
  stored file of an upload source, or the path of an artifact source, read
  where it lives. A file is served only when its real path, with every
  symlink and '..' resolved, lies inside the uploads directory, the vault or
  one of the source's project's repos (its working folder and the paths of
  its repo nodes). Anything else, Ontic's config dir included, is not found.
  Nothing here writes a file, a source or a row (ontic.decision.pointers_not_copies).

  Text goes out escaped inside a small HTML page, so it never runs as
  markup, with an anchor `o-<offset>` at the byte offset a citation names;
  HTML goes out as HTML. The controller adds `Content-Security-Policy:
  sandbox` to every response (ontic.web.project.req.files_sandbox).

  The vault sits where macOS can hold a read, so every look at a path here
  goes through `Ontic.Ops.Disk`. A look that fails for any reason but a
  missing file or folder makes `resolve/1` or `page/1` answer
  `{:error, {why, message}}`, so a file macOS holds or refuses never
  reads as missing. /files shows the message with a 403 when the read was
  refused and a 503 otherwise (ontic.platform.stalled_read_shown,
  ontic.platform.refused_read_shown).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Paths, Projects, Repo, Uploads}
  alias Ontic.Ontology.{Node, Source}
  alias Ontic.Ops.Disk
  alias Ontic.Projects.Project

  @page_bytes 16_000_000

  @type file :: %{path: Path.t(), name: String.t(), offset: non_neg_integer() | nil}
  @type unreadable :: {Disk.error(), String.t()}

  @doc """
  The file a source points at, when the allowlist lets it out: `{:ok,
  file}`, `:error` when it is not there or not allowed, or `{:error,
  {why, message}}` when a look at its path failed for any other reason.
  """
  @spec resolve(String.t()) :: {:ok, file()} | {:error, unreadable()} | :error
  def resolve(source_id) do
    with {:ok, id} <- Ecto.UUID.cast(source_id),
         %Source{} = source <- Repo.get(Source, id),
         path when is_binary(path) <- path(source) do
      locate(source, path)
    else
      _ -> :error
    end
  end

  defp locate(source, path) do
    with {:ok, real} <- realpath(path),
         {:ok, %File.Stat{type: :regular}} <- Disk.stat(real),
         true <-
           allowed?(
             real,
             roots(source.project_id && Projects.get(source.project_id, as: :owner))
           ) do
      {:ok, %{path: real, name: name(source, real), offset: offset(source)}}
    else
      {:error, :enoent} -> :error
      {:error, why} -> unreadable(why, name(source, path))
      _ -> :error
    end
  end

  defp unreadable(why, name),
    do: {:error, {why, "Could not read #{name}: #{Disk.format_error(why)}."}}

  @doc "The Open link for a source /files serves, with its offset anchor, or nil."
  @spec href(Source.t()) :: String.t() | nil
  # The file lies on a linked machine (Ontic.Ontology.Sync).
  def href(%Source{kind: :upload, locator: %{"machine" => _name}}), do: nil

  def href(%Source{kind: kind, id: id} = source) when kind in [:upload, :artifact] do
    case offset(source) do
      nil -> "/files/#{id}"
      offset -> "/files/#{id}#o-#{offset}"
    end
  end

  def href(_source), do: nil

  @doc "The real roots a project's files may lie in, each resolved."
  @spec roots(Project.t() | nil) :: [Path.t()]
  def roots(project) do
    paths = Paths.roots()

    for root <- [paths.uploads, paths.vault | repos(project)],
        is_binary(root),
        {:ok, real} <- [realpath(root)],
        uniq: true,
        do: real
  end

  @doc "The folders of a project alone: its working folder and its repos, as they are written down."
  @spec repos(Project.t() | nil) :: [Path.t()]
  def repos(nil), do: []

  def repos(%Project{id: id, workdir: workdir}) do
    node_paths =
      Repo.all(
        from n in Node,
          where: n.project_id == ^id and n.kind_key == "repo" and is_nil(n.retired_at),
          select: fragment("?->>'path'", n.props)
      )

    Enum.filter([workdir | node_paths], &(is_binary(&1) and Path.type(&1) == :absolute))
  end

  @doc "Whether `real` lies strictly inside one of `roots`."
  @spec allowed?(Path.t(), [Path.t()]) :: boolean()
  def allowed?(real, roots),
    do: Enum.any?(roots, &String.starts_with?(real, String.trim_trailing(&1, "/") <> "/"))

  @doc """
  The real path of `path`: absolute, with '..' collapsed and every symlink
  along it resolved, or `{:error, reason}` when a part does not exist or
  the links loop, or `{:error, {:stalled, ms}}` when a read of a part
  stalled.
  """
  @spec realpath(Path.t()) :: {:ok, Path.t()} | {:error, Disk.error()}
  def realpath(path), do: walk(Path.split(Path.expand(path)), [], 0)

  defp walk(_parts, _done, links) when links > 40, do: {:error, :eloop}
  defp walk([], done, _links), do: {:ok, done |> Enum.reverse() |> Path.join()}

  defp walk([part | rest], done, links) do
    here = Path.join(Enum.reverse([part | done]))

    case Disk.read_link(here) do
      {:ok, target} ->
        base = if done == [], do: "/", else: done |> Enum.reverse() |> Path.join()
        walk(Path.split(Path.expand(target, base)) ++ rest, [], links + 1)

      {:error, :einval} ->
        walk(rest, [part | done], links)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp path(%Source{kind: :upload} = source) do
    case Uploads.for_source(source) do
      nil -> nil
      upload -> upload.path
    end
  end

  defp path(%Source{kind: :artifact, locator: locator}) when is_map(locator) do
    case locator["path"] || locator[:path] do
      path when is_binary(path) -> if Path.type(path) == :absolute, do: path
      _ -> nil
    end
  end

  defp path(_source), do: nil

  defp name(%Source{kind: :upload, title: title}, _real) when is_binary(title), do: title
  defp name(_source, real), do: Path.basename(real)

  defp offset(%Source{locator: locator}) when is_map(locator) do
    case locator["offset"] || locator[:offset] do
      n when is_integer(n) and n >= 0 ->
        n

      n when is_binary(n) ->
        with({n, ""} <- Integer.parse(n), true <- n >= 0, do: n, else: (_ -> nil))

      _ ->
        nil
    end
  end

  defp offset(_source), do: nil

  @doc "The most bytes of a file that are read whole."
  @spec page_bytes() :: pos_integer()
  def page_bytes, do: @page_bytes

  @doc """
  The response for a file: `{:ok, {content_type, body, disposition}}`, or
  `{:error, {why, message}}` when the read fails or stalls. HTML as HTML;
  other text escaped in a page with the offset anchor; anything else as an
  attachment. A file over 16 MB is never read whole: its body is
  `{:file, path}`, an attachment to send from disk.
  """
  @spec page(file()) ::
          {:ok, {String.t(), iodata() | {:file, Path.t()}, :inline | :attachment}}
          | {:error, unreadable()}
  def page(%{path: path, name: name} = file) do
    case Disk.read_bounded(path, @page_bytes) do
      {:ok, content} -> {:ok, response(file, content)}
      {:error, :too_large} -> {:ok, {"application/octet-stream", {:file, path}, :attachment}}
      {:error, why} -> unreadable(why, name)
    end
  end

  defp response(%{path: path, name: name, offset: offset}, content) do
    cond do
      String.downcase(Path.extname(path)) in [".html", ".htm"] ->
        {"text/html", content, :inline}

      text?(content) ->
        {"text/html", text_page(name, content, offset), :inline}

      true ->
        {"application/octet-stream", content, :attachment}
    end
  end

  defp text?(content), do: String.valid?(content) and not String.contains?(content, <<0>>)

  defp text_page(name, content, offset) do
    {before, rest} = split_at(content, offset)

    [
      ~s(<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>),
      escape(name),
      ~s(</title></head><body><pre style="white-space: pre-wrap; overflow-wrap: anywhere">),
      escape(before),
      if(offset, do: ~s(<mark id="o-#{offset}"></mark>), else: []),
      escape(rest),
      "</pre></body></html>"
    ]
  end

  # Splits at the byte offset, moved back to a character boundary.
  defp split_at(content, nil), do: {content, ""}
  defp split_at(content, offset) when offset >= byte_size(content), do: {content, ""}

  defp split_at(content, offset) do
    before = binary_part(content, 0, offset)

    if String.valid?(before),
      do: {before, binary_part(content, offset, byte_size(content) - offset)},
      else: split_at(content, offset - 1)
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
