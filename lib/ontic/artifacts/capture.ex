defmodule Ontic.Artifacts.Capture do
  @moduledoc """
  What one completed tool call made, as artifact maps
  (ontic.artifacts.capture). Pure: `Ontic.Turns` runs it over a turn's calls
  and links what it finds.

  An artifact is a map with `:provider` and `:content_type`, and whichever
  of these the call gave: `:path`, `:url`, `:external_id` (Exoterm's UUID,
  Claude's slug, the Codex site id), `:title`, `:version`, `:summary`, and
  `:call_id`, `:part_ref` and the `:source` file for a part shown in a
  reply, whose content stays in the harness's own storage.

  Providers: an Exoterm publish or update through its MCP server or its
  CLI, a claude.ai Artifact publish or update, a Codex Sites save or
  deploy, a widget or chart `thread.show_part` showed (never a draft), an
  .html file or vault field note written by any harness's write tool or
  added by a patch, and an image `media.generate_image` made.

  `merge/2` is the one rule for an artifact made again: the later call's
  fields win, but a plain write of a file that is already published keeps
  the publish's own facts.
  """

  # Where the exoterm-artifacts MCP server lives; its artifact URLs are
  # relative to it.
  @exoterm "https://exoterm.dev"
  @url ~r{https?://[^\s"'<>)\]\\]+}
  @exoterm_page ~r{https?://[^\s"'<>)\]\\]+/artifacts/([0-9A-Za-z-]+)}
  @exoterm_mcp ~r/^mcp__exoterm[-_]artifacts__artifact_(publish|update)$/
  @exoterm_cli ~r/\bexoterm\s+(?:--\S+(?:[ =]\S+)?\s+)*artifacts\s+(?:--\S+(?:[ =]\S+)?\s+)*(publish|update)\b([^\n;&|]*)/
  @codex_sites ~r/^mcp__codex_apps__sites__?(save_site_version|save_version_and_deploy_private|deploy_site_version)$/
  # Claude's, Grok's and Antigravity's names for writing a whole file.
  @writes ~w(Write write write_file write_to_file)
  # Their names for changing a part of one.
  @edits ~w(Edit MultiEdit edit edit_file search_replace replace_file_content
            multi_replace_file_content)
  @changed ~r/^\*\*\* Update File: (.+)$/m
  # A patch's text, as the harnesses that send no list of changes hand it.
  @added ~r/^\*\*\* Add File: (.+)\n((?:\+.*\n?)*)/m
  @hosted ~w(exoterm claude_artifact codex_site)
  # What a widget or chart is read back from.
  @call [:call_id, :source]
  @image_exts ~w(.png .jpg .jpeg .gif .webp)
  @summary_max 280

  @type artifact :: %{
          required(:provider) => String.t(),
          required(:content_type) => String.t(),
          optional(atom()) => term()
        }

  @doc "The providers whose artifacts live at a URL of their own."
  def hosted, do: @hosted

  @doc """
  The artifacts a completed call made: `started` and `done` are its events,
  `raw` its raw call (`%{input:, output:}`) or nil once it left the cache.
  `folder` is where the session works, which a published relative path starts
  from. Such an artifact also holds the path as it was typed, as `:typed`.
  """
  @spec from_call(map(), map(), map() | nil, String.t() | nil) :: [artifact()]
  def from_call(%{name: name} = started, done, raw, folder \\ nil) do
    input = with %{input: %{} = input} <- raw, do: input, else: (_ -> %{})
    output = with %{output: "" <> output} <- raw, do: output, else: (_ -> "")

    call = %{
      name: name,
      id: started[:call_id],
      action: Map.get(started, :action, input["action"] || "publish"),
      command: text(input["command"]) || text(input["cmd"]) || text(started[:summary]) || "",
      path:
        absolute(input["file_path"] || input["TargetFile"] || started[:path] || started[:summary]),
      folder: absolute(input["workdir"] || input["cwd"]) || folder,
      input: input,
      output: output,
      url: urls(output) |> List.first() || urls(done[:summary] || "") |> List.first(),
      part_ref: get_in(done, [:result, Access.key(:part_ref)])
    }

    call
    |> made(kind(name))
    |> List.wrap()
    |> Enum.map(&compact/1)
  end

  @doc """
  The pages and notes on disk a completed call wrote or changed. Alone it makes no artifact,
  but one that stands already is made again by it (`Ontic.Turns`).
  """
  @spec changed(map(), map() | nil, String.t() | nil) :: [String.t()]
  def changed(%{name: name} = started, raw, folder) do
    input = with %{input: %{} = input} <- raw, do: input, else: (_ -> %{})

    typed =
      cond do
        name in @writes or name in @edits ->
          [input["file_path"] || input["TargetFile"] || input["path"] || started[:path]]

        kind(name) == :patch ->
          patched(input)

        true ->
          []
      end

    for one <- typed, path = from_folder(one, folder), html?(path) or markdown?(path), do: path
  end

  defp patched(%{"changes" => changes}) when is_list(changes),
    do: for(%{"path" => path} <- changes, do: path)

  defp patched(input) do
    case text(input["patch"]) || text(input["input"]) || text(input["command"]) do
      nil -> []
      patch -> for [_, path] <- Regex.scan(@changed, patch), do: String.trim(path)
    end
  end

  @doc "The first words of a page or note, by which it is searched."
  @spec summary(String.t(), String.t()) :: String.t() | nil
  def summary(path, text), do: if(html?(path), do: html_excerpt(text), else: excerpt(text))

  defp kind(name) when name in @writes, do: :write
  defp kind("apply_patch"), do: :patch
  defp kind("Artifact"), do: :claude
  defp kind("Bash"), do: :shell
  defp kind("exec_command"), do: :shell

  defp kind(name) do
    cond do
      name =~ @exoterm_mcp -> :exoterm
      name =~ @codex_sites -> :codex_site
      ontic?(name, "media", "generate_image") -> :image
      ontic?(name, "thread", "show_part") -> :part
      true -> nil
    end
  end

  # An Ontic tool under any harness's name for it.
  defp ontic?(name, family, tool),
    do: String.ends_with?(name, ["#{family}.#{tool}", "#{family}_#{tool}"])

  defp made(%{path: "/" <> _ = path, input: input}, :write),
    do: written(path, input["content"] || input["CodeContent"])

  # A patch makes the pages it adds. One it only edits is no new page, as
  # an Edit makes none.
  defp made(%{input: input}, :patch) do
    for {"/" <> _ = path, text} <- added(input), page = written(path, text), do: page
  end

  defp made(%{path: nil, input: %{"file_path" => "" <> typed}} = call, kind)
       when kind in [:claude, :exoterm] do
    case from_folder(typed, call.folder) do
      nil ->
        made(%{call | input: Map.delete(call.input, "file_path")}, kind)

      path ->
        with %{} = page <- made(%{call | path: path}, kind), do: Map.put(page, :typed, typed)
    end
  end

  defp made(%{action: action, path: path, url: url} = call, :claude)
       when action in ["publish", "update"] and (path != nil or url != nil) do
    %{
      provider: "claude_artifact",
      content_type: if(markdown?(path), do: "markdown", else: "html"),
      path: path,
      url: url,
      external_id: slug(url),
      title: text(call.input["title"]),
      version: version(json(call.output)) || spoken_version(call.output),
      summary: excerpt(call.input["description"])
    }
  end

  # Exoterm answers with the artifact as JSON: its id, its title and a URL
  # relative to Exoterm's host.
  defp made(call, :exoterm) do
    json = json(call.output)
    url = exoterm_url(json["url"]) || call.url
    id = text(json["id"]) || text(call.input["id"]) || slug(url)
    url = url || (id && exoterm_url("/artifacts/" <> id))

    if call.path || url do
      %{
        provider: "exoterm",
        content_type: exoterm_type(call.input["type"] || json["content_type"], call.path),
        path: call.path,
        url: url,
        external_id: id,
        title: text(json["title"]) || text(call.input["title"]),
        version: version(json),
        summary: excerpt(json["description"] || call.input["description"])
      }
    end
  end

  # The CLI prints each page's URL, or the artifact as JSON.
  defp made(%{command: command, output: output} = call, :shell) do
    case runs(command, call.folder) do
      [] ->
        nil

      runs ->
        json = json(output)

        pages =
          case Regex.scan(@exoterm_page, output) do
            [] -> if(url = exoterm_url(json["url"]), do: [[url, slug(url)]], else: [])
            pages -> Enum.uniq(pages)
          end

        # One page per run, in order; a run that printed none made none.
        runs = if length(runs) == length(pages), do: runs, else: []

        for {[url, id], i} <- Enum.with_index(pages) do
          {args, folder} = Enum.at(runs, i, {"", nil})

          file =
            Regex.run(~r/[^\s"']+\.(?:html?|md|markdown)\b/i, args) |> List.wrap() |> List.first()

          %{
            provider: "exoterm",
            content_type: exoterm_type(flag(args, "type"), file),
            path: from_folder(file, folder),
            typed: if(absolute(file) == nil and from_folder(file, folder), do: file),
            url: url,
            external_id: id,
            title: text(json["title"]) || flag(args, "title") || (file && Path.basename(file)),
            version: version(json),
            summary: excerpt(flag(args, "description"))
          }
        end
    end
  end

  # Codex's connector wraps its answer, so each field is read wherever it
  # sits, the output before the input.
  defp made(call, :codex_site) do
    json = json(call.output)
    find = fn keys -> dig(json, keys) || dig(call.input, keys) end
    url = web(find.(~w(site_url deployment_url url live_url preview_url))) || call.url
    id = text(find.(~w(site_id project_id)))

    if url || id do
      %{
        provider: "codex_site",
        content_type: "site",
        url: url,
        external_id: id,
        title: text(find.(~w(site_title project_title title site_name project_name name))),
        version:
          find.(~w(version_number version version_id sha commit_sha commit)) |> version_value(),
        summary: excerpt(find.(~w(description summary)))
      }
    end
  end

  defp made(%{input: %{"draft" => true}}, :part), do: nil

  defp made(call, :part) do
    json = json(call.output)
    ref = (is_map(call.part_ref) && call.part_ref[:id]) || text(json["part_ref"])
    spec = with %{} = spec <- call.input["spec"], do: spec, else: (_ -> %{})
    chart? = call.input["kind"] == "chart"

    if ref do
      %{
        provider: if(chart?, do: "chart", else: "widget"),
        content_type: if(chart?, do: "chart", else: "html"),
        # A chart's data file is not the chart, so only a widget has a path.
        path: if(chart?, do: nil, else: source(call.part_ref, json)["path"]),
        source: source(call.part_ref, json),
        title: text(spec["title"]),
        call_id: call.id,
        part_ref: ref
      }
    end
  end

  # media.generate_image answers with the image's path in the thread's
  # attachments and its caption, which names it.
  defp made(call, :image) do
    case json(call.output) do
      %{"path" => "/" <> _ = path} = json ->
        %{
          provider: "file",
          content_type: if(image?(path), do: "image", else: "file"),
          path: path,
          title: text(json["caption"])
        }

      _none ->
        nil
    end
  end

  defp made(_call, _kind), do: nil

  # A whole file on disk: a page, a vault field note, or nothing to keep.
  defp written(path, text) do
    cond do
      html?(path) ->
        %{provider: "file", content_type: "html", path: path, summary: html_excerpt(text)}

      field_note?(path) ->
        %{
          provider: "field_note",
          content_type: "markdown",
          path: path,
          summary: excerpt(text)
        }

      true ->
        nil
    end
  end

  # The files a patch adds, with their text: Codex's list of changes, or
  # the patch itself.
  defp added(%{"changes" => changes}) when is_list(changes) do
    for %{"path" => path, "kind" => %{"type" => "add"}} = change <- changes,
        do: {path, unplus(change["diff"])}
  end

  defp added(input) do
    case text(input["patch"]) || text(input["input"]) || text(input["command"]) do
      nil ->
        []

      patch ->
        for [_, path, body] <- Regex.scan(@added, patch), do: {String.trim(path), unplus(body)}
    end
  end

  defp unplus(text) when is_binary(text), do: String.replace(text, ~r/^\+/m, "")
  defp unplus(_none), do: nil

  # The file a part was drawn from, as its call resolved it.
  defp source(%{source: %{path: "/" <> _ = path, sha256: sha}}, _json),
    do: %{"path" => path, "sha256" => sha}

  defp source(_ref, %{"source" => %{"path" => "/" <> _ = path, "sha256" => sha}}),
    do: %{"path" => path, "sha256" => sha}

  defp source(_ref, _json), do: nil

  @doc """
  The pages on disk an answer links to in Markdown. A path that only stands in the
  text is no link: agents name the files they tested with. A place in a page
  (`#results`) links to the page.
  """
  @spec linked(String.t()) :: [String.t()]
  def linked(answer) do
    ~r{\]\(<?(?:file://)?(/[^)>\n?#]+\.html?)(?:[?#][^)>\n]*)?>?(?:\s+"[^"\n]*")?\)}i
    |> Regex.scan(answer, capture: :all_but_first)
    |> List.flatten()
    |> Enum.map(&URI.decode/1)
    |> Enum.uniq()
  end

  ## One artifact, made again

  @doc "Whether two artifact maps are the same artifact, made twice."
  @spec same?(map(), map()) :: boolean()
  def same?(a, b) do
    cond do
      shared?(a, b, :url) -> true
      shared?(a, b, :external_id) and a[:provider] == b[:provider] -> true
      shared?(a, b, :part_ref) -> true
      # One file published in two places is two artifacts.
      elsewhere?(a, b) -> false
      true -> shared?(a, b, :path)
    end
  end

  defp shared?(a, b, key), do: is_binary(a[key]) and a[key] == b[key]

  defp elsewhere?(a, b),
    do: is_binary(a[:url]) and is_binary(b[:url]) and a[:url] != b[:url]

  @doc """
  The artifact after `later` made it again. A plain write or a widget of a
  file that is published keeps the publish as it was. A published artifact
  previews from its host or its file, so it holds no widget's call; it
  keeps the widget's `:part_ref`, which says the widget is already listed.
  """
  @spec merge(map(), map()) :: map()
  def merge(%{provider: was} = earlier, %{provider: now} = later)
      when was in @hosted and now not in @hosted,
      do: later |> Map.drop(@call) |> Map.merge(earlier)

  # A part's file keeps its part when it is only written again.
  def merge(%{provider: "widget"} = earlier, %{provider: "file"} = later),
    do: Map.merge(later, earlier)

  def merge(earlier, later) do
    # A new version the call did not name is no longer the old one.
    stale = if later.provider in @hosted, do: [:version | @call], else: [:version]
    earlier |> Map.drop(stale) |> Map.merge(keep_token(earlier, later))
  end

  # The link with Claude's share token outlives an answer without it.
  defp keep_token(%{url: "" <> was}, %{url: "" <> now} = later) do
    if bare(was) == now, do: %{later | url: was}, else: later
  end

  defp keep_token(_earlier, later), do: later

  defp bare(url), do: url |> String.split(["?", "#"], parts: 2) |> hd()

  ## Reading a call

  defp absolute("/" <> _ = path), do: if(String.contains?(path, "\n"), do: nil, else: path)
  defp absolute(_other), do: nil

  # A path as a call typed it. One the shell still had to fill in is unknown.
  defp from_folder("/" <> _ = path, _folder), do: absolute(path)

  defp from_folder("" <> typed, "/" <> _ = folder) do
    if String.contains?(typed, ["\n", "$", "*", "`"]), do: nil, else: Path.expand(typed, folder)
  end

  defp from_folder(_typed, _folder), do: nil

  # Each publish of a command: its arguments, and the folder it stands in by then.
  defp runs(command, folder) do
    for [{at, _}, _kind, {from, size}] <- Regex.scan(@exoterm_cli, command, return: :index),
        do: {binary_part(command, from, size), shell_folder(binary_part(command, 0, at), folder)}
  end

  # Where a shell stands once the `cd`s of `before` have run.
  defp shell_folder(before, folder) do
    ~r/(?:^|[;&(\n])\s*cd\s+(?:"([^"]+)"|'([^']+)'|([^\s;&|)]+))/
    |> Regex.scan(before, capture: :all_but_first)
    |> Enum.reduce(folder, fn to, folder -> to |> List.last() |> from_folder(folder) end)
  end

  defp html?(path), do: String.downcase(Path.extname(path)) in [".html", ".htm"]
  defp image?(path), do: String.downcase(Path.extname(path)) in @image_exts
  defp markdown?(path), do: is_binary(path) and Path.extname(path) in [".md", ".markdown"]

  # A vault field note: a markdown file written under the vault.
  defp field_note?(path) do
    vault = Ontic.Paths.vault_dir()

    String.ends_with?(path, ".md") and is_binary(vault) and
      String.starts_with?(path, vault <> "/")
  end

  defp exoterm_type("markdown", _path), do: "markdown"
  defp exoterm_type("text/markdown" <> _, _path), do: "markdown"
  defp exoterm_type("html", _path), do: "html"
  defp exoterm_type(_type, path), do: if(markdown?(path), do: "markdown", else: "html")

  defp exoterm_url("/" <> _ = path),
    do: String.trim_trailing(Ontic.Env.get(:exoterm_url, @exoterm), "/") <> path

  defp exoterm_url("http" <> _ = url), do: url
  defp exoterm_url(_other), do: nil

  defp urls(text) do
    @url |> Regex.scan(text) |> Enum.map(fn [url] -> String.trim_trailing(url, ".") |> trim() end)
  end

  defp trim(url), do: String.trim_trailing(url, ",")

  defp web("http" <> _ = url), do: url
  defp web(_other), do: nil

  # The last piece of a URL's path, which names the artifact at its host.
  defp slug(nil), do: nil

  defp slug(url) do
    case URI.parse(url).path do
      "/" <> _ = path -> path |> Path.basename() |> text()
      _ -> nil
    end
  end

  defp json(output) do
    case Jason.decode(output) do
      {:ok, %{} = json} -> json
      {:ok, [_ | _] = list} -> Enum.find(list, %{}, &is_map/1) |> unwrap()
      _other -> %{}
    end
  end

  # An MCP answer's text block, when a harness hands the blocks over whole.
  defp unwrap(%{"type" => "text", "text" => "" <> text}) do
    case Jason.decode(text) do
      {:ok, %{} = json} -> json
      _other -> %{}
    end
  end

  defp unwrap(json), do: json

  # The first of `keys` that holds text or a number, at the top before
  # any map inside it.
  defp dig(%{} = map, keys) do
    Enum.find_value(keys, &scalar(map[&1])) ||
      map |> Map.values() |> Enum.find_value(&dig(&1, keys))
  end

  defp dig(_other, _keys), do: nil

  defp scalar(value) when is_integer(value), do: value
  defp scalar(value), do: text(value)

  defp version(json), do: version_value(json["version"] || json["current_version"])

  defp version_value(v) when is_integer(v), do: v
  defp version_value(%{"number" => v}) when is_integer(v), do: v
  defp version_value(v), do: text(v)

  defp spoken_version(output) do
    case Regex.run(~r/\bversion\s+(\d+)/i, output) do
      [_, n] -> String.to_integer(n)
      nil -> nil
    end
  end

  defp flag(args, name) do
    case Regex.run(~r/--#{name}[ =](?:"([^"]*)"|'([^']*)'|(\S+))/, args) do
      nil -> nil
      [_ | found] -> found |> List.last() |> text()
    end
  end

  defp text(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp text(_value), do: nil

  # A page is searched by its title and first words.
  defp html_excerpt(html) when is_binary(html) do
    html
    |> String.replace(~r/<(script|style)\b.*?(<\/\1>|\z)/is, " ")
    |> String.replace(~r/<[^>]*>/, " ")
    |> excerpt()
  end

  defp html_excerpt(_none), do: nil

  defp excerpt(value) when is_binary(value) do
    case value |> String.slice(0, 2_000) |> String.split() |> Enum.join(" ") do
      "" -> nil
      words -> String.slice(words, 0, @summary_max)
    end
  end

  defp excerpt(_none), do: nil

  defp compact(artifact), do: Map.reject(artifact, fn {_key, value} -> value == nil end)
end
