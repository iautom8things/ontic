defmodule Ontic.Tools.Thread do
  @moduledoc """
  The thread family (ontic.tools.show_file, ontic.tools.thread_group,
  ontic.tools.thread_open, ontic.tools.propose_project). `thread.propose_project`
  asks the owner to move a thread with no project into one
  (`Ontic.Threads.Move`); they answer on a card in the thread. `thread.group` gathers related threads under
  one name in the owner's rail and thread list (`Ontic.ThreadGroups`).
  `thread.open` opens a project thread on this machine or another of
  the owner's, on any harness, sends it a brief and puts it in a group when
  the call names one (`Ontic.ThreadGroups.Open`, `Ontic.ThreadGroups.gather/3`). `thread.show_file` shows
  the owner files, or a range of lines in each, in their thread where the call
  sits in the reply, so an agent never retypes text that is already on
  disk. Ontic reads each file itself when the call arrives and answers the
  agent with how many files and lines they saw and one error line per file
  it could not show, never the text.

  A path is absolute, starts with a tilde for the home folder, or is relative to the session's
  working folder. In a repo project's session, a relative path that names
  nothing in that folder reads from the repo's checkout instead, unless the
  session's scope may not read the checkout. The floor never gates reads (`Ontic.Runtime.Gate`), so
  any file Ontic can read shows, except one that can hold secrets
  (`secret?/1`), checked on the path as given and on its real path, in
  any letter case. A
  file shows whole or as `lines` ("1-100", "40-" or "12"); a range that
  runs past the end stops at the end. A missing, secret, binary or empty
  file, one over 2 MB, a bad range and more than 2,000 lines each give
  an error line for that file, and the rest still show.

  Nothing is stored (ontic.decision.pointers_not_copies). The result
  names each shown file's real path, how it reads to the owner (shared/<name>
  for shared files, otherwise relative to its git work tree or its whole
  path) and the lines shown,
  and the thread reads those lines again where they lie when it draws them
  (`excerpt/3`).
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Attachments, Files, Messages, Parts, Paths, ThreadGroups}
  alias Ontic.Context.LinkedBrief
  alias Ontic.Domains.Crossing
  alias Ontic.Fleet.AgentRpc
  alias Ontic.Safety.AskFirst
  alias Ontic.ThreadGroups.Open
  alias Ontic.Threads.{Host, Lifecycle, Tidy}
  alias Ontic.Tools.{Context, Schema}
  alias Ontic.Tools.Thread.There
  alias Ontic.Parts.Chart
  alias Ontic.Ops.Disk

  @max_files 20
  @max_lines 2_000
  @max_bytes 2_000_000

  @lifecycle %{
    "thread.settle" =>
      "Hide threads until their next message. Their sessions, workers and watches keep running. Name one in thread or many in threads. A chat with no project can settle any open thread or agent's own chat on this machine that status.threads lists. Outside your project and your own thread, and always with threads, whatever is pinned, works or waits for the owner is left alone, and the answer says why.",
    "thread.unsettle" =>
      "Show settled threads again. Name one in thread or many in threads. It reaches what thread.settle does.",
    "thread.archive" =>
      "Archive a thread and cancel its watches. Only the caller that opened a live session can end it. A worker you started goes by its ticket or adhoc- ref: archiving it stops it and takes it out of the sidebar.",
    "thread.unarchive" => "Reopen an archived thread. Its next message starts a session.",
    "thread.rename" => "Change the title of a thread."
  }

  @tidy ["thread.settle", "thread.unsettle"]

  @impl Ontic.Tools
  def tools do
    lifecycle_tools() ++ thread_tools()
  end

  defp lifecycle_tools do
    for {name, description} <- @lifecycle, name not in @tidy do
      which =
        if name == "thread.archive",
          do:
            "Local thread id or thread:<id> in your project, me, the ref of a worker you started, or <machine>/<id> of a thread you opened there.",
          else:
            "Local thread id or thread:<id> in your project, me, or <machine>/<id> of a thread you opened there."

      fields = %{"thread" => str(which)}

      fields =
        if name == "thread.rename",
          do:
            Map.put(
              fields,
              "title",
              str("New title on one line. The thread shows the first 120 characters.")
            ),
          else: fields

      tool(name, description, fields, Map.keys(fields))
    end ++ tidy_tools()
  end

  defp tidy_tools do
    fields = %{
      "thread" =>
        str(
          "Local thread id or thread:<id> in your project, or me. In a chat with no project, also any open thread's, or an agent's own chat by its slug, id or chat:<id>, as status.threads gives it in to. On another machine <machine>/<id>, only of a thread you opened there."
        ),
      "threads" =>
        strs(
          "Many at once, each named as in thread. The answer lists what changed and what was left alone."
        )
    }

    for name <- @tidy, do: tool(name, @lifecycle[name], fields)
  end

  defp thread_tools do
    [
      tool(
        "thread.show_file",
        "Show #{Ontic.Identity.display_name()} files, or part of each, in their thread. Prefer this for long files or whenever they ask to see, show, print or output files; short inline quotes are fine. Ontic reads each file from disk and shows it at once as a code block at this point in your reply. You get back only how many files and lines they saw, never their text; do not repeat it. Up to #{@max_files} files a call, each at most #{format(@max_lines)} lines.",
        %{
          "files" =>
            objects(
              %{
                "path" =>
                  str(
                    "The file: an absolute path, one that starts with a tilde for your home folder, or one relative to your working folder."
                  ),
                "lines" => str("Which lines, such as 1-100, 40- or 12. Default: the whole file.")
              },
              "1 to #{@max_files} files, in the order to show them.",
              ["path"]
            ),
          "caption" => str("One optional sentence shown above the files.")
        },
        ["files"]
      ),
      tool(
        "thread.show_image",
        "Show #{Ontic.Identity.display_name()} an image from disk in this thread. Give its path and an optional caption. To name it later, write a Markdown link to the link you get back.",
        %{
          "path" => str("An image path, absolute or relative to your working folder."),
          "caption" => str("A short caption.")
        },
        ["path"]
      ),
      tool(
        "thread.show_part",
        "Show #{Ontic.Identity.display_name()} a part in the reply: a bar or line chart (kind chart), or an interactive HTML widget, layout or component preview (kind html). " <>
          "A chart takes its data directly or from a JSON file: at most four series and 64 KB; bar charts show the first 12 bars and tables show the first 20 rows. " <>
          "A widget is your own HTML, CSS and JavaScript, inline or from an .html file, in a sandboxed frame that loads nothing from the network: inline every style and script, and put images and fonts in data: URIs. " <>
          "The frame follows the body's height, so never size anything by the viewport's height (no 100vh); #{Ontic.Identity.display_name()} can switch it between the reply's width and a 390 px phone and between light and dark, so style both themes against [data-theme=dark] on the root, or set inherit_theme for Ontic's own colors as CSS variables. " <>
          "Set screenshot to get PNGs of the widget back in this result, the desktop width in light and the phone width in dark unless you name viewports and themes, and read them to check your design. Set draft to only check it: #{Ontic.Identity.display_name()} sees nothing until you call again without draft. To name the part later, write a Markdown link to the link you get back.",
        %{
          "kind" => enum(["chart", "html"], "The kind of part to show."),
          "spec" => spec_schema(),
          "screenshot" => bool("For html: send back PNGs of the widget."),
          "draft" =>
            bool(
              "For html: take the screenshots and show #{Ontic.Identity.display_name()} nothing. Default: false."
            ),
          "viewports" => %{
            "type" => "array",
            "items" => %{"type" => "string", "enum" => ["desktop", "phone"]},
            "description" => "For html screenshots: desktop (768 px), phone (390 px) or both."
          },
          "themes" => %{
            "type" => "array",
            "items" => %{"type" => "string", "enum" => ["light", "dark"]},
            "description" => "For html screenshots: light, dark or both."
          }
        },
        ["kind", "spec"]
      ),
      tool(
        "thread.group",
        "Group related threads under one name in #{Ontic.Identity.display_name()}'s rail and thread list, so they see work that belongs together as one collapsible tree. A thread is named by its key: a chat agent's slug, a project thread's id or a worker's ticket ref, or me for your own thread. A thread on another of #{Ontic.Identity.display_name()}'s machines is <machine>:<key>, with the key thread.open gave you, such as laptop:thread:<id>. A thread that machine does not list now joins with confirmed false, so check its key. A thread sits in one group at a time, so adding it to another moves it. Workers you start join your group by themselves. Helpers show under the thread that asked for them. Actions: create (name, optional threads), rename (group, name), add (group, threads), remove (threads), list, ungroup (group).",
        %{
          "action" =>
            enum(["create", "rename", "add", "remove", "list", "ungroup"], "What to do."),
          "group" => str("The group's id, or its name, for rename, add and ungroup."),
          "name" => str("The group's name, for create and rename. At most 80 characters."),
          "threads" =>
            strs(
              "Thread keys for create, add and remove; me is your own thread, and <machine>:<key> one on another machine."
            )
        },
        ["action"]
      ),
      tool(
        "thread.open",
        "Open a new thread on a project's PM, on this machine or another of #{Ontic.Identity.display_name()}'s, and send it a brief, so it starts working at once. It runs free when your own thread here does, and otherwise starts as its PM does. It asks first when yours does and #{Ontic.Identity.display_name()} set that what an asking agent starts asks too. Pick its harness, model and profile to run it on another harness than yours. The thread shows under yours in #{Ontic.Identity.display_name()}'s rail, so they see the threads you opened together. Name group only to put it in a group as well, or to make one of that name. You get back the thread's to, key and session id: write to it with messages.send and to, read it with conversations.read (with instance for another machine) and gather it with thread.group. A project is required; for a one-off check with no project, use helpers.ask.",
        %{
          "title" =>
            str("The thread's title, as #{Ontic.Identity.display_name()} reads it in their rail."),
          "brief" => str("What the thread should do. It reads this as its first message."),
          "project" => str("The project's slug on the machine it runs on."),
          "harness" => enum(["claude", "codex", "antigravity", "grok"], "Default: the PM's."),
          "model" => str("Default: the PM's model, or the harness's default."),
          "profile" => str("Default: the PM's profile."),
          "instance" =>
            str(
              "Another of #{Ontic.Identity.display_name()}'s machines to open it on, by its peers.json name. Default: the Host saved for the project's PM, else this one."
            ),
          "group" => str("A group's id or name to put it in, or the name for a new group.")
        }
        |> Map.merge(Crossing.argument()),
        ["title", "brief", "project"]
      ),
      tool(
        "thread.propose_project",
        "Ask #{Ontic.Identity.display_name()} to move this thread into one of their projects, when the chat turns into work on it. They see a card in the thread and answer there; on yes the thread moves into the project, with its PM, its context and, for a repo project, a new worktree of its own. Only a thread with no project can ask, and a new ask replaces the last one. Wait for their answer before you work in the project's repo.",
        %{
          "project" => str("The project's slug."),
          "reason" =>
            str(
              "One sentence on why the thread belongs there, at most #{Ontic.Threads.Move.reason_max()} characters."
            )
        },
        ["project", "reason"]
      )
    ]
  end

  # The chart's and the widget's fields in one flat object, because every
  # harness takes a flat schema (no anyOf); Ontic.Parts checks each kind's.
  defp spec_schema do
    chart = Chart.schema()
    html = Ontic.Parts.Html.schema()

    %{
      "type" => "object",
      "description" =>
        "For a chart: mark, title, data and encoding. For html: title and either html or path, with optional inherit_theme, height and viewport.",
      "properties" => Map.merge(chart["properties"], html["properties"]),
      "required" => ["title"],
      "additionalProperties" => false
    }
  end

  @impl Ontic.Tools
  def call(name, _args, %Context{session: %{kind: :helper}}) when is_map_key(@lifecycle, name),
    do: {:error, "A helper cannot manage threads."}

  def call(name, args, ctx) when name in @tidy do
    case {Schema.optional(args, "thread"), Schema.strings(args, "threads") || []} do
      {nil, []} ->
        {:error, "Name a thread in thread, or many in threads."}

      {key, []} ->
        with {:here, key} <- one_there(ctx, name, key, args), do: Tidy.one(ctx, name, key)

      {key, keys} ->
        tidy(ctx, name, List.wrap(key) ++ Enum.map(keys, &String.trim/1), args)
    end
  end

  def call(name, args, ctx) when is_map_key(@lifecycle, name) do
    with {:ok, key} <- Schema.required(args, "thread"),
         :ok <- if(name == "thread.rename", do: Lifecycle.one_line(args["title"]), else: :ok),
         {:here, key} <- one_there(ctx, name, key, args) do
      Lifecycle.run(ctx, name, key, args)
    end
  end

  def call("thread.show_file", args, ctx) do
    with {:ok, items} <- items(args["files"]) do
      base = {workdir(ctx.session), repo_dir(ctx)}
      {results, _roots} = Enum.map_reduce(items, %{}, &show(&1, base, &2))
      shown = for {:ok, file} <- results, do: file
      errors = for {:error, line} <- results, do: line
      lines = Enum.sum(Enum.map(shown, &(&1.to - &1.from + 1)))

      answer = %{
        shown: summary(length(shown), lines),
        files: Enum.map(shown, &%{path: &1.path, name: &1.name, lines: "#{&1.from}-#{&1.to}"})
      }

      {:ok, if(errors == [], do: answer, else: Map.put(answer, :errors, errors))}
    end
  end

  def call("thread.show_image", args, ctx) do
    with {:ok, image} <- image(ctx.session, args["path"]) do
      # copy: agent
      {:ok,
       %{
         shown: "Shown to #{Ontic.Identity.display_name()}. Do not describe the image again.",
         image: Map.delete(image, :path),
         link: Attachments.href(image),
         caption: if(is_binary(args["caption"]), do: String.slice(args["caption"], 0, 500))
       }}
    end
  end

  def call("thread.show_part", args, ctx) do
    with {:ok, part} <- Parts.validate(args, workdir: workdir(ctx.session)) do
      # MCP does not carry the harness's tool-use id.
      ref = "p-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      {:ok, shown_part(part, ref)}
    end
  end

  def call("thread.group", args, ctx), do: group(args["action"], args, ctx)

  def call("thread.propose_project", args, ctx) do
    thread = Ontic.Threads.get(ctx.session.thread_id)

    with {:ok, item} <-
           Ontic.Threads.Move.propose(ctx.actor, thread, args["project"], args["reason"]) do
      # copy: agent
      {:ok,
       %{
         proposal_id: item.id,
         asked:
           "Asked #{Ontic.Identity.display_name()}. Wait for their answer before working in the repo."
       }}
    end
  end

  def call("thread.open", args, ctx) do
    case Schema.optional(args, "instance") do
      nil ->
        open_unnamed(args, ctx)

      instance ->
        if instance == Ontic.Instances.name(),
          do: open_here(args, ctx),
          else: with({:unsure, why} <- open_there(instance, args, ctx), do: {:error, why})
    end
  end

  @doc """
  Copies an image from a session path using the same secret rule as show_file. A work thread
  copies nothing personal (`Ontic.Messages.Files.closed?/2`).
  """
  def image(session, given) do
    with true <- is_binary(given) and given != "",
         path when is_binary(path) <- resolve(given, workdir(session)),
         :ok <- not_secret(path),
         {:ok, real} <- real(path),
         :ok <- not_secret(real),
         false <- Messages.Files.closed?(session, path),
         {:ok, _stat} <- stat(real),
         {:ok, bytes} <- picture(real),
         {:ok, ref} <- Attachments.put(Attachments.scope(session), bytes, Path.basename(path)) do
      {:ok, ref}
    else
      {:error, reason} ->
        {:error, if(is_binary(reason), do: reason, else: Attachments.message(reason))}

      true ->
        {:error, "it is personal, and this session works in work."}

      _ ->
        {:error, "Give the path to an image."}
    end
  end

  @doc """
  The text of the file that `given` names for `session`, of at most `most` bytes, by the same
  rules as show_file, or why not, in words.
  """
  @spec text(map(), String.t(), pos_integer()) :: {:ok, String.t()} | {:error, String.t()}
  def text(session, given, most) do
    case resolve(given, workdir(session)) do
      nil -> {:error, "give an absolute path, since this session has no working folder."}
      path -> with {:ok, _real, content} <- content(path, most), do: {:ok, content}
    end
  end

  defp picture(path) do
    case Disk.read_bounded(path, Attachments.max_bytes()) do
      {:ok, bytes} ->
        {:ok, bytes}

      {:error, :too_large} ->
        {:error, "This image is over 8 MB. Save a smaller copy and show that."}

      {:error, why} ->
        {:error, disk(why)}
    end
  end

  # What the machine that `key` names answered, or the key of a thread here.
  defp one_there(ctx, action, key, args) do
    case There.split([key]) do
      {[key], _none} ->
        {:here, key}

      {[], there} ->
        [{instance, keys}] = Map.to_list(there)

        case There.change(ctx, action, instance, keys, args) do
          {:ok, %{done: [row | _]}} -> {:ok, Map.delete(row, "thread")}
          {:ok, %{left_alone: [%{"why" => why} | _]}} -> {:error, why}
          {:ok, _none} -> {:error, "#{instance} gave no answer that Ontic could read."}
          {:error, why} -> {:error, why}
        end
    end
  end

  # One call for each machine. One that does not answer never stops the rest.
  defp tidy(ctx, action, keys, args) do
    done_as = if action == "thread.settle", do: :settled, else: :unsettled
    {here, there} = There.split(keys)
    {:ok, %{left_alone: left} = answer} = Tidy.many(ctx, action, here)

    answers =
      for {instance, keys} <- there do
        case There.change(ctx, action, instance, keys, args) do
          {:ok, %{done: done, left_alone: left}} ->
            {Enum.map(done, &Map.take(&1, ~w(thread title note))), left}

          {:error, why} ->
            {[], for(key <- keys, do: %{thread: instance <> "/" <> key, why: why})}
        end
      end

    {:ok,
     %{
       done_as => answer[done_as] ++ Enum.flat_map(answers, &elem(&1, 0)),
       left_alone: left ++ Enum.flat_map(answers, &elem(&1, 1))
     }}
  end

  defp shown_part(%{kind: :chart} = chart, ref) do
    series = length(chart.series)
    points = length(chart.points)

    # copy: agent
    shown =
      "Shown to #{Ontic.Identity.display_name()} as #{ref}: a chart, #{series} series, #{points} points. Do not describe what it shows."

    %{
      shown: shown <> cap_notices(chart, points),
      part_ref: ref,
      link: link(ref),
      source: chart.source
    }
  end

  # A draft shows nothing, so it carries no part_ref for the thread to draw.
  # Screenshots ride as base64 for the MCP controller to send as image
  # blocks; they never reach the thread's JSON.
  defp shown_part(%{kind: :html} = widget, ref) do
    {screenshots, notes} = screenshots(widget)

    # copy: agent
    shown =
      if widget.draft?,
        do:
          "Draft only: #{Ontic.Identity.display_name()} sees nothing. Call again without draft to show it.",
        else:
          "Shown to #{Ontic.Identity.display_name()} as #{ref}: a widget, #{widget.title}. Do not describe what it shows."

    %{shown: shown <> notes, source: widget.source}
    |> then(&if(widget.draft?, do: &1, else: Map.merge(&1, %{part_ref: ref, link: link(ref)})))
    |> then(&if(screenshots == [], do: &1, else: Map.put(&1, :screenshots, screenshots)))
  end

  defp link(ref), do: "/artifacts?item=" <> ref

  defp screenshots(%{shots: []}), do: {[], ""}

  defp screenshots(widget) do
    snap = Ontic.Env.get(:part_snap, Ontic.Parts.Snap)

    results =
      widget.shots
      |> Task.async_stream(
        fn {viewport, theme} ->
          doc = Ontic.Parts.Html.document(widget, theme: theme, snap: true)
          {viewport, theme, snap.capture(doc, width: Parts.width(viewport), dpr: 1, theme: theme)}
        end,
        max_concurrency: 2,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    shots =
      for {viewport, theme, {:ok, png}} <- results,
          do: %{
            viewport: viewport,
            theme: theme,
            width: Parts.width(viewport),
            png: Base.encode64(png)
          }

    # copy: agent
    taken =
      case shots do
        [] ->
          ""

        _ ->
          " Screenshots attached: " <>
            Enum.map_join(shots, ", ", &"#{&1.width} px #{&1.theme}") <> "."
      end

    # copy: agent
    missed =
      for {viewport, theme, {:error, reason}} <- results,
          do:
            " Could not take the #{Parts.width(viewport)} px #{theme} screenshot: #{snap_reason(reason)}"

    {shots, taken <> Enum.join(missed)}
  end

  # copy: agent
  defp snap_reason(:no_browser), do: "no headless Chromium on this machine."
  # copy: agent
  defp snap_reason(:busy), do: "two captures are already running; try again."
  # copy: agent
  defp snap_reason(:timeout), do: "the widget did not settle within 8 seconds."
  # copy: agent
  defp snap_reason(_reason), do: "the browser failed."

  defp cap_notices(chart, points) do
    bars = if chart.mark == "bar", do: length(Chart.bars(chart)), else: points
    rows = length(Chart.table_rows(chart))

    bar_notice =
      if bars < points, do: " Chart shows the first #{bars} of #{points} bars.", else: ""

    table_notice =
      if rows < points, do: " Table shows the first #{rows} of #{points} rows.", else: ""

    bar_notice <> table_notice
  end

  defp summary(0, _lines), do: "Nothing was shown to #{Ontic.Identity.display_name()}."

  defp summary(files, lines),
    do:
      "Shown to #{Ontic.Identity.display_name()}: #{files} #{plural(files, "file")}, #{format(lines)} #{plural(lines, "line")}. Do not repeat their text."

  defp items(list) when is_list(list) and list != [] and length(list) <= @max_files do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case item(item) do
        {:ok, item} -> {:cont, {:ok, acc ++ [item]}}
        error -> {:halt, error}
      end
    end)
  end

  defp items(_list),
    do: {:error, "files needs 1 to #{@max_files} files, each {path, lines}."}

  defp item(%{} = item) do
    case optional(item, "path") do
      nil -> {:error, "Each file needs a path."}
      path -> {:ok, %{path: path, lines: optional(item, "lines")}}
    end
  end

  defp item(path) when is_binary(path) and path != "", do: {:ok, %{path: path, lines: nil}}
  defp item(_item), do: {:error, "Each file needs a path."}

  # The folder a relative path starts from: the session's cwd, else its
  # worktree.
  @doc false
  def workdir(session), do: absolute(session.cwd) || absolute(session.worktree)

  defp absolute("/" <> _ = path), do: path
  defp absolute(_path), do: nil

  # A repo project's checkout, where a relative path falls back to when the
  # session's own folder has no such file, if the scope may read it.
  defp repo_dir(%{session: %{project_id: id}, scope: scope}) when is_binary(id) do
    case Ontic.Repo.get(Ontic.Projects.Project, id) do
      %{repo_key: key, workdir: "/" <> _ = workdir} when is_binary(key) ->
        dir = Path.expand(workdir)
        if Ontic.Bw.allow_path(dir, scope) == :ok, do: dir

      _ ->
        nil
    end
  end

  defp repo_dir(_ctx), do: nil

  defp resolve_in(given, {base, nil}), do: resolve(given, base)

  defp resolve_in(given, {base, repo}) do
    path = resolve(given, base)

    cond do
      Path.type(Paths.expand_home(given, Paths.home())) == :absolute -> path
      path && match?({:ok, _}, Disk.stat(path)) -> path
      true -> resolve(given, repo)
    end
  end

  defp show(%{path: given, lines: lines}, base, roots) do
    case resolve_in(given, base) do
      nil ->
        {{:error, "#{given}: give an absolute path, since this session has no working folder."},
         roots}

      path ->
        {root, roots} = repo_root(Path.dirname(path), roots)
        name = display(path, root)

        result =
          with {:ok, real, all} <- load(path),
               {:ok, from, to} <- range(lines, length(all)) do
            {:ok,
             %{path: real, name: Ontic.Shared.display_name(real) || name, from: from, to: to}}
          else
            {:error, why} -> {:error, "#{name}: #{why}"}
          end

        {result, roots}
    end
  end

  @doc false
  def resolve(path, base) do
    path = Paths.expand_home(path, Paths.home())

    cond do
      Path.type(path) == :absolute -> Path.expand(path)
      base -> Path.expand(path, base)
      true -> nil
    end
  end

  @doc """
  Lines `from` to `to` of the file at `path`, read where it lies:
  `{:ok, %{lines, from, to, total}}`, with `to` stopping at the end, or
  `{:error, why}` in words for a file Ontic does not show or cannot read.
  """
  @spec excerpt(Path.t(), pos_integer(), pos_integer()) ::
          {:ok,
           %{lines: [String.t()], from: pos_integer(), to: pos_integer(), total: pos_integer()}}
          | {:error, String.t()}
  def excerpt(path, from, to) do
    with {:ok, _real, all} <- load(path) do
      total = length(all)

      if from > total,
        do: {:error, "it has #{format(total)} #{plural(total, "line")} now."},
        else:
          {:ok,
           %{
             lines: Enum.slice(all, (from - 1)..(min(to, total) - 1)//1),
             from: from,
             to: min(to, total),
             total: total
           }}
    end
  end

  # The file's real path and its lines, once it passes every rule.
  defp load(path),
    do: with({:ok, real, content} <- content(path, @max_bytes), do: {:ok, real, split(content)})

  defp content(path, most) do
    with :ok <- not_secret(path),
         {:ok, real} <- real(path),
         :ok <- not_secret(real),
         {:ok, %File.Stat{type: :regular, size: size}} <- stat(real),
         :ok <- small(size, most),
         {:ok, content} <- read(real, most),
         :ok <- text(content) do
      {:ok, real, content}
    end
  end

  defp not_secret(path) do
    if secret?(path),
      do: {:error, "it can hold secrets, so Ontic does not show it."},
      else: :ok
  end

  defp real(path) do
    case Files.realpath(path) do
      {:ok, real} -> {:ok, real}
      {:error, why} -> {:error, disk(why)}
    end
  end

  defp stat(path) do
    case Disk.stat(path) do
      {:ok, %File.Stat{type: :regular}} = ok -> ok
      {:ok, %File.Stat{type: :directory}} -> {:error, "it is a folder, not a file."}
      {:ok, _other} -> {:error, "it is not a regular file."}
      {:error, why} -> {:error, disk(why)}
    end
  end

  defp small(size, most) when size <= most, do: :ok

  defp small(size, most),
    do:
      {:error,
       "it is #{Float.round(size / 1_000_000, 1)} MB, over the #{most / 1_000_000} MB Ontic shows here."}

  # It can have grown since its size was read.
  defp read(path, most) do
    case Disk.read_bounded(path, most) do
      {:ok, content} -> {:ok, content}
      {:error, :too_large} -> small(most + 1, most)
      {:error, why} -> {:error, disk(why)}
    end
  end

  defp text(""), do: {:error, "it is empty."}

  defp text(content) do
    if String.valid?(content) and not String.contains?(content, <<0>>),
      do: :ok,
      else: {:error, "it is not a text file."}
  end

  defp disk(:enoent), do: "no such file."
  defp disk(why), do: Disk.format_error(why) |> String.trim_trailing(".") |> Kernel.<>(".")

  defp split(content) do
    lines = String.split(content, ~r/\r?\n/)
    if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines
  end

  @range ~r/\A\s*(\d+)\s*(?:(?:-|–|\.\.|:)\s*(\d*)\s*)?\z/u

  defp range(nil, total), do: capped(1, total)

  defp range(lines, total) do
    case Regex.run(@range, lines, capture: :all_but_first) do
      [from] ->
        from = String.to_integer(from)
        within(from, from, total, lines)

      [from, ""] ->
        within(String.to_integer(from), total, total, lines)

      [from, to] ->
        within(String.to_integer(from), String.to_integer(to), total, lines)

      nil ->
        {:error, "lines #{inspect(lines)} is not a range such as 1-100."}
    end
  end

  defp within(from, to, total, lines) do
    cond do
      from < 1 or to < from ->
        {:error, "lines #{lines} is not a range such as 1-100."}

      from > total ->
        {:error,
         "lines #{lines} start past its end; it has #{format(total)} #{plural(total, "line")}."}

      true ->
        capped(from, min(to, total))
    end
  end

  defp capped(from, to) do
    if to - from + 1 > @max_lines,
      do:
        {:error,
         "that is #{format(to - from + 1)} lines; show at most #{format(@max_lines)} at a time with lines."},
      else: {:ok, from, to}
  end

  ## How a path reads

  # The git work tree a folder sits in, found by walking up to the first
  # .git (a folder, or a file in a linked worktree), and remembered for the
  # call's other files.
  defp repo_root(dir, roots) do
    case Map.fetch(roots, dir) do
      {:ok, root} ->
        {root, roots}

      :error ->
        {root, roots} =
          cond do
            match?({:ok, _stat}, Disk.stat(Path.join(dir, ".git"))) -> {dir, roots}
            Path.dirname(dir) == dir -> {nil, roots}
            true -> repo_root(Path.dirname(dir), roots)
          end

        {root, Map.put(roots, dir, root)}
    end
  end

  defp display(path, nil), do: path
  defp display(path, root), do: Path.relative_to(path, root)

  ## Secrets

  @secret_dirs ~w(.ssh .gnupg .aws .kube .docker .password-store)
  @secret_config ~w(ontic mcpd op gh gcloud)
  @secret_names ~w(.env .envrc .netrc .pgpass .npmrc .pypirc id_rsa id_dsa id_ecdsa id_ed25519
                   credentials credentials.json oauth_creds.json auth.json token client.token
                   admin.token mcp-servers.json kubeconfig)
  @env_templates ~w(example sample template dist tpl defaults)
  @secret_exts ~w(.pem .key .p12 .pfx .jks .keystore .kdbx .tfstate .gpg .asc)
  # The fleet's SSH tunnel sockets (Ontic.Fleet.Transport.SshTunnel), which
  # reach a peer's agent endpoint.
  @tunnel_roots ["/tmp/ontic-", "/private/tmp/ontic-"]

  @doc """
  Whether a path can hold secrets, so the thread never shows it: anything
  under Ontic's config folder (as configured or where a link leads) or any
  .config/ontic, mcpd's, 1Password's, gh's or gcloud's config, or an ssh,
  gnupg, aws, kube or docker folder; the fleet's tunnel sockets under
  /tmp/ontic-<uid>; a `.env` file other than a template
  (`.env.example`); keys, certificates and keystores; credential and
  token files by name, with those of Claude and Codex; and the environment
  of a program under /proc. It compares in lower case, since a Mac disk
  ignores case: .SSH/config there is .ssh/config.
  """
  @spec secret?(Path.t()) :: boolean()
  def secret?(path) do
    path = path |> Path.expand() |> String.downcase()

    secret_name?(path) or
      Enum.any?(config_roots(), &(path == &1 or String.starts_with?(path, &1 <> "/")))
  end

  @doc "Name checks only, before a preview requests the full real-path check."
  def secret_name?(path) do
    path = String.downcase(path)
    parts = Path.split(path)
    base = List.last(parts)

    Enum.any?([
      String.starts_with?(path, @tunnel_roots),
      config_dir?(parts),
      Enum.any?(parts, &(&1 in @secret_dirs)),
      base in @secret_names,
      env?(base),
      agent_login?(parts, base),
      match?(["/", "proc" | _], parts) and base == "environ",
      Path.extname(base) in @secret_exts,
      String.contains?(base, ".tfstate")
    ])
  end

  # Ontic's config folder as configured and where it really lies, so a
  # real path through a link (/var is /private/var on a Mac) still matches.
  defp config_roots do
    config = Paths.config_dir()

    real =
      case Files.realpath(config) do
        {:ok, real} -> real
        {:error, _why} -> config
      end

    Enum.uniq([String.downcase(config), String.downcase(real)])
  end

  defp config_dir?(parts) do
    parts
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [dir, name] -> dir == ".config" and name in @secret_config end)
  end

  # The settings of both programs can hold a token of an MCP server.
  defp agent_login?(_parts, ".claude.json" <> _copy), do: true
  defp agent_login?(_parts, ".credentials.json"), do: true

  defp agent_login?(parts, "config.toml"),
    do: match?([".codex" <> _ | _], parts |> Enum.reverse() |> tl())

  defp agent_login?(_parts, _base), do: false

  defp env?(".env" <> rest) when rest != "" do
    case String.split(rest, ".", trim: true) do
      [] -> true
      parts -> List.last(parts) not in @env_templates
    end
  end

  defp env?(_base), do: false

  ## Languages

  @languages %{
    ".ex" => "elixir",
    ".exs" => "elixir",
    ".heex" => "heex",
    ".eex" => "eex",
    ".erl" => "erlang",
    ".hrl" => "erlang",
    ".js" => "javascript",
    ".mjs" => "javascript",
    ".cjs" => "javascript",
    ".jsx" => "jsx",
    ".ts" => "typescript",
    ".tsx" => "tsx",
    ".py" => "python",
    ".rb" => "ruby",
    ".go" => "go",
    ".rs" => "rust",
    ".java" => "java",
    ".kt" => "kotlin",
    ".swift" => "swift",
    ".c" => "c",
    ".h" => "c",
    ".cpp" => "cpp",
    ".hpp" => "cpp",
    ".cs" => "csharp",
    ".php" => "php",
    ".sh" => "shell",
    ".bash" => "shell",
    ".zsh" => "shell",
    ".fish" => "fish",
    ".sql" => "sql",
    ".json" => "json",
    ".jsonl" => "json",
    ".yml" => "yaml",
    ".yaml" => "yaml",
    ".toml" => "toml",
    ".xml" => "xml",
    ".html" => "html",
    ".css" => "css",
    ".scss" => "scss",
    ".md" => "markdown",
    ".lua" => "lua",
    ".tf" => "hcl",
    ".nix" => "nix",
    ".graphql" => "graphql",
    ".proto" => "protobuf",
    ".diff" => "diff",
    ".patch" => "diff"
  }

  @names %{
    "Makefile" => "make",
    "Dockerfile" => "dockerfile",
    "mix.lock" => "elixir",
    "Gemfile" => "ruby"
  }

  @doc "The language a file's extension or name says, such as elixir for .ex, or nil."
  @spec language(Path.t()) :: String.t() | nil
  def language(path) do
    base = Path.basename(path)
    Map.get(@names, base) || Map.get(@languages, String.downcase(Path.extname(base)))
  end

  ## thread.open (ontic.tools.thread_open). A brief leaving a personal
  ## project requires its own approval before any thread starts.

  # Nobody named a machine, so the Host of the project's PM is asked first
  # (ontic.agents.host). A refusal opens it here. No answer does not, since it may run there.
  defp open_unnamed(args, ctx) do
    case host(args, ctx) do
      {:there, host, slug} ->
        case open_there(host, %{args | "project" => slug}, ctx) do
          {:unsure, why} ->
            {:error,
             "#{why} The thread may have opened on #{host}, so none was opened here. Look with status_threads(instance: \"#{host}\") before you open it again."}

          {:error, why} ->
            args |> open_here(ctx) |> here_since(why)

          {:ok, %{message: message} = answer} ->
            {:ok, %{answer | message: "#{message} #{host} is the Host saved for its PM."}}
        end

      {:here, why} ->
        args |> open_here(ctx) |> here_since(why)
    end
  end

  # What crosses between work and personal asks here, on the machine its owner agreed on.
  defp host(args, ctx) do
    own = domain(ctx)

    with "" <> _ = slug <- Schema.optional(args, "project"),
         %{domain: ^own} = project <- Ontic.Projects.get_by_slug(String.trim(slug), as: :owner),
         {:there, host, {:project, there, _domain}} <-
           project |> Host.talks() |> Host.find(project, :agent) do
      {:there, host, there}
    else
      {:here, why} -> {:here, why}
      _none_or_crossing -> {:here, nil}
    end
  end

  defp here_since({:ok, %{message: message} = answer}, "" <> _ = why),
    do: {:ok, %{answer | message: "#{message} #{Host.said(why)}"}}

  defp here_since(answer, _why), do: answer

  defp open_here(args, ctx) do
    from = %{session_id: ctx.session.id, session: ctx.session, domain: domain(ctx)}

    result =
      Open.open(from, args, fn project ->
        # A session's own project is open to it on any login.
        if project.id == Messages.personal_project(ctx.session),
          do: :ok,
          else: crossing(ctx, project.domain, args, nil)
      end)

    opened(result, nil, args, ctx)
  end

  defp open_there(instance, args, ctx) do
    with {:ok, peer} <- AgentRpc.peer(instance),
         :ok <- if(AskFirst.keeps?(ctx.session), do: AskFirst.there(peer.name), else: :ok),
         {:ok, key} <- first_key(args, ctx, peer) do
      if key == :personal and Messages.personal_sender?(ctx.session) and
           :work in peer.allowed_domains do
        # Choose the right approval before sending the title or brief.
        probe = %{"project" => args["project"], "domain_only" => true}

        case AgentRpc.request(peer, key, :post, "/threads", probe, sender(ctx)) do
          {:cross_domain, target} -> open_with(peer, target, args, ctx, false)
          {:error, _} = error -> error
          _ -> {:error, "The peer did not confirm the project's domain."}
        end
      else
        open_with(peer, key, args, ctx, true)
      end
    end
  end

  # The key of the other domain is for a thread whose owner agreed to cross.
  defp first_key(args, ctx, peer) do
    if domain(ctx) in peer.allowed_domains do
      {:ok, domain(ctx)}
    else
      key = hd(peer.allowed_domains)
      with :ok <- crossing(ctx, key, args, peer.name), do: {:ok, key}
    end
  end

  defp open_with(peer, key, args, ctx, again?) do
    params =
      for name <- ~w(title brief project harness model profile),
          value = Schema.optional(args, name),
          into: %{
            "idempotency_key" => idempotency_key(ctx, args),
            "opener" => Ontic.Threads.Starter.key(ctx.session.id)
          },
          do: {name, value}

    params = Context.with_account(params, ctx, peer)
    params = if AskFirst.keeps?(ctx.session), do: Map.put(params, "ask", true), else: params

    result =
      with :ok <- crossing(ctx, key, args, peer.name) do
        # Not into the idempotency key: what is remembered changes, the start does not.
        params = Map.replace_lazy(params, "brief", &LinkedBrief.add(&1, params, peer, key))
        AgentRpc.ask(peer, key, :post, "/threads", params, sender(ctx))
      end

    case result do
      {:cross_domain, other} ->
        if again? and other in peer.allowed_domains,
          do: open_with(peer, other, args, ctx, false),
          else:
            {:error,
             "#{args["project"]} on #{peer.name} is a #{other} project, which this machine does not share with it."}

      other ->
        opened(other, peer.name, args, ctx)
    end
  end

  # One key per caller and request, so a retry of the same call opens one thread, and the same
  # brief for another model opens its own.
  defp idempotency_key(ctx, args) do
    names = ~w(title brief project instance harness model profile)
    asked = Jason.encode!(for name <- names, do: Schema.optional(args, name))
    hash = :crypto.hash(:sha256, ctx.session.id <> "\n" <> asked)
    Base.url_encode64(hash, padding: false)
  end

  defp opened({kind, _why} = error, _instance, _args, _ctx) when kind in [:error, :unsure],
    do: error

  defp opened({:ok, thread}, instance, args, ctx) do
    thread = Map.new(thread, fn {k, v} -> {to_string(k), v} end)

    {target, key, to} =
      case instance do
        nil ->
          {{:thread, thread["thread_id"]}, thread["key"], thread["thread_id"]}

        name ->
          {{:peer, name, thread["key"]}, name <> ":" <> thread["key"],
           name <> "/" <> String.replace_prefix(thread["key"], "thread:", "")}
      end

    # The tree shows it under its opener, so only a named group is made.
    group =
      with name when is_binary(name) <- Schema.optional(args, "group"),
           {:ok, group} <- ThreadGroups.gather(ctx.session, target, name) do
        group
      else
        _none -> nil
      end

    where = if instance, do: " on #{instance}", else: ""

    # copy: agent
    message =
      "Opened #{thread["title"]} in #{thread["project"]}#{where}. It is working on your brief now." <>
        if(thread["login"], do: " It runs on #{thread["login"]}.", else: "") <>
        if(group, do: " It sits in the group #{group.name}.", else: "")

    {:ok,
     %{
       message: message,
       thread: %{
         key: key,
         to: to,
         session: thread["session_id"],
         title: thread["title"],
         project: thread["project"],
         harness: thread["harness"],
         model: thread["model"],
         login: thread["login"],
         instance: instance
       },
       group: group
     }}
  end

  defp crossing(ctx, domain, args, machine) do
    where = if machine, do: " on #{machine}", else: ""
    Crossing.check(ctx.session, domain, "#{args["project"]}#{where} is a #{domain} project")
  end

  defp domain(ctx), do: if(Context.work?(ctx), do: :work, else: :personal)

  defp sender(ctx), do: %{agent: ctx.agent.slug || ctx.agent.id, session_id: ctx.session.id}

  ## thread.group (ontic.tools.thread_group): metadata only, so it takes no
  ## hold and no domain fence. A work session neither lists nor adds a
  ## personal thread (`Ontic.Tools.Visible`'s rule for the threads' domains).

  defp group("list", _args, ctx), do: {:ok, %{groups: groups(ctx)}}

  defp group("create", args, ctx) do
    with {:ok, name} <- Schema.required(args, "name") do
      {targets, errors} = joining(Schema.strings(args, "threads") || [], ctx)

      case ThreadGroups.create(name, targets) do
        {:ok, group} -> answer(group.id, "Made the group #{group.name}.", errors, ctx, targets)
        {:error, reason} -> {:error, group_error(reason)}
      end
    end
  end

  defp group("rename", args, ctx) do
    with {:ok, id} <- find_group(args, ctx),
         {:ok, name} <- Schema.required(args, "name") do
      case ThreadGroups.rename(id, name) do
        {:ok, group} -> answer(group.id, "Renamed the group to #{group.name}.", [], ctx)
        {:error, reason} -> {:error, group_error(reason)}
      end
    end
  end

  defp group("add", args, ctx) do
    with {:ok, id} <- find_group(args, ctx),
         {:ok, keys} <- keys(args) do
      {targets, errors} = joining(keys, ctx)
      added = for t <- targets, match?({:ok, _}, ThreadGroups.put_member(id, t)), do: t
      said = "Added #{length(added)} #{plural(length(added), "thread")}."
      answer(id, said, errors, ctx, added)
    end
  end

  defp group("remove", args, ctx) do
    with {:ok, keys} <- keys(args) do
      {targets, errors} = targets(keys, ctx)
      left = Enum.count(targets, &ThreadGroups.remove_member/1)

      {:ok,
       with_errors(
         %{message: "Took #{left} #{plural(left, "thread")} out of their group."},
         errors
       )}
    end
  end

  defp group("ungroup", args, ctx) do
    with {:ok, id} <- find_group(args, ctx) do
      :ok = ThreadGroups.ungroup(id)
      {:ok, %{message: "Ungrouped. Its threads show on their own again."}}
    end
  end

  defp group(_action, _args, _ctx),
    do: {:error, "action must be create, rename, add, remove, list or ungroup."}

  defp keys(args) do
    case Schema.strings(args, "threads") do
      [_ | _] = keys -> {:ok, keys}
      _none -> {:error, "threads is required."}
    end
  end

  defp groups(ctx) do
    groups = ThreadGroups.list(work: Context.work?(ctx))
    remote? = Enum.any?(groups, fn group -> Enum.any?(group.members, &(&1.kind == :remote)) end)

    listed =
      if remote?, do: ThreadGroups.listed_there(work: Context.work?(ctx)), else: MapSet.new()

    Enum.map(groups, &shown_group(&1, listed))
  end

  defp shown_group(group, listed),
    do: %{
      id: group.id,
      name: group.name,
      threads: Enum.map(group.members, &shown_member(&1, listed))
    }

  defp shown_member(member, listed) do
    shown = %{key: member.key, name: member.label}

    if member.kind == :remote and member.key not in listed,
      do: Map.put(shown, :confirmed, false),
      else: shown
  end

  defp answer(id, message, errors, ctx, joined \\ []) do
    group = Enum.find(groups(ctx), &(&1.id == id))
    said = %{message: message, group: group}
    asked = for {:peer, machine, key} <- joined, do: "#{machine}:#{key}"

    said =
      case for %{confirmed: false, key: key} <- (group && group.threads) || [],
               key in asked,
               do: key do
        [] -> said
        keys -> Map.put(said, :note, unconfirmed(keys))
      end

    {:ok, with_errors(said, errors)}
  end

  # A thread that was put away, or opened a moment ago, is not listed either, so it is kept.
  defp unconfirmed(keys) do
    "Not confirmed: #{Enum.join(keys, ", ")}. The linked machine lists no such thread now. " <>
      "Check the key. The group shows the thread once that machine lists it."
  end

  defp with_errors(answer, []), do: answer
  defp with_errors(answer, errors), do: Map.put(answer, :errors, errors)

  # The threads that can join a group. One on another machine needs a link to that machine.
  defp joining(keys, ctx) do
    {targets, errors} = targets(keys, ctx)
    machines = linked_machines(ctx)
    strange = for {:peer, name, _key} = target <- targets, name not in machines, do: target

    {targets -- strange,
     errors ++
       for(
         {:peer, name, key} <- strange,
         do: "#{name}:#{key}: no linked machine is called #{name}."
       )}
  end

  defp linked_machines(ctx) do
    work? = Context.work?(ctx)

    for peer <- Ontic.Instances.peer_statuses(),
        not work? or :work in peer.allowed_domains,
        do: peer.name
  end

  defp targets(keys, ctx) do
    keys
    |> Enum.map(&target(String.trim(&1), ctx))
    |> Enum.reduce({[], []}, fn
      {:ok, target}, {targets, errors} -> {[target | targets], errors}
      {:error, line}, {targets, errors} -> {targets, [line | errors]}
    end)
    |> then(fn {targets, errors} -> {Enum.reverse(targets), Enum.reverse(errors)} end)
  end

  defp target("me", ctx) do
    case ThreadGroups.target_of(ctx.session) do
      nil -> {:error, "me: your session has no thread of its own."}
      target -> visible(target, "me", ctx)
    end
  end

  defp target(key, ctx) do
    case ThreadGroups.resolve(key) do
      {:ok, target} -> visible(target, key, ctx)
      {:error, :helper} -> {:error, "#{key}: a helper shows under the thread that asked for it."}
      {:error, :unknown} -> unknown(key)
    end
  end

  defp visible(target, key, ctx) do
    if Context.work?(ctx) and ThreadGroups.domain(target) == :personal,
      do: unknown(key),
      else: {:ok, target}
  end

  defp unknown(key),
    do:
      {:error,
       "#{key}: no thread has that key. Use a chat agent's slug, a project thread's id, a worker's ticket ref, or <machine>:<key> for a thread on another machine."}

  defp find_group(args, ctx) do
    with {:ok, given} <- Schema.required(args, "group") do
      case ThreadGroups.get(given) do
        %{id: id} ->
          {:ok, id}

        nil ->
          case Enum.filter(groups(ctx), &(String.downcase(&1.name) == String.downcase(given))) do
            [%{id: id}] ->
              {:ok, id}

            [] ->
              {:error, "No group is named #{given}. thread.group list shows the groups."}

            _many ->
              {:error,
               "More than one group is named #{given}. Give its id from thread.group list."}
          end
      end
    end
  end

  defp group_error(:not_found), do: "That group is gone. thread.group list shows the groups."

  defp group_error(%Ecto.Changeset{}),
    do: "A group's name needs 1 to #{ThreadGroups.Group.name_max()} characters."

  defp group_error(_reason), do: "The group did not change. Try again."

  defp plural(1, word), do: word
  defp plural(_n, word), do: word <> "s"

  # 2000 reads 2,000.
  defp format(n) when n >= 1000, do: "#{format(div(n, 1000))},#{pad(rem(n, 1000))}"
  defp format(n), do: Integer.to_string(n)

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(3, "0")
end
