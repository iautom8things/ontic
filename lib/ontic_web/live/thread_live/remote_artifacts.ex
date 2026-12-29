defmodule OnticWeb.ThreadLive.RemoteArtifacts do
  @moduledoc """
  The Artifacts of a thread on another of the owner's machines, both ends of them
  (ontic.web.threads.req.linked_artifacts).

  The machine that runs the thread answers its rows (`list_json/2`, `older_json/2`), what
  one of them previews as (`preview_json/3`) and an image's bytes (`image/3`), always for a
  row of that thread in the domains the asking machine may see. It reads the files and
  checks each part itself, so no path is ever taken from the other side.

  The machine the owner looks from turns the answers into the rows and previews
  `OnticWeb.ArtifactsDrawer` draws for a thread of its own.

  /artifacts sends its rows and previews in the same words (`OnticWeb.LinkedArtifacts`).
  """

  alias Ontic.Artifacts
  alias Ontic.Fleet.Remote, as: Fleet
  alias OnticWeb.{PartComponents, WidgetController}
  alias OnticWeb.ThreadLive.{Remote, Thread}

  @type of :: %{instance: String.t(), slug: String.t()}

  @texts [:provider, :content_type, :url, :path, :summary]
  @unreadable "Ontic could not read what it sent."

  ## The machine that runs the thread

  @doc "The rows of `thread` in `domains`."
  @spec list_json(Thread.t(), [atom()]) :: map()
  def list_json(thread, domains),
    do: %{"rows" => thread |> rows(domains) |> Enum.map(&thread_row_json(&1, thread))}

  @doc "The widgets older sessions of `thread` showed, which take a few seconds to find."
  @spec older_json(Thread.t(), [atom()]) :: map()
  def older_json(thread, domains),
    do: %{"rows" => thread |> older(domains) |> Enum.map(&thread_row_json(&1, thread))}

  @doc "What the row `key` of `thread` shows, the words when it cannot, or nil when it has no such row."
  @spec preview_json(Thread.t(), String.t(), [atom()]) ::
          {:ok, map()} | {:error, String.t()} | nil
  def preview_json(thread, key, domains) do
    with %{} = row <- row(thread, key, domains), do: preview_json(row)
  end

  @doc "What `row`, one of this machine's, shows, or the words when it cannot."
  @spec preview_json(Artifacts.row()) :: {:ok, map()} | {:error, String.t()}
  def preview_json(row) do
    with {:ok, preview} <- Artifacts.preview(row, &Thread.stored_call/2), do: shown(preview)
  end

  @doc "The image the row `key` of `thread` is, checked again as it is read."
  @spec image(Thread.t(), String.t(), [atom()]) :: {:ok, map()} | {:error, :not_found}
  def image(thread, key, domains) do
    with "n-" <> id <- key,
         %{} <- row(thread, key, domains) do
      Artifacts.read_image(id)
    else
      _none -> {:error, :not_found}
    end
  end

  defp rows(thread, domains),
    do: {:thread, thread.key} |> Artifacts.list() |> seen(thread, domains)

  defp older(thread, domains) do
    scope = {:thread, thread.key}
    scope |> Artifacts.past_parts(Artifacts.list(scope)) |> seen(thread, domains)
  end

  # What a thread made is its project's, and only without one its login's. What it made in a
  # project of the other domain, before it moved to this one, stays here.
  defp seen(rows, %{project: %{id: id, domain: domain}}, domains) do
    crosses? = &(&1.domain in domains or &1[:project_id] in [nil, id])

    if domain in domains,
      do: Enum.filter(rows, fn row -> Enum.all?([row | row[:versions] || []], crosses?) end),
      else: []
  end

  defp seen(rows, _thread, domains), do: Enum.filter(rows, &(&1.domain in domains))

  defp row(thread, "p-" <> _ = key, domains),
    do: thread |> older(domains) |> Enum.find(&(&1.key == key))

  defp row(thread, key, domains), do: thread |> rows(domains) |> Artifacts.find(key)

  defp thread_row_json(row, thread),
    do: row_json(row, thread.slug, thread.project && thread.project.id)

  @doc "A row as it crosses. `slug` and `project_id` are those of the thread it was made in."
  @spec row_json(Artifacts.row(), String.t() | nil, String.t() | nil) :: map()
  def row_json(row, slug, project_id) do
    row
    |> Map.take([:key, :name, :at | @texts])
    |> Map.merge(%{
      updated: Artifacts.updated?(row),
      domain: WidgetController.domain(slug, project_id, row.domain)
    })
    |> Map.merge(versions_json(row, slug, project_id))
  end

  defp versions_json(%{versions: versions}, slug, project_id) do
    rows =
      for version <- versions, do: version |> Map.delete(:versions) |> row_json(slug, project_id)

    %{versions: rows}
  end

  defp versions_json(_row, _slug, _project_id), do: %{}

  defp shown(%{kind: :part, entry: entry}) do
    case PartComponents.validate(entry) do
      {:ok, part} ->
        then = entry.ref.source
        changed? = then != nil and part.source != nil and then.sha256 != part.source.sha256
        {:ok, part |> part_json() |> Map.put("changed", changed?)}

      {:error, error} ->
        {:error, error.message}
    end
  end

  defp shown(%{kind: :image, width: width, height: height, src: src}) do
    %URI{query: query} = URI.parse(src)
    {:ok, %{"kind" => "image", "width" => width, "height" => height, "version" => query}}
  end

  defp shown(%{kind: kind, source: source} = preview),
    do: {:ok, %{"kind" => kind, "source" => source, "local" => preview[:local?] == true}}

  defp shown(_nothing), do: {:ok, %{"kind" => "none"}}

  defp part_json(%{kind: :html} = part) do
    part
    |> Map.take([:title, :html, :inherit_theme, :height, :viewport])
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.put("kind", "widget")
  end

  defp part_json(%{kind: :chart} = part) do
    %{
      "kind" => "chart",
      "mark" => part.mark,
      "title" => part.title,
      "encoding" => part.encoding,
      "points" => for(p <- part.points, do: [p.x, p.y, p.series])
    }
  end

  ## The machine the owner looks from

  @doc "The rows of the thread `of` names, or why there are none."
  @spec list(of()) :: [Artifacts.row()] | {:error, String.t()}
  def list(of), do: read_rows(of, [])

  @doc "The rows `list/1` leaves out because they take longer to find."
  @spec older(of()) :: [Artifacts.row()]
  def older(of) do
    with {:error, _words} <- read_rows(of, older: 1), do: []
  end

  defp read_rows(of, params) do
    case Fleet.read_thread(of.instance, of.slug, ["artifacts"], params) do
      {:ok, %{"rows" => rows}} when is_list(rows) ->
        owner = of.instance <> "/" <> of.slug
        for json <- rows, row = row(json), do: each_version(row, &%{&1 | session_id: owner})

      {:ok, _other} ->
        {:error, @unreadable}

      {:error, reason} ->
        {:error, Remote.act_words(reason, of.instance)}
    end
  end

  @doc "`row` and each of its versions, changed by `change`."
  @spec each_version(Artifacts.row(), (Artifacts.row() -> Artifacts.row())) :: Artifacts.row()
  def each_version(%{versions: versions} = row, change),
    do: %{change.(row) | versions: Enum.map(versions, change)}

  def each_version(row, change), do: change.(row)

  @doc "The row `row_json/3` sent, or nil for one that cannot be read."
  @spec row(term()) :: Artifacts.row() | nil
  def row(%{"key" => "" <> _ = key, "name" => "" <> _ = name, "at" => "" <> _ = at} = json) do
    texts = for field <- @texts, "" <> _ = text <- [json[to_string(field)]], do: {field, text}

    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} ->
        %{provider: "file", content_type: "file"}
        |> Map.merge(Map.new(texts))
        |> web_link()
        |> Map.merge(%{
          key: key,
          name: name,
          at: at,
          updated: json["updated"] == true,
          domain: Enum.find([:work, :personal], &(to_string(&1) == json["domain"])),
          session_id: nil,
          thread: nil
        })
        |> Map.merge(versions(json["versions"]))

      _error ->
        nil
    end
  end

  def row(_unreadable), do: nil

  # An older Ontic sends each version as a row of its own.
  defp versions([_, _ | _] = sent) do
    case for json <- sent, is_map(json), row = row(Map.delete(json, "versions")), do: row do
      [_, _ | _] = versions -> %{versions: versions}
      _unreadable -> %{}
    end
  end

  defp versions(_none), do: %{}

  # A link of any other kind is never drawn as one.
  defp web_link(%{url: url} = row) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: "" <> _}} when scheme in ["http", "https"] -> row
      _other -> Map.delete(row, :url)
    end
  end

  defp web_link(row), do: row

  @doc "What `row` shows, as `Ontic.Artifacts.preview/2` answers it for a row of this machine."
  @spec preview(of(), Artifacts.row()) :: {:ok, map()} | {:error, String.t()}
  def preview(of, row) do
    case Fleet.read_thread(of.instance, of.slug, ["artifacts", row.key]) do
      {:ok, json} -> drawn(json, row, image_path(of, row.key))
      {:error, :not_found} -> {:error, "This is no longer in the thread."}
      {:error, reason} -> {:error, Remote.act_words(reason, of.instance)}
    end
  end

  defp image_path(of, key) do
    path = Enum.map_join([of.instance, "files", "artifacts", of.slug, key], "/", &segment/1)
    "/instances/" <> path
  end

  @doc "The preview `preview_json/1` sent for `row`, whose image this machine serves at `path`."
  @spec drawn(term(), Artifacts.row(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def drawn(%{"kind" => kind, "source" => "" <> _ = source} = json, _row, _path)
      when kind in ["html", "markdown"] do
    kind = if kind == "html", do: :html, else: :markdown
    {:ok, %{kind: kind, source: source, local?: json["local"] == true}}
  end

  def drawn(%{"kind" => "image", "width" => width, "height" => height} = json, _row, path)
      when is_integer(width) and is_integer(height) do
    version = if is_binary(json["version"]), do: "?" <> URI.encode(json["version"]), else: ""
    {:ok, %{kind: :image, src: path <> version, width: width, height: height}}
  end

  def drawn(%{"kind" => "widget", "title" => "" <> _, "html" => "" <> _} = json, row, _path) do
    part(json, row, %{
      kind: :html,
      title: json["title"],
      html: json["html"],
      inherit_theme: json["inherit_theme"] == true,
      height: if(is_integer(json["height"]), do: json["height"]),
      viewport: if(json["viewport"] == "phone", do: "phone", else: "desktop")
    })
  end

  def drawn(%{"kind" => "chart", "mark" => mark, "title" => "" <> _ = title} = json, row, _path)
      when mark in ["bar", "line"] do
    with %{"x" => "" <> _ = x, "y" => "" <> _ = y} = encoding <- json["encoding"],
         [_ | _] = sent <- json["points"],
         [_ | _] = points <- points(sent) do
      part(json, row, %{
        kind: :chart,
        mark: mark,
        title: title,
        encoding: %{x: x, y: y, color: encoding["color"]},
        points: points,
        series: points |> Enum.map(& &1.series) |> Enum.uniq()
      })
    else
      _other -> {:error, @unreadable}
    end
  end

  def drawn(%{"kind" => "none"}, _row, _path), do: {:ok, %{kind: :none}}
  def drawn(_newer, _row, _path), do: {:error, @unreadable}

  defp points(sent) do
    for [x, y, series] <- sent, is_number(y), not is_list(x), not is_map(x) do
      %{x: x, y: y, series: if(is_binary(series) or is_number(series), do: series)}
    end
  end

  # The part's file changed there since the reply when the two sums differ.
  defp part(json, row, part) do
    {then, now} =
      if json["changed"] == true,
        do: {%{path: nil, sha256: "then"}, %{path: nil, sha256: "now"}},
        else: {nil, nil}

    kind = if part.kind == :html, do: "html", else: "chart"

    entry = %{
      ref: %{id: row.key, source: then},
      input: %{"kind" => kind},
      validation: {:ok, Map.put(part, :source, now)}
    }

    {:ok, %{kind: :part, entry: entry}}
  end

  defp segment(text), do: URI.encode(text, &URI.char_unreserved?/1)
end
