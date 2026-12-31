defmodule Ontic.Holds.About do
  @moduledoc """
  What a question to the owner is about (ontic.attention.question_shows):
  the pictures, pages, Markdown and text files, widgets, charts, links and pages of Ontic an
  agent names with a decision (`decisions.ask`) or in a question of its own harness.

  `attach/2` keeps a copy of each as an attachment of the asking thread, so
  the question still shows it when the file changed or the thread moved on.
  The hold's payload holds the copies under `"about"`, in the order given:

    * `%{"kind" => "image", "id", "name", "mime", "width", "height"}`
    * `%{"kind" => "html", "id", "name", "inherit_theme", "height", "viewport"}`
    * `%{"kind" => "chart", "id", "name"}`
    * `%{"kind" => "markdown" | "text", "id", "name"}`
    * `%{"kind" => "link", "url", "name"}`
    * `%{"kind" => "page", "page", "name"}`, a page of Ontic by the path the agent wrote.
      `OnticWeb.PageLinks.place/2` says where it opens for whoever reads the card.
    * `%{"kind" => "gone", "name", "why"}`, which could not be copied

  One named by a path has it too, as `"path"`. A gone one with a path that may be there after
  all, such as a file that an older Ontic could not show, is copied once somebody opens it
  (`open/3`).

  Nothing here stops a question. What cannot be attached also comes back in words. A linked
  machine gets this list with the question, and reads a copy once somebody looks at it
  (`load/2`).
  """

  alias Ontic.{Artifacts, Attachments, Parts, Repo}
  alias Ontic.Fleet.{Contents, Remote}
  alias Ontic.Holds.Hold
  alias Ontic.Messages.Files
  alias Ontic.Ops.Disk
  alias Ontic.Projects.Shared
  alias Ontic.Sessions.Session
  alias Ontic.Tools.{Context, Thread}
  alias OnticWeb.{Entities, Markdown, PageLinks}

  @max 6
  # A question waits no longer than this for its copies.
  @wait_ms to_timeout(second: 8)
  # A longer text is no longer something to read beside a question.
  @text_bytes 500_000

  @slow "it took too long to read"
  @unchecked "it could not be checked for secrets"
  @stays "it stays on its own machine"
  # Why a file is missing that may show at the next try. An older Ontic gave no reason for a
  # kind of file it did not know.
  @passing [nil, @slow, @unchecked]
  # The words an agent gives a page: `[Open the plan](/chat/ID)`.
  @page_link ~r/\A\[([^\]\n]+)\]\((\/[^\s)]+)\)\z/
  @pictures ~w(.png .jpg .jpeg .gif .webp .svg)

  @part ~r/\Ap-[0-9a-f]{16}\z/
  @image ~r/\A(?:work|personal)-[a-f0-9-]{36}-[a-f0-9]{64}\.(?:png|jpg|gif|webp|svg)\z/

  @url ~r{https?://[^\s<>"'`)\]]+}
  @named ~r"(?<![\w/-])(?:p-(?:[0-9a-f]{16})(?![\w-])|[~\w./@+-]*[\w-]\.(?:png|jpe?g|gif|webp|svg|html?|md|markdown|txt|log|csv)(?!\w))"i

  @type item :: %{required(String.t()) => term()}

  @doc "How many things one question shows."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc """
  Copies what `given` names for the thread of `session`: a path, the `part_ref` of a
  widget or chart shown before, the id of an image shown before, a link, or a page of Ontic.
  Answers the items and, for each one that could not be copied, its name and why.
  """
  @spec attach(map(), term(), timeout()) :: {[item()], [String.t()]}
  def attach(session, given, wait_ms \\ @wait_ms), do: attach(session, given, wait_ms, nil)

  defp attach(session, given, wait_ms, only) do
    {names, over} = given |> List.wrap() |> Enum.map(&name/1) |> Enum.uniq() |> Enum.split(@max)

    results =
      Ontic.Holds.AboutTasks
      |> Task.Supervisor.async_stream_nolink(names, &copy(session, &1, only),
        max_concurrency: @max,
        timeout: wait_ms,
        on_timeout: :kill_task
      )
      |> Enum.zip(names)

    items =
      for {result, name} <- results do
        case result do
          {:ok, {:ok, item}} -> item
          {:ok, {:error, why}} -> gone(name, reason(why))
          {:exit, _reason} -> gone(name, @slow)
        end
        |> with_path(name)
      end

    missing =
      Enum.flat_map(results, fn
        {{:ok, {:ok, _item}}, _name} -> []
        {{:ok, {:error, why}}, name} -> ["#{name}: #{why}"]
        {{:exit, _reason}, name} -> ["#{name}: it could not be read."]
      end)

    {items, missing ++ Enum.map(over, &"#{&1}: a question shows at most #{@max} things.")}
  end

  @doc """
  What a harness's own questions name: links, the paths of pictures, HTML, Markdown and text
  files, and the references of what the thread showed. Those that lead nowhere are left out later.
  """
  @spec named([map()]) :: [String.t()]
  def named(questions) do
    text =
      questions
      |> Enum.flat_map(fn q ->
        [
          q["question"]
          | Enum.flat_map(List.wrap(q["options"]), &[&1["label"], &1["description"]])
        ]
      end)
      |> Enum.filter(&is_binary/1)
      |> Enum.join("\n")

    links = for [url] <- Regex.scan(@url, text), do: String.trim_trailing(url, ".")
    rest = Regex.replace(@url, text, " ")
    Enum.uniq(links ++ List.flatten(Regex.scan(@named, rest)))
  end

  @doc "What a hold's question shows, without what this version cannot draw."
  @spec items(Hold.t()) :: [item()]
  def items(%{payload: %{"about" => about}}) when is_list(about),
    do: Enum.filter(about, &known?/1)

  def items(_hold), do: []

  defp known?(%{"kind" => "gone", "name" => name}), do: is_binary(name)

  defp known?(%{"kind" => "link", "url" => url, "name" => name}) when is_binary(url),
    do: is_binary(name) and url =~ ~r{\Ahttps?://}

  defp known?(%{"kind" => "page", "page" => page, "name" => name}),
    do: is_binary(page) and is_binary(name)

  defp known?(%{"kind" => kind, "id" => id, "name" => name})
       when kind in ~w(image html chart markdown text),
       do: is_binary(id) and is_binary(name)

  defp known?(_item), do: false

  @hashed ~r/\A[0-9a-f]{12,}(?:…|\.{3})?(?:\.[a-z0-9]{2,5})?\z/i

  @doc """
  What to call an item where people read it: its name, but "Picture 1 of 2" for a picture whose
  file is only named by a hash.
  """
  @spec label(item(), [item()]) :: String.t()
  def label(%{"kind" => "image", "name" => name} = item, items) do
    pictures = Enum.filter(items, &(&1["kind"] == "image"))
    at = Enum.find_index(pictures, &(&1 == item)) || 0
    picture_name(name, at + 1, length(pictures))
  end

  def label(%{"name" => name}, _items), do: name

  @doc "The name of picture `n` of `count` as people read it."
  @spec picture_name(String.t(), pos_integer(), pos_integer()) :: String.t()
  def picture_name(name, n, count) do
    cond do
      not (name =~ @hashed) -> name
      count < 2 -> "Picture"
      true -> "Picture #{n} of #{count}"
    end
  end

  @doc "Whether an item stands for something that could not be copied."
  @spec gone?(item()) :: boolean()
  def gone?(item), do: item["kind"] == "gone"

  @doc "Whether an item opens large: it has a copy, or its file may be there to copy (`open/3`)."
  @spec opens?(item()) :: boolean()
  def opens?(%{"kind" => "gone"} = item) do
    item["why"] in @passing and
      case item do
        %{"path" => path} when is_binary(path) -> not Thread.secret_name?(path)
        # Its path stayed on the machine that asked (`opened/2`).
        _none -> item["opens"] == true
      end
  end

  def opens?(item), do: is_binary(item["id"])

  @doc "Whether an item is only on the machine that asked, which does not share its files."
  @spec stays?(item()) :: boolean()
  def stays?(item), do: gone?(item) and item["why"] == @stays

  @doc "The sentence for something that cannot be shown, with why when it is known."
  @spec missing(item()) :: String.t()
  def missing(%{"name" => name} = item),
    do: "#{name} cannot be shown here#{item["why"] && ": " <> item["why"]}."

  @doc """
  Copies the file of the gone item `n` of `hold` now, by the rules of `attach/2`, and answers
  the item it became, or why not, in words. The hold stays as it is. The question of a linked
  machine names it and the thread there, and that machine makes the copy. For a link that serves
  one domain it does so with `{:link, domain}`, which leaves out what lies in a project or a chat
  that this link may not see (`Ontic.Projects.Shared.closed_path?/2`).
  """
  @spec open(
          Hold.t(),
          non_neg_integer(),
          {String.t(), String.t() | nil} | {:link, :work | :personal | nil} | nil
        ) ::
          {:ok, item()} | {:error, String.t()} | {:away, String.t()}
  def open(hold, n, place \\ nil)

  def open(hold, n, nil), do: open(hold, n, {:link, nil})

  def open(hold, n, {:link, only}) do
    with %{"kind" => "gone", "path" => path} = item <- Enum.at(items(hold), n),
         true <- opens?(item),
         %Session{} = session <- hold.session_id && Repo.get(Session, hold.session_id) do
      case attach(session, [path], @wait_ms, only) do
        {[%{"kind" => "gone"} = still], _why} -> {:error, missing(still)}
        {[copied], _none} -> {:ok, copied}
      end
    else
      _none -> {:error, "This cannot be shown here."}
    end
  end

  def open(_hold, _n, {instance, nil}),
    do: {:error, "#{instance} did not say which thread asked this."}

  def open(hold, n, {instance, slug}) do
    case Remote.open_about(instance, slug, hold.ref, n) do
      {:ok, %{"item" => %{"id" => _} = item}} ->
        if known?(item),
          do: {:ok, item},
          else: {:error, "This Ontic cannot show what #{instance} sent."}

      {:ok, _other} ->
        {:error, "This Ontic cannot show what #{instance} sent."}

      {:error, :updating} ->
        {:error, "#{instance} runs an older Ontic that cannot send this file. Update it first."}

      {:error, why} when why in [:gone, :not_found] ->
        {:error, "#{instance} does not have this file for this machine."}

      {:error, {:refused, words}} ->
        {:error, words}

      {:error, _away} ->
        {:away, "#{instance} does not answer."}
    end
  end

  @doc """
  The items as they go to a link that sees a project only in part
  (ontic.access.req.shared_project). A path stays here, but for one that the question's own
  `words` have, which the card there shortens to its name (`words/2`).
  """
  @spec opened([item()], String.t()) :: [item()]
  def opened(items, words) do
    for item <- items do
      path = item["path"]

      cond do
        is_binary(path) and String.contains?(words, path) -> item
        gone?(item) and opens?(item) -> item |> Map.delete("path") |> Map.put("opens", true)
        true -> Map.delete(item, "path")
      end
    end
  end

  @doc "`text` of a question with the name of each file it shows in place of its whole path."
  @spec words(String.t() | nil, Hold.t()) :: String.t() | nil
  def words(text, hold) when is_binary(text) do
    hold
    |> items()
    |> Enum.filter(&is_binary(&1["path"]))
    |> Enum.sort_by(&(-byte_size(&1["path"])))
    |> Enum.reduce(text, &String.replace(&2, &1["path"], Path.basename(&1["path"])))
  end

  def words(text, _hold), do: text

  @doc """
  Has the copy of an item here, ready to draw: `{:ok, nil}` for a picture, `{:ok, part}` for
  a widget, chart or text, or why not, in words. One of the linked machine `instance` is read from
  it once and then kept (`Ontic.Fleet.Contents`). `:away` is what may come at a later try.
  """
  @spec load(item(), String.t() | nil) ::
          {:ok, map() | nil} | {:error, String.t()} | {:away, String.t()}
  def load(item, nil) do
    result =
      if item["kind"] == "image", do: Attachments.locate(item["id"], false), else: part(item)

    case result do
      {:ok, _path, _mime} -> {:ok, nil}
      {:ok, part} -> {:ok, part}
      _gone -> {:error, "The copy of this is no longer on this machine."}
    end
  end

  def load(item, instance) do
    with {:ok, path} <- fetch(item, instance),
         {:ok, part} <- fetched(item, path) do
      {:ok, part}
    else
      {:error, reason} when reason in [:not_found, :changed] ->
        {:error, "The copy of this is no longer on #{instance}."}

      _unread ->
        {:away, "#{instance} does not answer."}
    end
  end

  defp fetch(%{"kind" => "image", "id" => id}, instance) do
    # A picture is kept elsewhere, so nothing is written to the path.
    with {:ok, path, _type} <- Remote.get_file(instance, id, false, unused(id)), do: {:ok, path}
  end

  defp fetch(%{"id" => id}, instance) do
    case Regex.run(~r/-([0-9a-f]{64})\.([a-z0-9]{1,16})\z/, id) do
      [_, hash, ext] ->
        Contents.keep(
          hash,
          fn path ->
            with {:ok, _path, _type} <- Remote.get_file(instance, id, false, path), do: {:ok, ext}
          end,
          check: true
        )

      nil ->
        {:error, :not_found}
    end
  end

  defp unused(id), do: Path.join(System.tmp_dir!(), "ontic-about-" <> id)

  defp fetched(%{"kind" => "image"}, _path), do: {:ok, nil}

  defp fetched(item, path) do
    with {:ok, bytes} <- File.read(path),
         {:ok, part} <- parse(item, bytes) do
      {:ok, part}
    else
      _unreadable -> {:error, :not_found}
    end
  end

  @doc "The widget, chart or text of an item, checked and ready to draw."
  @spec part(item()) :: {:ok, map()} | :error
  def part(%{"kind" => kind, "id" => id} = item) when kind in ~w(html chart markdown text) do
    with {:ok, bytes, _mime} <- Attachments.read(id, false),
         {:ok, part} <- parse(item, bytes) do
      {:ok, part}
    else
      _gone -> :error
    end
  end

  def part(_item), do: :error

  defp parse(%{"kind" => "html"} = item, html) do
    spec =
      item
      |> Map.take(~w(inherit_theme height viewport))
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.merge(%{"title" => item["name"], "html" => html})

    Parts.validate(%{"kind" => "html", "spec" => spec})
  end

  defp parse(%{"kind" => "chart"}, json) do
    with {:ok, spec} <- Jason.decode(json),
         do: Parts.validate(%{"kind" => "chart", "spec" => spec})
  end

  defp parse(%{"kind" => kind}, text) when kind in ~w(markdown text) do
    if String.valid?(text),
      do: {:ok, %{kind: if(kind == "markdown", do: :markdown, else: :text), text: text}},
      else: :error
  end

  ## Copies

  # A map is what an agent makes of "a path, a reference or a link" now and then.
  defp name(%{} = map), do: map |> Map.values() |> Enum.find("", &is_binary/1) |> name()
  defp name(text) when is_binary(text), do: String.trim(text)
  defp name(other), do: inspect(other)

  # The question's own words may hold the whole path (`words/2`).
  defp with_path(item, name),
    do:
      if(name =~ "/" and item["kind"] not in ["link", "page"],
        do: Map.put(item, "path", name),
        else: item
      )

  # The agent reads all of why. The owner reads what they can use.
  defp reason(why) do
    cond do
      why =~ ~r/no such file/i -> "the file is no longer there"
      why =~ ~r/\bMB\b|too (?:big|large)|over \d/ -> "it is too big"
      why =~ "could not check" -> @unchecked
      why =~ ~r/secrets|credentials/ -> "it can hold secrets"
      why =~ "not shared with" -> "it lies in a project or a chat that this link does not share"
      why =~ "is personal" -> "it is personal, and this thread is for work"
      why =~ "no page of Ontic" -> "it is no page that opens from here"
      why =~ "showed no such" -> "this thread did not show it"
      why =~ ~r/not a text file|Choose a PNG/ -> "Ontic cannot show this kind of file"
      why =~ "is a folder" -> "it is a folder"
      why =~ "is empty" -> "it is empty"
      true -> "it could not be read"
    end
  end

  defp gone(name, why) do
    said =
      cond do
        name =~ @page_link -> @page_link |> Regex.run(name) |> Enum.at(1)
        name =~ @part or name =~ @image -> "Something it showed earlier"
        Path.basename(name) == "" -> "Something it showed earlier"
        true -> Path.basename(name)
      end

    away(%{"name" => clip(said)}, why)
  end

  defp away(item, why) do
    item = item |> Map.take(~w(name path)) |> Map.put("kind", "gone")
    if why, do: Map.put(item, "why", why), else: item
  end

  defp copy(_session, "http" <> _ = url, _only) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: "" <> _} = uri} when scheme in ["http", "https"] ->
        {:ok, %{"kind" => "link", "url" => url, "name" => link_name(uri)}}

      _none ->
        {:error, "it is no link."}
    end
  end

  defp copy(session, name, only) do
    {words, path} =
      case Regex.run(@page_link, name, capture: :all_but_first) do
        [words, path] -> {words, path}
        nil -> {nil, name}
      end

    if words || PageLinks.place(path, nil),
      do: ontic_page(session, path, words),
      else: thing(session, name, only)
  end

  # The path stays as it was written, since each machine reads it in its own way. A thing of this
  # machine that the session may not see reads as one that is not here.
  defp ontic_page(session, path, words) do
    no_page = {:error, "it is no page of Ontic that this session can link."}

    with {:ok, href} <- PageLinks.place(path, nil), {:ok, name} <- page_name(session, href) do
      {:ok, %{"kind" => "page", "page" => path, "name" => clip(words || name)}}
    else
      _none -> no_page
    end
  end

  defp page_name(session, href) do
    case Markdown.entity_keys("[page](#{href})") do
      [{kind, key} = named | _] when kind in [:project, :agent, :chat, :session] ->
        links = Entities.resolve(Entities.none(), [named])

        with %{name: name} = entity <- Entities.lookup(links, kind, key, :all),
             true <- Entities.seen_by?(entity, Context.for_session(session)) do
          {:ok, "Open #{name}"}
        else
          _hidden_or_unknown -> :error
        end

      _page ->
        {:ok, "Open " <> PageLinks.title(href)}
    end
  end

  defp thing(session, name, only) do
    cond do
      name =~ @part -> shown_part(session, name)
      name =~ @image -> shown_image(session, name)
      true -> with {:ok, real} <- source(session, name, only), do: file(session, name, real)
    end
  end

  # Where the file really lies.
  defp source(session, name, only) do
    with path when is_binary(path) <- Thread.resolve(name, Thread.workdir(session)),
         {:ok, real} <- Disk.realpath(path),
         false <-
           only != nil and not Files.arrived?(session, real) and
             Enum.any?([path, real], &Shared.closed_path?(only, &1)),
         :ok <- allowed(session, path),
         {:ok, _stat} <- Disk.stat(real) do
      {:ok, real}
    else
      nil -> {:error, "give an absolute path, since this session has no working folder."}
      true -> {:error, "it is not shared with that machine."}
      {:error, "" <> _ = why} -> {:error, why}
      {:error, :enoent} -> {:error, "no such file."}
      {:error, why} -> {:error, "it could not be read: #{Disk.format_error(why)}"}
    end
  end

  defp allowed(session, path) do
    if Files.closed?(session, path),
      do: {:error, "it is personal, and this session works in work."},
      else: :ok
  end

  defp file(session, given, real) do
    name = Path.basename(given)
    ext = name |> Path.extname() |> String.downcase()

    cond do
      Thread.secret?(Path.expand(given, Thread.workdir(session) || "/")) ->
        {:error, "it can hold secrets, so Ontic does not show it."}

      ext in [".html", ".htm"] ->
        page(session, name, real)

      ext in @pictures ->
        picture(session, name, real)

      true ->
        text(session, name, real, if(ext in [".md", ".markdown"], do: "markdown", else: "text"))
    end
  end

  defp picture(session, name, real),
    do: with({:ok, ref} <- Thread.image(session, real), do: {:ok, image(%{ref | name: name})})

  # What is no text may be a picture without its extension.
  defp text(session, name, real, kind) do
    with {:ok, text} <- Thread.text(session, real, @text_bytes),
         {:ok, id} <- store(session, text, name) do
      {:ok, %{"kind" => kind, "id" => id, "name" => clip(name)}}
    else
      {:error, why} ->
        with {:error, _no_picture} <- picture(session, name, real), do: {:error, why}
    end
  end

  defp link_name(%URI{host: "github.com", path: "/" <> path} = uri) do
    case String.split(path, "/") do
      [owner, repo, kind, number | _rest] when kind in ["pull", "issues"] ->
        "#{owner}/#{repo} ##{number}"

      _other ->
        plain_name(uri)
    end
  end

  defp link_name(uri), do: plain_name(uri)

  defp plain_name(uri), do: clip(uri.host <> String.trim_trailing(uri.path || "", "/"))

  defp shown_image(session, id) do
    with true <- Attachments.in_scope?(%{id: id}, Attachments.scope(session)),
         {:ok, bytes, mime} <- Attachments.read(id, false) do
      {width, height} =
        case Attachments.inspect_image(bytes) do
          {:ok, _ext, width, height} -> {width, height}
          _unmeasured -> {nil, nil}
        end

      {:ok, image(%{id: id, name: "Picture", mime: mime, width: width, height: height})}
    else
      _none -> {:error, "this thread showed no such picture."}
    end
  end

  defp image(ref) do
    %{
      "kind" => "image",
      "id" => ref.id,
      "name" => clip(ref.name),
      "mime" => ref.mime,
      "width" => ref.width,
      "height" => ref.height
    }
  end

  defp page(session, name, real) do
    input = %{"kind" => "html", "spec" => %{"title" => name, "path" => name}}
    with {:ok, part} <- checked(input, path: real), do: keep(session, part)
  end

  defp shown_part(session, ref) do
    with {:ok, input, opts} <- Artifacts.shown_part(session, ref),
         :ok <- if(opts[:path], do: allowed(session, opts[:path]), else: :ok),
         {:ok, part} <- checked(input, opts),
         do: keep(session, part)
  end

  defp checked(input, opts) do
    with {:error, %{message: why}} <- Parts.validate(input, opts), do: {:error, why}
  end

  defp keep(session, %{kind: :html} = part) do
    with {:ok, id} <- store(session, part.html, "page.html") do
      {:ok,
       %{
         "kind" => "html",
         "id" => id,
         "name" => clip(part.title),
         "inherit_theme" => part.inherit_theme,
         "height" => part.height,
         "viewport" => part.viewport
       }}
    end
  end

  defp keep(session, %{kind: :chart} = part) do
    with {:ok, id} <- store(session, Jason.encode!(chart_spec(part)), "chart.json"),
         do: {:ok, %{"kind" => "chart", "id" => id, "name" => clip(part.title)}}
  end

  # The chart with its rows in it, since its data file can change.
  defp chart_spec(%{encoding: %{x: x, y: y, color: color}} = chart) do
    axes = %{
      "x" => %{"field" => x, "type" => "nominal"},
      "y" => %{"field" => y, "type" => "quantitative"}
    }

    rows =
      for point <- chart.points do
        row = %{x => point.x, y => point.y}
        if color, do: Map.put(row, color, point.series), else: row
      end

    %{
      "mark" => chart.mark,
      "title" => chart.title,
      "data" => %{"values" => rows},
      "encoding" => if(color, do: Map.put(axes, "color", %{"field" => color}), else: axes)
    }
  end

  defp store(session, text, name) do
    path = Path.join(System.tmp_dir!(), "ontic-about-" <> Ecto.UUID.generate())

    try do
      with :ok <- File.write(path, text),
           {:ok, ref} <-
             Attachments.put_file(Attachments.scope(session), path, name, text: true) do
        {:ok, ref.id}
      else
        {:error, reason} -> {:error, Attachments.file_message(reason)}
      end
    after
      File.rm(path)
    end
  end

  defp clip(text),
    do: if(String.length(text) > 80, do: String.slice(text, 0, 79) <> "…", else: text)
end
