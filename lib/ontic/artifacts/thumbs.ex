defmodule Ontic.Artifacts.Thumbs do
  @moduledoc """
  Small pictures of artifacts for the /artifacts page (ontic.artifacts.thumbs):
  an HTML page, an Exoterm page, a widget, or a large image drawn smaller.

  `find/4` answers the pictures that are ready and queues the others, so a page
  asks for the tiles it shows and nothing is drawn before someone looks. One
  picture is drawn at a time, under `Ontic.Artifacts.ThumbTasks`, apart from the
  two slots agents and Snap and draw use (`Ontic.Parts.Snap`). None starts
  while the machine is busy (`Ontic.Ops.HostLoad`): the queue waits for the load
  to come down. A finished one goes out on `topic/0` as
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
  picture that could not be drawn is not tried again for ten minutes.
  """
  use GenServer

  alias Ontic.Artifacts
  alias Ontic.Ops.{Disk, HostLoad}
  alias Ontic.Parts
  alias Ontic.Parts.{Html, Snap}

  @max_bytes 256 * 1024 * 1024
  # An image this small goes to the page as it is.
  @small_image 300_000
  @edge {960, 600}
  @queue 200
  @retry_ms to_timeout(minute: 10)
  # Raise it when the same content should be drawn differently.
  @drawing 1

  @themes ["light", "dark"]

  @type theme :: String.t()
  @type version :: String.t()
  @type stamp :: String.t()
  @type shown :: version() | :original
  @type stored_call :: (Ontic.Sessions.Session.t(), String.t() -> map() | nil)

  @doc """
  Starts the queue. Tests pass `:name`, `:tasks` (its task supervisor) and
  `:load`, a function that answers a `t:Ontic.Ops.HostLoad.t/0`.
  """
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The topic a finished picture goes out on."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("artifact_thumbs")

  @doc """
  What a row's picture stands for: the artifact, its domain and its last publish. It is nil
  for a row that has no picture, as a chart, a note and a link stay words.
  """
  @spec stamp(Artifacts.row()) :: stamp() | nil
  def stamp(%{key: "n-" <> _ = key} = row) do
    if source = source(row) do
      content =
        case source do
          :widget -> {row.session_id, row.call_id, row[:source]}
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

  defp source(%{provider: "exoterm", external_id: _, content_type: "html"}), do: :exoterm
  defp source(%{provider: "widget", part_ref: _, call_id: _, session_id: _}), do: :widget
  defp source(%{provider: provider}) when provider in ["exoterm", "widget", "chart"], do: nil
  defp source(%{content_type: "image", path: "/" <> _}), do: :image
  defp source(%{content_type: "html", path: "/" <> _}), do: :file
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
    missing = for {row, {:missing, version}} <- looked, do: job(row, theme, version, stored_call)

    if missing != [] and enabled?(), do: GenServer.cast(server, {:draw, missing})

    for {row, {:ready, shown}} <- looked, into: %{}, do: {stamp(row), shown}
  end

  defp look(row, theme) do
    source = source(row)

    case source && stat(source, row) do
      nil ->
        nil

      %File.Stat{size: size} when source == :image and size <= @small_image ->
        {:ready, :original}

      stat ->
        version = version(row, stat)
        path = path(row.domain, id(row), theme, version)

        if File.regular?(path) do
          # Its time is when it was last used, which decides what is deleted first.
          File.touch(path)
          {:ready, version}
        else
          {:missing, version}
        end
    end
  end

  defp stat(source, row) when source in [:file, :image] do
    case Disk.stat(row.path) do
      {:ok, %File.Stat{type: :regular} = stat} -> stat
      _gone -> nil
    end
  end

  defp stat(:widget, _row), do: {:look, Ontic.Look.Cache.current().css}
  defp stat(:exoterm, _row), do: :published

  # The stamp, and what can change under it: the file on disk or the look a widget wears.
  defp version(row, %File.Stat{mtime: mtime, size: size}),
    do: digest({@drawing, stamp(row), mtime, size})

  defp version(row, state), do: digest({@drawing, stamp(row), state})

  defp job(row, theme, version, stored_call) do
    %{
      row: row,
      theme: theme,
      version: version,
      path: path(row.domain, id(row), theme, version),
      stored_call: stored_call,
      topic: topic(),
      callers: Ontic.Env.test_callers()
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

    {:ok,
     %{
       tasks: Keyword.get(opts, :tasks, Ontic.Artifacts.ThumbTasks),
       load: Keyword.get(opts, :load, &HostLoad.current/0),
       queue: [],
       running: nil,
       failed: %{}
     }}
  end

  # What was asked for last is what they look at now, so it goes first.
  @impl GenServer
  def handle_cast({:draw, jobs}, state) do
    now = now()
    failed = Map.filter(state.failed, fn {_path, at} -> now - at < @retry_ms end)

    queue =
      (jobs ++ state.queue)
      |> Enum.uniq_by(&{&1.row.key, &1.theme})
      |> Enum.reject(&(is_map_key(failed, &1.path) or running?(state, &1)))
      |> Enum.take(@queue)

    {:noreply, next(%{state | queue: queue, failed: failed})}
  end

  # A task ends normally unless the picture could not be drawn. One that ended before it
  # was watched gives no reason, so its file tells.
  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{running: {ref, job}} = state) do
    failed =
      if reason == :normal or File.regular?(job.path),
        do: state.failed,
        else: Map.put(state.failed, job.path, now())

    {:noreply, next(%{state | running: nil, failed: failed})}
  end

  def handle_info({:host_load_changed, _load}, state), do: {:noreply, next(state)}
  def handle_info(:next, state), do: {:noreply, next(state)}
  def handle_info(_message, state), do: {:noreply, state}

  defp running?(%{running: {_ref, %{path: path}}}, %{path: path}), do: true
  defp running?(_state, _job), do: false

  defp next(%{running: nil, queue: [job | rest]} = state) do
    if calm?(state.load.()) do
      case Task.Supervisor.start_child(state.tasks, fn -> draw(job) end) do
        {:ok, pid} ->
          %{state | queue: rest, running: {Process.monitor(pid), job}}

        # The supervisor may hear of the last task's exit after this process does.
        {:error, :max_children} ->
          Process.send_after(self(), :next, 50)
          state
      end
    else
      state
    end
  end

  defp next(state), do: state

  # A machine whose load cannot be read still draws, one at a time.
  defp calm?(%{band: band}), do: band in [:calm, :unknown]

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
          _error -> exit({:shutdown, :not_drawn})
        end
    end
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
