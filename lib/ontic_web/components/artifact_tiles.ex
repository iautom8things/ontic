defmodule OnticWeb.ArtifactTiles do
  @moduledoc """
  Artifacts as tiles with a picture (ontic.artifacts.thumbs), for /artifacts and for the Artifacts
  tab beside a thread (ontic.web.threads.req.panel_artifacts).

  A tile stands in words until its picture is there. The browser says which tiles are on screen
  and in which theme, `Ontic.Artifacts.Thumbs` answers the ready ones, and each other one comes
  as a message when it is drawn.

  The page or component that shows them keeps `none/0` in its assigns. It passes the event
  `thumbs` to `ask/3`, what comes back for `{:thumbs, theme, keys}` to `answered/4`, and a message
  of `Ontic.Artifacts.Thumbs.topic/0` to `drawn/3`, each with its rows as they stand.
  """
  use OnticWeb, :html

  import OnticWeb.ArtifactComponents,
    only: [from_copy: 0, made_at: 1, provider: 1, provider_harness: 1, version_count: 1]

  import Phoenix.LiveView, only: [start_async: 3]

  alias Ontic.Artifacts
  alias Ontic.Artifacts.Thumbs
  alias OnticWeb.LinkedArtifacts
  alias OnticWeb.ThreadLive.Thread
  alias Phoenix.LiveView.Socket

  @kind_words %{
    "page" => {"Page", "hero-document-text"},
    "widget" => {"Widget", "hero-cube"},
    "chart" => {"Chart", "hero-chart-bar"},
    "image" => {"Image", "hero-photo"},
    "note" => {"Note", "hero-pencil-square"},
    "site" => {"Site", "hero-globe-alt"},
    "link" => {"Link", "hero-link"},
    "file" => {"File", "hero-document"}
  }

  @typedoc "Pictures and first words, by the row's stamp, and the theme the tiles are looked at in."
  @type pictures :: %{thumbs: map(), words: map(), thumb_theme: String.t()}

  @doc "What stands in the assigns before a picture is there."
  @spec none() :: %{thumbs: %{}, words: %{}}
  def none, do: %{thumbs: %{}, words: %{}}

  @doc "Reads the pictures of the tiles that the browser says are on screen."
  @spec ask(Socket.t(), map(), [Artifacts.row()]) :: Socket.t()
  def ask(socket, %{"theme" => theme, "keys" => keys}, rows)
      when theme in ["light", "dark"] and is_list(keys) do
    socket = assign(socket, thumb_theme: theme)

    case Enum.filter(rows, &(&1.key in keys)) do
      [] ->
        socket

      rows ->
        start_async(socket, {:thumbs, theme, Enum.map(rows, & &1.key)}, fn ->
          look(rows, theme)
        end)
    end
  end

  def ask(socket, _params, _rows), do: socket

  @doc "Puts what `ask/3` read on the tiles."
  @spec answered(Socket.t(), String.t(), {map(), map()}, [Artifacts.row()]) :: Socket.t()
  def answered(socket, theme, {found, words}, rows),
    do: socket |> update(:words, &Map.merge(&1, words)) |> put(theme, found, rows)

  @doc "Puts one picture that was drawn meanwhile on its tile."
  @spec drawn(Socket.t(), map(), [Artifacts.row()]) :: Socket.t()
  def drawn(socket, %{stamp: stamp, theme: theme, shown: shown}, rows),
    do: put(socket, theme, %{stamp => shown}, rows)

  # The pictures of the tiles, and what one without says until it has one.
  defp look(rows, theme) do
    found = Thumbs.find(rows, theme, &Thread.stored_call/2)

    words =
      for row <- rows,
          stamp = Thumbs.stamp(row),
          not is_map_key(found, stamp) and is_nil(row[:summary]),
          words = Thumbs.words(row),
          into: %{},
          do: {stamp, words}

    {found, words}
  end

  # A picture counts only for a row as it stands now. One read or drawn before the row
  # left, moved to the other domain or was published again is dropped.
  defp put(socket, theme, found, rows) do
    current = for row <- rows, stamp = Thumbs.stamp(row), do: stamp

    thumbs =
      for {stamp, shown} <- Map.take(found, current), into: %{}, do: {{stamp, theme}, shown}

    update(socket, :thumbs, &Map.merge(&1, thumbs))
  end

  attr :id, :string, required: true
  attr :rest, :global
  slot :inner_block, required: true

  @doc "Holds the tiles, and asks for the pictures of those on screen."
  def tiles(assigns) do
    ~H"""
    <div id={@id} phx-hook=".ArtifactTiles" {@rest}>
      {render_slot(@inner_block)}
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ArtifactTiles">
        import {pushAside} from "@/js/push_aside.js"
        // Asks for the pictures of the tiles on screen, in the page's theme, once for
        // each stamp of each one.
        const root = document.documentElement
        const night = matchMedia("(prefers-color-scheme: dark)")
        const theme = () => root.dataset.theme || (night.matches ? "dark" : "light")
        export default {
          mounted() {
            this.shown = new Set()
            this.asked = new Map()
            this.ask = () => {
              clearTimeout(this.timer)
              this.timer = setTimeout(() => this.push(), 100)
            }
            this.observer = new IntersectionObserver(entries => {
              for (const {target, isIntersecting} of entries) {
                if (isIntersecting) this.shown.add(target)
                else this.shown.delete(target)
              }
              this.ask()
            })
            window.addEventListener("ontic:theme-changed", this.ask)
            night.addEventListener("change", this.ask)
            this.observe()
          },
          updated() {
            this.observe()
            this.ask()
          },
          // The page on the server is a new one and knows no picture.
          reconnected() {
            this.asked.clear()
            this.ask()
          },
          destroyed() {
            clearTimeout(this.timer)
            this.observer.disconnect()
            window.removeEventListener("ontic:theme-changed", this.ask)
            night.removeEventListener("change", this.ask)
          },
          observe() {
            for (const el of this.shown) if (!el.isConnected) this.shown.delete(el)
            for (const el of this.el.querySelectorAll("[data-thumb]")) this.observer.observe(el)
          },
          push() {
            const now = theme()
            const keys = [...this.shown]
              .filter(el => this.asked.get(el.dataset.thumb + now) !== el.dataset.thumbStamp)
              .map(el => {
                this.asked.set(el.dataset.thumb + now, el.dataset.thumbStamp)
                return el.dataset.thumb
              })
            if (keys.length || now !== this.theme) pushAside("thumbs", {theme: now, keys}, this.el)
            this.theme = now
          }
        }
      </script>
    </div>
    """
  end

  attr :prefix, :string,
    required: true,
    doc: "its ids are <prefix>-row-KEY and <prefix>-thumb-KEY"

  attr :row, :map, required: true
  attr :pictures, :map, required: true, doc: "the assigns that hold `t:pictures/0`"

  attr :grid?, :boolean,
    default: true,
    doc: "a tile on the desk, else a row there as on the phone"

  attr :open?, :boolean, default: false
  attr :from, :string, default: nil, doc: "the linked machine whose own thread the row is of"
  attr :show, JS, required: true, doc: "opens it, as the control in `name` does"
  attr :now, :any, required: true
  attr :rest, :global
  slot :name, required: true, doc: "a link or button over the whole tile, with `name_class/0`"
  slot :inner_block, doc: "the last line"

  @doc "A tile on the desk's grid, and a row in its list and on the phone."
  def tile(%{row: row, pictures: pictures, from: from} = assigns) do
    {kind, icon} = Map.fetch!(@kind_words, Artifacts.kind(row))
    # Only the machine that has a file can draw it.
    stamp = if !from, do: Thumbs.stamp(row)
    theme = pictures.thumb_theme

    assigns =
      assign(assigns,
        kind: kind,
        icon: icon,
        stamp: stamp,
        src: src(row, pictures.thumbs[{stamp, theme}], theme, from),
        words: row[:summary] || pictures.words[stamp]
      )

    ~H"""
    <li
      id={"#{@prefix}-row-#{@row.key}"}
      data-provider={@row.provider}
      aria-current={@open? && "true"}
      class={[
        !@grid? && current_bar(:row),
        "group relative flex min-w-0 gap-3 border-b border-line py-3 max-desk:active:bg-hover",
        if(@grid?,
          do: "desk:grid desk:content-start desk:gap-2.5 desk:border-0 desk:py-0",
          else: "desk:px-3 desk:hover:bg-hover"
        )
      ]}
      {@rest}
    >
      <.well
        prefix={@prefix}
        row={@row}
        stamp={@stamp}
        src={@src}
        words={@words}
        grid?={@grid?}
        kind={@kind}
        icon={@icon}
      />
      <div class="min-w-0 flex-1">
        <h3 class="min-w-0">{render_slot(@name)}</h3>
        <p class="mt-0.5 flex min-w-0 flex-wrap items-center gap-x-1.5 text-caption text-graphite">
          <.provider row={@row} />
          <span aria-hidden="true">·</span>
          <%!-- Over the tile's link, so hovering says the exact time, and a tap still opens it. --%>
          <.made_at at={@row.at} now={@now} class="relative cursor-pointer" phx-click={@show} />
          <.version_count row={@row} />
          <.instance_tag :if={@row[:instance]} name={@row.instance} variant={:pill} />
        </p>
        <p :if={@row[:kept_from]} class="text-caption text-graphite">{from_copy()}</p>
        {render_slot(@inner_block)}
      </div>
    </li>
    """
  end

  @doc "The look of the control in `name`, which takes a tap anywhere on the tile."
  @spec name_class() :: String.t()
  def name_class,
    do:
      "line-clamp-2 text-body-sm font-semibold wrap-anywhere text-ink after:absolute after:inset-0"

  attr :row, :map, required: true
  attr :prefix, :string, required: true
  attr :stamp, :string, required: true, doc: "nil for one that has no picture here"
  attr :src, :string, required: true, doc: "its picture, or nil while it has none"
  attr :words, :string, required: true, doc: "its summary or first words, or nil"
  attr :grid?, :boolean, required: true
  attr :kind, :string, required: true
  attr :icon, :string, required: true

  # Its kind, its first words and where it lives, under its picture once there is one.
  # They show again when the browser cannot draw it.
  defp well(assigns) do
    assigns =
      assign(assigns,
        harness: provider_harness(assigns.row.provider),
        place: place(assigns.row),
        image?: Artifacts.kind(assigns.row) == "image",
        # A link has its host, and what says nothing at all its name.
        says: assigns.words || host(assigns.row) || assigns.row.name
      )

    ~H"""
    <div
      data-thumb={@stamp && @row.key}
      data-thumb-stamp={@stamp}
      class={[
        "relative aspect-16/10 w-24 shrink-0 self-start overflow-hidden rounded-lg border border-line bg-well group-hover:border-edge",
        @grid? && "desk:w-full"
      ]}
    >
      <div class={["absolute inset-0 grid place-items-center p-1.5", @grid? && "desk:hidden"]}>
        <p :if={@words} class="line-clamp-3 self-start text-caption wrap-anywhere text-graphite">
          {@words}
        </p>
        <.icon :if={!@words} name={@icon} class="size-6 text-icon" />
      </div>
      <div
        :if={@grid?}
        data-words
        class="absolute inset-0 hidden flex-col justify-between gap-2 p-3 desk:flex"
      >
        <div class="flex items-center justify-between gap-2">
          <span class="inline-flex items-center gap-1 rounded-full bg-raised px-2 py-0.5 text-caption font-medium text-ink-2 inset-ring inset-ring-line-strong">
            <.icon name={@icon} class="size-3.5 text-icon" /> {@kind}
          </span>
          <.harness_mark :if={@harness} harness={@harness} />
        </div>
        <p class="line-clamp-4 flex-1 pt-1 text-meta wrap-anywhere text-ink-2">{@says}</p>
        <p
          :if={@place != @says}
          class="truncate text-caption text-graphite"
        >
          {@place}
        </p>
      </div>
      <img
        :if={@src}
        id={"#{@prefix}-thumb-#{@row.key}"}
        src={@src}
        alt=""
        loading="lazy"
        decoding="async"
        phx-hook=".ArtifactThumb"
        class={[
          "o-thumb absolute inset-0 size-full bg-well",
          if(@image?, do: "object-contain", else: "object-cover object-top")
        ]}
      />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ArtifactThumb">
        // A linked machine draws a picture once it is asked for it, and cannot say when it is
        // done. So its tile asks again after these seconds, while it is on screen, and then
        // stays in words. WebKit gives back the failure it has for an address, so each try has
        // an address of its own (&r=1 and up). data-src keeps the one the server gave.
        // Once that machine is back, or made something, a tile that gave up asks once more.
        const waits = [5, 15, 45, 120]
        export default {
          mounted() {
            this.tries = 0
            this.src = this.given()
            this.failed = () => {
              this.failedSrc = this.src
              this.el.hidden = true
              this.again()
            }
            this.loaded = () => {
              this.failedSrc = null
              this.el.hidden = false
            }
            this.el.addEventListener("error", this.failed)
            this.el.addEventListener("load", this.loaded)
            this.handleEvent("linked-pictures", ({name}) => {
              const theirs = this.src.startsWith("/instances/" + encodeURIComponent(name) + "/")
              if (theirs && this.failedSrc === this.src && this.tries >= waits.length) this.look()
            })
            // It may have failed before this hook was here to hear it.
            if (this.el.currentSrc && this.el.complete && this.el.naturalWidth === 0) this.failed()
          },
          updated() {
            const src = this.given()
            if (src !== this.src) {
              this.stop()
              this.src = src
              this.tries = 0
            }
            this.el.hidden = this.failedSrc === src
          },
          destroyed() {
            this.stop()
            this.el.removeEventListener("error", this.failed)
            this.el.removeEventListener("load", this.loaded)
          },
          given() {
            return this.el.dataset.src || this.el.getAttribute("src")
          },
          again() {
            this.stop()
            if (!this.src.startsWith("/instances/") || this.tries >= waits.length) return
            this.timer = setTimeout(() => this.look(), waits[this.tries] * 1000)
          },
          look() {
            this.stop()
            this.tries++
            // It says at once whether the tile is on screen, and later when it comes back.
            this.observer = new IntersectionObserver(entries => {
              if (!entries.at(-1).isIntersecting) return
              this.stop()
              // A hidden image that is lazy never loads.
              this.el.loading = "eager"
              this.el.dataset.src = this.src
              this.el.src = this.src + "&r=" + this.tries
            })
            this.observer.observe(this.el.parentElement)
          },
          stop() {
            clearTimeout(this.timer)
            this.observer?.disconnect()
          }
        }
      </script>
    </div>
    """
  end

  # Its own machine draws it, and until it has the tile stays in words.
  defp src(%{pictured: true, key: key, at: at} = row, _shown, theme, from) do
    {name, key} = LinkedArtifacts.split(key) || {from || row[:instance], key}

    ~p"/instances/#{name}/files/artifacts/#{key}/thumb?#{[theme: theme, v: DateTime.to_unix(at)]}"
  end

  defp src(_row, nil, _theme, _from), do: nil

  defp src(%{key: "n-" <> id} = row, :original, _theme, _from),
    do: ~p"/files/artifacts/#{id}?v=#{DateTime.to_unix(row.at)}"

  defp src(%{key: "n-" <> id}, version, theme, _from),
    do: ~p"/files/artifacts/#{id}/thumb?#{[theme: theme, v: version]}"

  # The host alone, since a link may hold a share token.
  defp place(%{url: "" <> _} = row), do: host(row)
  defp place(%{kept_from: _machine}), do: nil
  defp place(%{path: "" <> path}), do: Ontic.Paths.condense(path)
  defp place(_row), do: nil

  defp host(%{url: "" <> url}), do: URI.parse(url).host
  defp host(_row), do: nil
end
