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

  /artifacts sends its rows and previews in the same words (`OnticWeb.LinkedArtifacts`), and
  so do the charts, widgets and files that stand among the thread's messages
  (`shown_json/4`, ontic.web.threads.req.linked_shown).
  """

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Activity, Artifacts, Repo, Runtime}
  alias Ontic.Agents.Icon
  alias Ontic.Artifacts.Thumbs
  alias Ontic.Fleet.Contents
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias OnticWeb.{PartComponents, ThreadComponents, WidgetController}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{Remote, Thread}

  @typedoc "The thread, and whether its machine keeps its artifacts to itself."
  @type of :: %{
          required(:instance) => String.t(),
          required(:slug) => String.t(),
          optional(:stays?) => boolean(),
          optional(atom()) => term()
        }

  @typedoc """
  The domains the asking machine may see, or `{:opened, domain}` for a thread of a project that the
  owner opened to a link for `domain`. There an artifact that a closed project made too is left out.
  """
  @type reach :: [atom()] | {:opened, atom()}

  @pass "a widget over the link"
  @texts [:provider, :content_type, :url, :path, :summary, :part_ref]
  @unreadable "Ontic could not read what it sent."
  @gone "This can no longer be shown."

  ## The machine that runs the thread

  @doc "The rows of `thread` that a link which reads by `reach` may see."
  @spec list_json(Thread.t(), reach()) :: map()
  def list_json(thread, reach),
    do: %{"rows" => thread |> rows(reach) |> Enum.map(&thread_row_json(&1, thread))}

  @doc "The widgets older sessions of `thread` showed, which take a few seconds to find."
  @spec older_json(Thread.t(), reach()) :: map()
  def older_json(thread, reach),
    do: %{"rows" => thread |> older(reach) |> Enum.map(&thread_row_json(&1, thread))}

  @doc "What the row `key` of `thread` shows, the words when it cannot, or nil when it has no such row."
  @spec preview_json(Thread.t(), String.t(), reach()) ::
          {:ok, map()} | {:error, String.t()} | nil
  def preview_json(thread, key, reach) do
    with %{} = row <- row(thread, key, reach), do: preview_json(row)
  end

  @doc "What `row`, one of this machine's, shows, or the words when it cannot."
  @spec preview_json(Artifacts.row()) :: {:ok, map()} | {:error, String.t()}
  def preview_json(row) do
    with {:ok, preview} <- Artifacts.preview(row, &Thread.stored_call/2), do: shown(preview)
  end

  @doc "The image the row `key` of `thread` is, checked again as it is read."
  @spec image(Thread.t(), String.t(), reach()) :: {:ok, map()} | {:error, :not_found}
  def image(thread, key, reach) do
    with "n-" <> id <- key,
         %{} <- row(thread, key, reach) do
      Artifacts.read_image(id)
    else
      _none -> {:error, :not_found}
    end
  end

  @doc """
  What the entry `id` of `thread`, a chart, a widget or files, shows: `{:ok, json}`, the words
  when it cannot, or nil when no session of the thread that `domains` may see made that call.
  `session_id` is the one the entry named, and nil looks through them all. In a thread the owner
  `opened?` to a link for the other domain no path goes along and no name of who wrote a file.
  """
  @spec shown_json(Thread.t(), String.t(), String.t() | nil, [atom()], boolean()) ::
          {:ok, map()} | {:error, String.t()} | nil
  def shown_json(thread, id, session_id, domains, opened? \\ false) do
    if opened? do
      case shown_in(thread, id, session_id, domains, [Scope.thread_domain(thread)]) do
        {:ok, json} -> {:ok, opened(json)}
        {:error, _words} -> {:error, @gone}
        nil -> nil
      end
    else
      shown_in(thread, id, session_id, domains, domains)
    end
  end

  defp opened(%{"blocks" => blocks} = json), do: %{json | "blocks" => Enum.map(blocks, &opened/1)}

  defp opened(%{"name" => name} = block) do
    block = %{block | "name" => Path.basename(name)}
    if block["error"], do: %{block | "error" => @gone}, else: Map.delete(block, "writer")
  end

  defp opened(json), do: json

  # `domains` are the link's, and what was shown is of one of `own`.
  defp shown_in(thread, id, session_id, domains, own) do
    with [kind, call_id] when kind in ["part", "files"] <- String.split(id, "-", parts: 2) do
      thread
      |> showing(session_id, domains)
      |> seen(thread, own)
      |> Enum.find_value(fn row ->
        with {:ok, json} <- shown_by(kind, id, row.session, call_id) do
          slug_domain = WidgetController.domain(thread.slug, row.project_id, row.domain)
          {:ok, Map.put(json, "domain", slug_domain)}
        end
      end)
    else
      _other -> nil
    end
  end

  @doc "Where the widget that `token` stands for lies packed, or nil when it is not of the entry `id`."
  @spec content(String.t(), String.t()) :: Path.t() | nil
  def content(id, token) do
    case Phoenix.Token.verify(OnticWeb.Endpoint, @pass, token, max_age: 3600) do
      {:ok, {^id, hash}} -> Contents.path(hash <> "-sent")
      _other -> nil
    end
  end

  @doc """
  What the page of another machine holds a place for, from the call of a chart or a widget:
  its title, its measures, how many bytes come and the hash of an HTML or a chart that is in
  the call itself and so never changes.
  """
  @spec measures(map() | nil) :: map()
  def measures(%{"kind" => "html", "spec" => %{} = spec}) do
    sent = %{
      "part" => "widget",
      "title" => spec["title"],
      "height" => spec["height"],
      "viewport" => spec["viewport"],
      "inherit_theme" => spec["inherit_theme"] == true
    }

    case spec["html"] do
      "" <> _ = html ->
        Map.merge(sent, %{"bytes" => byte_size(html), "hash" => Contents.hash(html)})

      _in_a_file ->
        sent
    end
  end

  def measures(%{"kind" => "chart", "spec" => %{} = spec}) do
    sent = %{"part" => "chart", "title" => spec["title"], "mark" => spec["mark"]}

    case spec["data"] do
      %{"values" => values} when is_list(values) ->
        hash = Contents.hash(:erlang.term_to_binary(spec, [:deterministic]))
        Map.merge(sent, %{"rows" => length(values), "hash" => hash})

      _in_a_file ->
        sent
    end
  end

  def measures(_unknown), do: %{}

  # The sessions the thread goes on from, the newest first, each with its domain as
  # `Ontic.Artifacts` tells it: what a personal project's session showed is personal.
  # Of them only those whose conversations a link for one domain reads.
  defp showing(thread, session_id, domains) do
    only = with [one] <- Enum.uniq(domains), do: one, else: (_both_or_none -> nil)
    ids = Remote.reached(thread, Remote.session(thread, Runtime.lookup(thread.key)), only)

    ids = if session_id, do: Enum.filter(ids, &(&1 == session_id)), else: ids

    rows =
      from(s in Session,
        left_join: p in Project,
        on: p.id == s.project_id,
        where: s.id in ^ids,
        select: {s, p.domain}
      )
      |> Repo.all()
      |> Map.new(fn {session, project_domain} ->
        domain = if project_domain == :personal, do: :personal, else: session.domain
        {session.id, %{session: session, domain: domain, project_id: session.project_id}}
      end)

    for id <- ids, row = rows[id], do: row
  end

  defp shown_by(kind, id, session, call_id) do
    with %{name: name, input: %{} = input} = call <-
           Artifacts.call(session, call_id, &Thread.stored_call/2) do
      result = name |> Activity.call(input) |> Activity.result(input, call[:output], :completed)
      showed(kind, id, input, result)
    end
  end

  # A widget goes in two steps: what it is, then its HTML in pieces (`content/3`).
  defp showed("part", id, input, %{part_ref: %{} = ref}) do
    case shown(%{kind: :part, entry: %{ref: ref, input: input}}) do
      {:ok, %{"kind" => "widget"} = json} ->
        {html, json} = Map.pop(json, "html")
        hash = Contents.hash(html)

        Contents.keep(hash <> "-sent", fn path ->
          with :ok <- File.write(path, :zlib.gzip(html)), do: {:ok, "gz"}
        end)

        pass = Phoenix.Token.sign(OnticWeb.Endpoint, @pass, {id, hash})
        {:ok, Map.merge(json, %{"hash" => hash, "token" => pass})}

      other ->
        other
    end
  end

  defp showed("files", id, _input, %{shown: files}) do
    [%{file_blocks: blocks}] = ThreadComponents.prepare_files([%{id: id, files: files}])
    {:ok, %{"kind" => "files", "blocks" => Enum.map(blocks, &block_json/1)}}
  end

  defp showed(_kind, _id, _input, _another_call), do: nil

  defp block_json(%{error: why, name: name}), do: %{"name" => name, "error" => why}

  defp block_json(block) do
    %{
      "name" => block.name,
      "from" => block.from,
      "range" => block.range,
      "lang" => block.lang,
      "lines" => Enum.map(block.lines, & &1.text),
      "writer" => writer_json(block.writer)
    }
  end

  defp writer_json({:written, agent, at}) do
    mark =
      case agent[:pick] || Icon.mark_for(agent) do
        %{shape: shape, hue: hue} -> %{"shape" => shape, "hue" => hue}
        _other -> nil
      end

    %{"name" => agent.name, "mark" => mark, "at" => at}
  end

  defp writer_json(:changed), do: "changed"
  defp writer_json(nil), do: nil

  @doc "The thread's artifacts that a link which reads by `reach` may see."
  @spec rows(Thread.t(), reach()) :: [Artifacts.row()]
  def rows(thread, {:opened, _only} = reach),
    do: Artifacts.list({:thread, thread.key}, &Scope.artifacts(&1, reach))

  def rows(thread, domains),
    do: {:thread, thread.key} |> Artifacts.list() |> seen(thread, domains)

  # No session of an opened thread is of a closed project. But a file that one showed can be an
  # artifact that a closed project made too, and then it stays here.
  defp older(thread, {:opened, _only} = reach) do
    scope = {:thread, thread.key}
    kept = Artifacts.list(scope, &(&1 -- Scope.artifacts(&1, reach)))
    paths = for row <- kept, one <- [row | row[:versions] || []], path = one[:path], do: path
    scope |> Artifacts.past_parts() |> Enum.reject(&(&1[:path] in paths))
  end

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

  defp row(thread, "p-" <> _ = key, reach),
    do: thread |> older(reach) |> Enum.find(&(&1.key == key))

  defp row(thread, key, reach), do: thread |> rows(reach) |> Artifacts.find(key)

  defp thread_row_json(row, thread) do
    row
    |> row_json(thread.slug, thread.project && thread.project.id)
    |> Map.put(:pictured, Thumbs.stamp(row) != nil)
  end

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
          pictured: json["pictured"] == true,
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

  @doc """
  What the thread's `entry` shows, as the fields it has on this machine once it is read, or
  why there are none. Pictures come small, and a widget's HTML is kept here by its hash
  (`Ontic.Fleet.Contents`), so `kept/2` knows it from then on.
  """
  @spec shown(of(), map()) :: {:ok, map()} | {:error, String.t()} | {:away, String.t()}
  def shown(of, %{type: :images, images: images}) do
    Enum.reduce_while(images, {:ok, %{}}, fn image, ok ->
      if small?(image),
        do: {:cont, ok},
        else:
          (case read_small(of, image) do
             {:ok, _path, _type} -> {:cont, ok}
             {:error, reason} -> {:halt, unread(reason, of)}
           end)
    end)
  end

  def shown(of, %{id: id} = entry) do
    params = if entry.session_id, do: [session: entry.session_id], else: []

    with {:ok, json} <- Fleet.read_thread(of.instance, of.slug, ["shown", id], params),
         :ok <- fetched(of, id, json) do
      with {:ok, _fields} = read <- fields(json, id) do
        if key = answer_key(of, entry), do: keep_answer(key, json)
        read
      end
    else
      {:error, reason} -> unread(reason, of)
    end
  end

  # `:away` is what may come at a later try.
  defp unread(:not_found, of), do: {:error, "#{of.instance} does not hold it any more."}

  defp unread(reason, of) do
    words = Remote.act_words(reason, of.instance)

    case reason do
      {why, _text} when why in [:refused, :closed] -> {:error, words}
      why when why in [:gone, :updating] -> {:error, words}
      _away -> {:away, words}
    end
  end

  @doc "What `shown/2` would answer of `entry` with all of it here already, or nil."
  @spec kept(of(), map()) :: map() | nil
  def kept(_of, %{type: :images, images: images}),
    do: if(Enum.all?(images, &small?/1), do: %{})

  def kept(of, %{id: id} = entry) do
    with key when key != nil <- answer_key(of, entry),
         path when path != nil <- Contents.path(key),
         {:ok, text} <- File.read(path),
         {:ok, json} <- Jason.decode(text),
         true <- json["kind"] != "widget" or Contents.path(json["hash"]) != nil,
         {:ok, fields} <- fields(json, id) do
      fields
    else
      _not_here -> nil
    end
  end

  # An SVG and a file that is no picture are names to download, and nothing of them is drawn.
  defp small?(%{mime: "image/svg+xml"}), do: true
  defp small?(%{mime: "image/" <> _, id: id}), do: Fleet.small_kept?(id)
  defp small?(_file), do: true

  defp read_small(of, image) do
    temp = Path.join(System.tmp_dir!(), "ontic-file-" <> Ecto.UUID.generate())

    try do
      Fleet.get_file(of.instance, image.id, true, temp)
    after
      File.rm(temp)
    end
  end

  defp fetched(of, id, %{"kind" => "widget", "hash" => "" <> _ = hash, "token" => "" <> _ = token}) do
    with {:ok, _path} <- Fleet.get_shown(of.instance, of.slug, id, hash, token), do: :ok
  end

  defp fetched(_of, _id, _json), do: :ok

  # The answer belongs to this entry, since another one may show the same in another domain.
  defp answer_key(of, %{wait: %{hash: "" <> _ = hash}, id: id}),
    do: Contents.hash(Enum.intersperse([of.instance, of.slug, id, hash], 0))

  defp answer_key(_of, _entry), do: nil

  defp keep_answer(key, json) do
    Contents.keep(key, fn path ->
      with :ok <- File.write(path, Jason.encode!(Map.delete(json, "token"))), do: {:ok, "json"}
    end)
  end

  defp fields(%{"kind" => "files", "blocks" => blocks}, id) when is_list(blocks),
    do: {:ok, %{file_blocks: blocks(blocks, id)}}

  defp fields(json, id) do
    with {:ok, %{kind: :part, entry: entry}} <- drawn(json, %{key: id}, "") do
      {:ok, Map.put(entry, :domain, domain(json["domain"]))}
    else
      {:error, words} -> {:error, words}
      _other -> {:error, @unreadable}
    end
  end

  defp domain(name), do: Enum.find([:work, :personal], &(to_string(&1) == name))

  defp blocks(sent, id) do
    for {%{"name" => "" <> _ = name} = json, n} <- Enum.with_index(sent) do
      block = %{id: "#{id}-#{n}", name: name}

      case json do
        %{"error" => "" <> _ = why} ->
          Map.put(block, :error, why)

        %{"lines" => lines, "from" => from, "range" => "" <> _ = range}
        when is_list(lines) and is_integer(from) ->
          lines
          |> Enum.filter(&is_binary/1)
          |> ThreadComponents.file_lines()
          |> Map.merge(block)
          |> Map.merge(%{
            from: from,
            range: range,
            lang: if(is_binary(json["lang"]), do: json["lang"]),
            writer: writer(json["writer"])
          })

        _unreadable ->
          Map.put(block, :error, @unreadable)
      end
    end
  end

  defp writer("changed"), do: :changed

  defp writer(%{"name" => "" <> _ = name, "at" => "" <> _ = at} = json) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(at) do
      {:written, %{name: name, pick: Fleet.mark_of(json["mark"]) || :unknown}, at}
    else
      _error -> nil
    end
  end

  defp writer(_none), do: nil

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

  # One of a thread's messages names its HTML, which is kept here, by its hash.
  def drawn(%{"kind" => "widget", "title" => "" <> _} = json, row, _path)
      when is_binary(:erlang.map_get("html", json))
      when is_binary(:erlang.map_get("hash", json)) do
    part(json, row, %{
      kind: :html,
      title: json["title"],
      html: json["html"] || {:kept, json["hash"]},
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
