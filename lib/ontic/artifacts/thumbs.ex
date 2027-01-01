defmodule Ontic.Artifacts.Thumbs do
  @moduledoc """
  Small pictures of artifacts for the /artifacts page (ontic.artifacts.thumbs):
  an HTML page, an Exoterm page, a widget, a chart, a note, or a large image drawn
  smaller.

  `find/4` answers the pictures that are ready and queues the others, for the tiles a page
  shows. The rest are drawn before anybody looks: a round a minute after the start and every
  hour takes the newest artifacts without a picture, and one soon after a change to a node,
  at most every two minutes, takes what was just published. A round draws in the theme the owner looked in last. What
  somebody looks at goes before it.

  One picture is drawn at a time, under `Ontic.Artifacts.ThumbTasks`, apart from the two
  slots agents and Snap and draw use (`Ontic.Parts.Snap`). A round waits while the load
  (`Ontic.Ops.HostLoad`) is at the machine's cores or over. What is on a screen waits only
  at three times that, where a capture would run into its 8 seconds. A finished one goes out
  on `topic/0` as
  `{:artifact_thumb, %{stamp: stamp, theme: theme, shown: shown}}`.

  A picture belongs to a row's `stamp/1`, its domain and publish included, so one
  that comes late never shows on an artifact that has moved or changed. A queued
  picture reads its artifact again before it is drawn, and once more before it is
  kept.

  The pictures are PNG files in `artifact-thumbs/<domain>` under
  `Ontic.Paths.cache_dir/0`, at most 256 MB, the least recently used deleted
  first. They are a cache alone, and the folder can be deleted at any time. A
  file's name holds the node, the theme and a version of what it shows, so a
  new publish, an edited file or a new look draws a new one in its place. A
  picture that could not be drawn is not tried again for ten minutes when somebody looks,
  and for a day by a round that tried it twice, which an empty `.failed` file beside it
  says. A round adds nothing once the pictures take three quarters of their room, so it
  never pushes out one that is looked at.
  """
  use GenServer

  alias Ontic.Artifacts
  alias Ontic.Ops.{Disk, HostLoad}
  alias Ontic.Parts
  alias Ontic.Parts.{Html, Snap}
  alias OnticWeb.ArtifactPicture

  @max_bytes 256 * 1024 * 1024
  # An image this small goes to the page as it is.
  @small_image 300_000
  @edge {960, 600}
  @queue 200
  @retry_ms to_timeout(minute: 10)
  # The load against the cores that stops what is on a screen, and a round.
  @look_load 3.0
  @round_load 1.0
  @first_round_ms to_timeout(minute: 1)
  @round_ms to_timeout(hour: 1)
  @round_rows 400
  @round_page 100
  # What was just published, once a burst of changes is over.
  @recent_ms to_timeout(second: 20)
  # Nodes change all the time on a busy machine, and each of these rounds reads the library.
  @recent_rest_ms to_timeout(minute: 2)
  @recent_rows 48
  @failed_seconds 24 * 60 * 60
  @words 240
  # Raise it when the same content should be drawn differently.
  @drawing 1

  @themes ["light", "dark"]

  @type theme :: String.t()
  @type version :: String.t()
  @type stamp :: String.t()
  @type shown :: version() | :original
  @type stored_call :: (Ontic.Sessions.Session.t(), String.t() -> map() | nil)

  @doc """
  Starts the queue. `round: true` draws before anybody looks. Tests pass `:name`, `:tasks`
  (its task supervisor), `:callers` and `:load`, a function that answers a
  `t:Ontic.Ops.HostLoad.t/0`.
  """
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The topic a finished picture goes out on."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("artifact_thumbs")

  @doc """
  What a row's picture stands for: the artifact, its domain and its last publish. It is nil
  for a row that has no picture, as a link and a site stay words.
  """
  @spec stamp(Artifacts.row()) :: stamp() | nil
  def stamp(%{key: "n-" <> _ = key} = row) do
    if source = source(row) do
      content =
        case source do
          part when part in [:widget, :chart] -> {row.session_id, row.call_id, row[:source]}
          :exoterm -> {row.external_id, row[:version]}
          _disk -> row.path
        end

      digest({key, row.domain, source, content, DateTime.to_iso8601(row.at)})
    end
  end

  def stamp(_row), do: nil

  defp digest(term) do
    :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
    |> binary_part(0, 8)
    |> Base.encode16(case: :lower)
  end

  defp source(%{provider: "exoterm", external_id: _, content_type: type})
       when type in ["html", "markdown"],
       do: :exoterm

  defp source(%{provider: "widget", part_ref: _, call_id: _, session_id: _}), do: :widget
  defp source(%{provider: "chart", part_ref: _, call_id: _, session_id: _}), do: :chart
  defp source(%{provider: provider}) when provider in ["exoterm", "widget", "chart"], do: nil
  defp source(%{content_type: "image", path: "/" <> _}), do: :image
  defp source(%{content_type: "html", path: "/" <> _}), do: :file
  defp source(%{content_type: "markdown", path: "/" <> _}), do: :note
  defp source(_row), do: nil

  @doc """
  What each row's tile can show now, by the row's `stamp/1`: the version of its
  picture, or `:original` for an image small enough to show itself. A row left out
  has nothing yet. Its picture is queued, unless it lately failed.
  `stored_call` reads a widget's call, as for `Ontic.Artifacts.preview/2`. It
  reads the disk, so a page calls it off its own process.
  """
  @spec find([Artifacts.row()], theme(), stored_call(), GenServer.server()) ::
          %{stamp() => shown()}
  def find(rows, theme, stored_call, server \\ __MODULE__) when theme in @themes do
    looked = for row <- rows, state = look(row, theme), do: {row, state}
    for {row, {:ready, "" <> version}} <- looked, do: used(row, theme, version)
    callers = Ontic.Env.test_callers()

    missing =
      for {row, {:missing, version}} <- looked,
          do: job(row, theme, version, stored_call, callers)

    if enabled?(), do: GenServer.cast(server, {:draw, theme, missing})

    for {row, {:ready, shown}} <- looked, into: %{}, do: {stamp(row), shown}
  end

  # Its time is when it was last looked at, which decides what is deleted first.
  defp used(row, theme, version), do: File.touch(path(row.domain, id(row), theme, version))

  @doc """
  The first words of a local page or note, for a tile that has no picture yet. It reads the
  file with the checks of its preview, so one that may hold credentials says nothing.
  """
  @spec words(Artifacts.row()) :: String.t() | nil
  def words(row) do
    with kind when kind in [:file, :note] <- source(row),
         {:ok, %{source: "" <> text}} <- Artifacts.preview(row, fn _, _ -> nil end) do
      text
      |> String.slice(0, 20_000)
      |> plain(kind)
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> String.slice(0, @words)
      |> then(&if(&1 != "", do: &1))
    else
      _none -> nil
    end
  end

  defp plain(text, :note),
    do: String.replace(text, ~r/^---\n.*?\n---\n|[#*`>|]|\]\([^)]*\)|\[/s, "")

  # Words for a tile alone: they are escaped like any other text.
  defp plain(html, :file) do
    html
    |> String.replace(~r/<!--.*?-->/s, " ")
    |> String.replace(~r/<(head|script|style|template|noscript|svg)\b.*?<\/\1\s*>/is, " ")
    |> String.replace(~r/<[^>]*>/s, " ")
    |> String.replace(~r/&(amp|lt|gt|quot|#39|nbsp|middot|ndash|mdash|hellip);/, &entity/1)
  end

  defp entity(name) do
    %{
      "&amp;" => "&",
      "&lt;" => "<",
      "&gt;" => ">",
      "&quot;" => "\"",
      "&#39;" => "'",
      "&nbsp;" => " ",
      "&middot;" => "\u00B7",
      "&ndash;" => "-",
      "&mdash;" => "-",
      "&hellip;" => "..."
    }[name]
  end

  defp look(row, theme) do
    source = source(row)

    case source && stat(source, row) do
      nil ->
        nil

      %File.Stat{size: size} when source == :image and size <= @small_image ->
        {:ready, :original}

      stat ->
        version = version(row, source, stat)

        if File.regular?(path(row.domain, id(row), theme, version)),
          do: {:ready, version},
          else: {:missing, version}
    end
  end

  defp stat(source, row) when source in [:file, :note, :image] do
    Ontic.Fleet.Copies.Unpacked.at(row.path)

    case Disk.stat(row.path) do
      {:ok, %File.Stat{type: :regular} = stat} -> stat
      _gone -> nil
    end
  end

  defp stat(part, _row) when part in [:widget, :chart], do: look_css()
  defp stat(:exoterm, _row), do: :published

  # The stamp, and what can change under it: the file on disk or the look it wears.
  defp version(row, :note, %File.Stat{mtime: mtime, size: size}),
    do: digest({@drawing, stamp(row), mtime, size, look_css()})

  defp version(row, _source, %File.Stat{mtime: mtime, size: size}),
    do: digest({@drawing, stamp(row), mtime, size})

  defp version(row, _source, state), do: digest({@drawing, stamp(row), state})

  defp look_css, do: {:look, Ontic.Look.Cache.current().css}

  defp job(row, theme, version, stored_call, callers) do
    %{
      row: row,
      theme: theme,
      version: version,
      path: path(row.domain, id(row), theme, version),
      stored_call: stored_call,
      topic: topic(),
      callers: callers,
      again?: false
    }
  end

  @doc """
  The file of a picture, for `GET /files/artifacts/:id/thumb`. Only an artifact
  that stands has one, and only from the folder of the domain it is in now.
  """
  @spec locate(String.t(), term(), term()) :: {:ok, Path.t()} | {:error, :not_found}
  def locate(id, theme, version) do
    with true <- theme in @themes and is_binary(version) and version =~ ~r/\A[0-9a-f]{16}\z/,
         {:ok, uuid} <- Ecto.UUID.cast(id),
         %{domain: domain} <- Artifacts.standing(uuid),
         path = path(domain, uuid, theme, version),
         true <- File.regular?(path) do
      {:ok, path}
    else
      _none -> {:error, :not_found}
    end
  end

  defp id(%{key: "n-" <> id}), do: id

  @doc "The folder the pictures are in."
  @spec dir() :: Path.t()
  def dir, do: Path.join(Ontic.Paths.cache_dir(), "artifact-thumbs")

  defp path(domain, id, theme, version),
    do: Path.join([dir(), to_string(domain), "#{id}-#{theme}-#{version}.png"])

  defp enabled?, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :enabled, true)

  ## The queue

  @impl GenServer
  def init(opts) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, HostLoad.topic())

    if opts[:round] do
      # Ontic.Ledger.Listener announces each committed change to a node here.
      Phoenix.PubSub.subscribe(Ontic.PubSub, "nodes:global")
      Process.send_after(self(), :round, @first_round_ms)
    end

    {:ok,
     %{
       theme: kept_theme(),
       later: [],
       recent: nil,
       rested_at: now(),
       callers: Keyword.get(opts, :callers, []),
       tasks: Keyword.get(opts, :tasks, Ontic.Artifacts.ThumbTasks),
       load: Keyword.get(opts, :load, &HostLoad.current/0),
       queue: [],
       running: nil,
       failed: %{}
     }}
  end

  # What was asked for last is what they look at now, so it goes first.
  @impl GenServer
  def handle_cast({:draw, theme, jobs}, state) do
    failed = lately_failed(state)

    queue =
      (jobs ++ state.queue)
      |> Enum.uniq_by(&{&1.row.key, &1.theme})
      |> Enum.reject(&(is_map_key(failed, &1.path) or running?(state, &1)))
      |> Enum.take(@queue)

    {:noreply, next(%{keep_theme(state, theme) | queue: queue, failed: failed})}
  end

  # What a round found. The newest artifacts go first, whichever round they came from.
  def handle_cast({:later, jobs}, state) do
    failed = lately_failed(state)

    later =
      (jobs ++ state.later)
      |> Enum.uniq_by(&{&1.row.key, &1.theme})
      |> Enum.reject(&(is_map_key(failed, &1.path) or running?(state, &1)))
      |> Enum.sort_by(& &1.row.at, {:desc, DateTime})

    {:noreply, next(%{state | later: later, failed: failed})}
  end

  # A round tries each picture twice, since a browser that starts slowly on a busy machine
  # fails one that is fine. The second try comes after all the others.
  @impl GenServer
  def handle_info(
        {:DOWN, ref, :process, _pid, {:shutdown, :not_drawn}},
        %{running: {ref, %{again?: true} = job}} = state
      ) do
    {:noreply, next(%{state | running: nil, later: state.later ++ [%{job | again?: false}]})}
  end

  # A task ends normally unless the picture could not be drawn. One that ended before it
  # was watched gives no reason, so its file tells.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{running: {ref, job}} = state) do
    failed =
      if reason == :normal or File.regular?(job.path),
        do: state.failed,
        else: Map.put(state.failed, job.path, now())

    # With no browser a round has nothing to do.
    later = if reason == {:shutdown, :no_browser}, do: [], else: state.later
    {:noreply, next(%{state | running: nil, failed: failed, later: later})}
  end

  def handle_info(:round, state) do
    Process.send_after(self(), :round, @round_ms)
    round(state, @round_rows)
    {:noreply, state}
  end

  def handle_info(:recent, state) do
    round(state, @recent_rows)
    {:noreply, %{state | recent: nil, rested_at: now() + @recent_rest_ms}}
  end

  def handle_info({:ledger_changed, _notice}, %{recent: nil} = state) do
    wait = max(@recent_ms, state.rested_at - now())
    {:noreply, %{state | recent: Process.send_after(self(), :recent, wait)}}
  end

  def handle_info({:host_load_changed, _load}, state), do: {:noreply, next(state)}
  def handle_info(:next, state), do: {:noreply, next(state)}
  def handle_info(_message, state), do: {:noreply, state}

  defp lately_failed(%{failed: failed}) do
    now = now()
    Map.filter(failed, fn {_path, at} -> now - at < @retry_ms end)
  end

  defp running?(%{running: {_ref, %{path: path}}}, %{path: path}), do: true
  defp running?(_state, _job), do: false

  defp next(%{running: nil, queue: [job | rest]} = state),
    do: if(room?(state, @look_load), do: start(%{state | queue: rest}, job, state), else: state)

  defp next(%{running: nil, later: [job | rest]} = state),
    do: if(room?(state, @round_load), do: start(%{state | later: rest}, job, state), else: state)

  defp next(state), do: state

  defp start(taken, job, state) do
    case Task.Supervisor.start_child(state.tasks, fn -> draw(job) end) do
      {:ok, pid} ->
        %{taken | running: {Process.monitor(pid), job}}

      # The supervisor may hear of the last task's exit after this process does.
      {:error, :max_children} ->
        Process.send_after(self(), :next, 50)
        state
    end
  end

  # A machine whose load cannot be read still draws, one at a time.
  defp room?(state, most) do
    case state.load.() do
      %{ratio: ratio} when is_number(ratio) -> ratio < most
      _unknown -> true
    end
  end

  ## The rounds

  # The newest `count` artifacts that have no picture in the owner's theme. It reads the
  # database and the disk, so it runs beside the queue, and one that fails is over.
  defp round(%{theme: theme, callers: callers}, count) do
    server = self()

    Task.start(fn ->
      Ontic.Env.adopt_callers(callers)
      jobs = if enabled?() and room_left?(), do: undrawn(theme, callers, count, nil), else: []
      if jobs != [], do: GenServer.cast(server, {:later, jobs})
    end)
  end

  defp undrawn(_theme, _callers, count, _cursor) when count <= 0, do: []

  defp undrawn(theme, callers, count, cursor) do
    page = Artifacts.library(limit: min(count, @round_page), cursor: cursor)

    jobs =
      for row <- page.rows,
          {:missing, version} <- [look(row, theme)],
          job = job(row, theme, version, &OnticWeb.ThreadLive.Thread.stored_call/2, callers),
          not failed?(job.path),
          do: %{job | again?: true}

    rest =
      if page.next_cursor,
        do: undrawn(theme, callers, count - @round_page, page.next_cursor),
        else: []

    jobs ++ rest
  end

  defp failed?(path) do
    case File.stat(path <> ".failed", time: :posix) do
      {:ok, %{mtime: at}} -> System.os_time(:second) - at < @failed_seconds
      _none -> false
    end
  end

  defp room_left? do
    sizes = for path <- Path.wildcard(Path.join(dir(), "*/*")), do: size(path)
    Enum.sum(sizes) < @max_bytes * 3 / 4
  end

  defp size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      _gone -> 0
    end
  end

  # The theme the owner looked in last, kept beside the pictures for the next start.
  defp kept_theme do
    case File.read(Path.join(dir(), "theme")) do
      {:ok, theme} when theme in @themes -> theme
      _none -> hd(@themes)
    end
  end

  defp keep_theme(%{theme: theme} = state, theme), do: state

  defp keep_theme(state, theme) do
    File.mkdir_p(dir())
    File.write(Path.join(dir(), "theme"), theme)
    %{state | theme: theme}
  end

  defp now, do: System.monotonic_time(:millisecond)

  ## Drawing

  # The artifact may have moved, changed or been put away while the job waited, so what
  # is drawn, and the folder it goes to, come from the artifact as it is now.
  defp draw(%{theme: theme} = job) do
    Ontic.Env.adopt_callers(job.callers)
    row = Artifacts.get(job.row.key)

    case row && look(row, theme) do
      nil ->
        :gone

      {:ready, shown} ->
        announce(job, row, shown)

      {:missing, version} ->
        job = %{job | row: row, version: version, path: path(row.domain, id(row), theme, version)}

        with {:ok, html, shot} <- document(row, job),
             {:ok, png} <- capture(html, theme, shot) do
          if keep(job, png) == :ok, do: announce(job, row, version)
        else
          {:error, :no_browser} -> exit({:shutdown, :no_browser})
          _error -> not_drawn(job)
        end
    end
  end

  defp not_drawn(%{again?: true}), do: exit({:shutdown, :not_drawn})

  # The next rounds leave it alone for a day.
  defp not_drawn(job) do
    File.mkdir_p(Path.dirname(job.path))
    File.write(job.path <> ".failed", "")
    exit({:shutdown, :not_drawn})
  end

  defp announce(job, row, shown) do
    notice = %{stamp: stamp(row), theme: job.theme, shown: shown}
    Phoenix.PubSub.broadcast(Ontic.PubSub, job.topic, {:artifact_thumb, notice})
  end

  # Whether the artifact still stands in the domain, and as the version, that was drawn.
  defp current?(%{row: %{key: key}, theme: theme, version: version}) do
    row = Artifacts.get(key)
    row != nil and look(row, theme) == {:missing, version}
  end

  defp capture(html, theme, shot) do
    snap = Ontic.Env.get(:part_snap, Snap)
    snap.capture(html, [theme: theme, slot: :caller] ++ shot)
  end

  # A page is drawn 1280 px wide, and a widget at its own width, both to 960 by 600.
  defp document(row, job) do
    if source(row) == :image do
      with "n-" <> id = row.key, {:ok, image} <- Artifacts.read_image(id), do: image(image)
    else
      case Artifacts.preview(row, job.stored_call) do
        {:ok, %{kind: :html, source: html}} ->
          {:ok, Html.document(%{html: html}, theme: job.theme), wide(1280)}

        {:ok, %{kind: :markdown, source: text}} ->
          with {:ok, page} <- ArtifactPicture.note(text),
               do: {:ok, Html.document(page, theme: job.theme), wide(640)}

        {:ok, %{kind: :part, entry: %{input: %{"kind" => "chart"}} = entry}} ->
          with {:ok, page} <- ArtifactPicture.chart(entry),
               do: {:ok, Html.document(page, theme: job.theme), wide(640)}

        {:ok, %{kind: :part, entry: %{input: input, ref: %{source: source}}}} ->
          with {:ok, %{kind: :html} = widget} <-
                 Parts.validate(input, Enum.to_list(source || %{})) do
            {:ok, Html.document(widget, theme: job.theme), wide(Parts.width("desktop"))}
          end

        _nothing_to_draw ->
          :error
      end
    end
  end

  defp wide(width) do
    {w, h} = @edge
    [width: width, height: round(width * h / w), dpr: w / width]
  end

  # At the image's own shape, so its tile shows no bars of another color.
  defp image(%{bytes: bytes, mime: mime, width: width, height: height}) do
    {w, h} = @edge
    scale = Enum.min([w / width, h / height, 1])

    html =
      "<style>html,body{margin:0;overflow:hidden}img{display:block;width:100vw;height:100vh}</style>" <>
        ~s(<img src="data:#{mime};base64,#{Base.encode64(bytes)}" alt="">)

    shot = [width: max(round(width * scale), 1), height: max(round(height * scale), 1), dpr: 1]
    {:ok, Html.document(%{html: html}), shot}
  end

  ## The files

  # Written aside and moved into place, so nobody is served half a picture. One whose
  # artifact moved or changed while it was drawn is dropped.
  defp keep(job, png) do
    folder = Path.dirname(job.path)
    File.mkdir_p!(folder)
    File.chmod(dir(), 0o700)
    aside = job.path <> ".part"
    File.write!(aside, png)

    if current?(job) do
      File.rename!(aside, job.path)
      tidy(job, folder)
    else
      File.rm(aside)
      :stale
    end
  end

  defp tidy(job, folder) do
    prefix = "#{id(job.row)}-#{job.theme}-"
    kept = Path.basename(job.path)

    for name <- File.ls!(folder), String.starts_with?(name, prefix), name != kept do
      File.rm(Path.join(folder, name))
    end

    prune(dir(), @max_bytes)
  end

  @doc "Deletes the least recently used files under `dir` until they take at most `max` bytes."
  @spec prune(Path.t(), non_neg_integer()) :: :ok
  def prune(dir, max) do
    files =
      for path <- Path.wildcard(Path.join(dir, "*/*")),
          {:ok, %File.Stat{type: :regular} = stat} <- [File.stat(path, time: :posix)],
          do: {stat.mtime, stat.size, path}

    files
    |> Enum.sort(:desc)
    |> Enum.reduce(0, fn {_used, size, path}, total ->
      if total + size > max, do: File.rm(path)
      total + size
    end)

    :ok
  end
end
