defmodule OnticWeb.ArtifactComponents do
  @moduledoc """
  How one artifact is drawn, wherever it shows: the pane beside a thread
  (`OnticWeb.ArtifactsDrawer`) and the /artifacts page (`OnticWeb.ArtifactsLive`).

  `drawn/2` turns what `Ontic.Artifacts.preview/2` read into what `preview/1` shows.
  The page or component that draws `preview/1` handles `pick` with the row's `key`,
  which reads it again, and `image_error` with its `key` and `src`.
  """
  use OnticWeb, :html

  import OnticWeb.AskSheet, only: [ask_button: 1]

  alias Ontic.{Artifacts, Stamp}
  alias OnticWeb.{AskArtifact, PartComponents, WebLink}
  alias Phoenix.LiveView.AsyncResult

  @doc """
  What a row's preview draws, from the answer of the reader. An HTML page is registered with its
  frame. `again` is for a new version in the place of an open one, which needs a frame of its own.
  """
  @spec drawn(Artifacts.row(), {:ok, map()} | {:error, String.t()}, again: boolean()) ::
          {:ok, map()} | {:error, String.t()}
  def drawn(row, read, opts \\ []) do
    id = "artifact-" <> row.key
    id = if opts[:again], do: "#{id}-#{DateTime.to_unix(row.at, :microsecond)}", else: id

    with {:ok, preview} <- read do
      drawn =
        case preview do
          %{kind: :part, entry: entry} ->
            entry = Map.merge(entry, %{id: id, mode: "chart"})

            %{
              entry:
                Map.put_new_lazy(entry, :validation, fn -> PartComponents.validate(entry) end)
            }

          %{kind: :html, source: html} ->
            %{entry: PartComponents.page(id, row.name, html)}

          %{kind: :markdown, source: text} ->
            %{prose: OnticWeb.Markdown.to_html(text, id: id)}

          %{kind: :image, src: src, width: width, height: height} ->
            %{image: %{src: src, width: width, height: height, alt: row.name}}

          %{kind: :none} ->
            %{}
        end

      drawn =
        if drawn[:entry] do
          domain =
            case row.thread do
              %{slug: slug, project_id: project_id} ->
                OnticWeb.WidgetController.domain(slug, project_id, row.domain)

              # None, or one of another machine, whose row says the domain.
              _other ->
                row.domain
            end

          context = %{scope: :artifact_preview, owner: row[:session_id], domain: domain}
          put_in(drawn, [:entry, :widget_context], context)
        else
          drawn
        end

      {:ok, Map.merge(Map.take(preview, [:local?]), drawn)}
    end
  end

  attr :row, :map, required: true
  attr :preview, AsyncResult, required: true
  attr :scope, :string, default: "all"
  attr :here, :boolean, default: false
  attr :linked, :string, default: nil, doc: "the machine that has it, when it is another one"
  attr :target, :any, default: nil, doc: "the component that handles pick and image_error"
  attr :close, JS, default: nil, doc: "what a click on its turn closes first"
  attr :go_to_turn, :boolean, default: false, doc: "leads with a Go to turn button"
  attr :to_version, :any, required: true, doc: "the JS that shows the version of a key here"
  attr :newer, :boolean, default: false, doc: "a new version waits, since a frame shows this one"

  @doc """
  An artifact's name, actions and facts over its preview. Outside a thread, where no composer
  stands, it can be asked about (`OnticWeb.AskArtifact`).
  """
  def preview(assigns) do
    shown = assigns.preview.ok? && assigns.preview.result
    ask = if not assigns.here, do: AskArtifact.subject(assigns.row, shows(shown || %{}))
    assigns = assign(assigns, place: place(assigns.row), ask: ask, inside: AskArtifact.inside())

    ~H"""
    <div
      data-ink-field
      class={["relative grid min-w-0 gap-4 px-4 pt-4 pb-6", !@here && "desk:px-6"]}
    >
      <%!-- A new version takes the marks of the old one away with their sheet. It has a place of
           its own: a sibling that comes or goes moves what follows, and a moved frame loads again. --%>
      <div class="contents">
        <div
          id={"artifact-ink-#{DateTime.to_unix(@row.at, :microsecond)}"}
          class="ink"
          phx-update="ignore"
          data-snap-ui
        >
        </div>
      </div>
      <div class="grid min-w-0 gap-1">
        <div id="artifact-head" class="flex min-w-0 items-start gap-2">
          <h3
            id="artifact-name"
            class="min-w-0 flex-1 text-body leading-body-sm font-semibold wrap-anywhere text-ink"
          >
            {@row.name}
          </h3>
          <.ask_button
            :if={@ask}
            id="artifact-ask"
            subject={@ask}
            beside="artifact-head"
            class="-my-2 -mr-2 shrink-0"
          />
        </div>
        <p :if={@row[:summary]} class="line-clamp-2 text-body-sm text-ink-2">{@row.summary}</p>
      </div>
      <div class="flex flex-wrap items-center gap-2">
        <.button
          :if={@go_to_turn && Artifacts.turn_path(@row)}
          id="artifact-go-to-turn"
          size="sm"
          intent={:primary}
          navigate={Artifacts.turn_path(@row)}
        >
          <.icon name="hero-chat-bubble-left-mini" class="size-4" />
          {if @row[:turn_seq], do: "Go to turn", else: "Open thread"}
        </.button>
        <.button
          :if={WebLink.url(@row[:url])}
          id="artifact-open"
          size="sm"
          href={@row.url}
          target="_blank"
          rel="noopener noreferrer"
        >
          <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" /> Open in browser
        </.button>
        <.button
          :if={@place}
          id="artifact-copy"
          type="button"
          size="sm"
          intent={:tertiary}
          data-copy-menu={elem(@place, 1)}
          phx-click={copied(@place)}
        >
          <.icon name="hero-clipboard-document-mini" class="size-4" /> Copy {elem(@place, 0)}
        </.button>
      </div>
      <dl id="artifact-facts" class="flex min-w-0 flex-wrap gap-x-5 gap-y-1.5 text-meta">
        <.fact label="Kind"><.provider row={@row} /></.fact>
        <.fact label={if(Artifacts.updated?(@row), do: "Updated", else: "Made")}>
          <span id="artifact-at">{Stamp.exact(@row.at)}</span>
        </.fact>
        <.fact :if={@row.thread} label="From">
          <%!-- Go to turn opens it already. --%>
          <span
            :if={@go_to_turn}
            id="artifact-turn"
            class="inline-flex max-w-full min-w-0 items-center gap-1.5"
          >
            <.maker thread={@row.thread} />
          </span>
          <.turn_link
            :if={!@go_to_turn}
            id="artifact-turn"
            row={@row}
            scope={@scope}
            here={@here}
            close={@close}
            class="text-meta"
          />
        </.fact>
        <.fact :if={@go_to_turn && @row[:origin]} label="First made in">
          <.turn_link id="artifact-origin" row={@row.origin} class="text-meta" />
        </.fact>
        <.fact :if={@row[:instance]} label="On">
          <.instance_tag name={@row.instance} variant={:pill} />
        </.fact>
        <.fact :if={@row[:kept_from]} label="File">{from_copy()}</.fact>
        <.fact :if={@row[:path] && !@row[:kept_from]} label="File">
          <span class="font-mono text-caption wrap-anywhere">{Ontic.Paths.condense(@row.path)}</span>
        </.fact>
      </dl>
      <div
        :if={@row[:versions]}
        id="artifact-versions"
        role="group"
        aria-label="Versions"
        class="flex min-w-0 flex-wrap items-center gap-1"
      >
        <span class="mr-1 text-meta text-graphite">Versions</span>
        <.button
          :for={{version, i} <- Enum.with_index(@row.versions)}
          id={"artifact-version-" <> version.key}
          type="button"
          size="sm"
          intent={:tertiary}
          pressed={version.key == @row.key}
          title={version.name <> ", " <> Stamp.exact(version.at)}
          phx-click={@to_version.(version.key)}
        >
          {if i == 0, do: "Newest", else: Stamp.stamp(version.at)}
        </.button>
      </div>
      <div
        id="artifact-newer"
        phx-hook=".NewVersion"
        phx-target={@target}
        data-newer={@newer}
        hidden
        class="sticky top-2 layer-sticky justify-self-center"
      >
        <.button
          :if={@newer}
          id="artifact-new-version"
          type="button"
          size="sm"
          phx-click="new_version"
          phx-target={@target}
        >
          New version
        </.button>
      </div>
      <.async_result :let={preview} assign={@preview}>
        <:loading>
          <p
            id="artifact-loading"
            role="status"
            class="flex items-center gap-2 text-body-sm text-graphite"
          >
            <.spinner /> Opening it here
          </p>
        </:loading>
        <:failed :let={words}>
          <.failure
            id="artifact-failed"
            failure={failure(records(@row), words)}
            linked={@linked != nil}
          >
            {words}
            <:retry>
              <.button
                id="artifact-retry"
                size="sm"
                phx-click="pick"
                phx-value-key={@row.key}
                phx-target={@target}
              >
                Retry
              </.button>
            </:retry>
          </.failure>
        </:failed>
        <p :if={preview[:local?]} id="artifact-local" class="text-meta text-graphite">
          This is the file on {@linked || "this machine"}. The published page may differ.
        </p>
        <p
          :if={!preview[:entry] && !preview[:prose] && !preview[:image]}
          id="artifact-elsewhere"
          class="text-body-sm text-ink-2"
        >
          {elsewhere_words(@row)}
        </p>
        <%= case preview[:entry] do %>
          <% nil -> %>
          <% %{input: %{"kind" => "chart"}} = entry -> %>
            <div id={@inside} data-ink-view class="min-w-0">
              <.live_component
                module={OnticWeb.SessionLive.Chart}
                id={"artifact-chart-" <> @row.key}
                entry={entry}
              />
            </div>
          <% entry -> %>
            <div id={@inside} data-ink-view class="min-w-0">
              <PartComponents.part entry={entry} reader />
            </div>
        <% end %>
        <figure
          :if={preview[:image]}
          id={"artifact-image-frame-" <> @row.key}
          class="grid min-w-0 gap-2"
        >
          <div class="flex min-w-0 items-center justify-center overflow-hidden rounded-lg border border-line bg-well p-2">
            <img
              id={"artifact-image-" <> @row.key}
              src={preview.image.src}
              alt={preview.image.alt}
              width={preview.image.width}
              height={preview.image.height}
              decoding="async"
              data-key={@row.key}
              data-image={preview.image.src}
              data-image-name={preview.image.alt}
              phx-hook=".ArtifactImage"
              phx-target={@target}
              class="h-auto max-w-full rounded-md object-contain"
            />
          </div>
          <figcaption
            :if={preview.image.width && preview.image.height}
            id={"artifact-image-size-" <> @row.key}
            class="text-caption text-graphite tabular-nums"
          >
            {preview.image.width} × {preview.image.height} px
          </figcaption>
        </figure>
        <div :if={preview[:prose]} id={@inside} data-ink-view class="min-w-0">
          <div
            id={"artifact-prose-" <> @row.key}
            class="md-prose max-w-(--o-measure) text-body text-ink"
          >
            {Phoenix.HTML.raw(preview.prose)}
          </div>
        </div>
      </.async_result>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".NewVersion">
        // The new version comes by itself. Only a frame that somebody typed in keeps the old one
        // until they ask, since what they typed is in the frame alone (.WidgetFrame).
        export default {
          mounted() { this.updated() },
          updated() {
            const newer = "newer" in this.el.dataset
            if (newer === this.newer) return
            this.newer = newer
            if (!newer) return this.js().setAttribute(this.el, "hidden", "")
            const typed = this.el.closest("[data-ink-field]").querySelector("iframe[data-typed]")
            if (typed) this.js().removeAttribute(this.el, "hidden")
            else this.pushEventTo(this.el, "new_version", {})
          }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ArtifactImage">
        export default {
          mounted() {
            this.failedSrc = null
            this.report = () => {
              const src = this.el.getAttribute("src")
              if (!src || this.failedSrc === src) return
              this.failedSrc = src
              this.pushEventTo(this.el, "image_error", {key: this.el.dataset.key, src})
            }
            this.el.addEventListener("error", this.report)
            if (this.el.complete && this.el.naturalWidth === 0) this.report()
          },
          updated() {
            if (this.el.complete && this.el.naturalWidth === 0) this.report()
          },
          destroyed() {
            this.el.removeEventListener("error", this.report)
          }
        }
      </script>
    </div>
    """
  end

  @doc "Whether a preview is a page or widget in a frame, which can hold what somebody typed."
  @spec framed?(AsyncResult.t() | nil) :: boolean()
  def framed?(%AsyncResult{ok?: true, result: %{entry: entry}}),
    do: not match?(%{input: %{"kind" => "chart"}}, entry)

  def framed?(_preview), do: false

  # What has text that can be named: what the page draws itself, and a page in a frame, which
  # names its own (assets/js/framed_ink.js). A picture has none.
  defp shows(%{prose: _prose}), do: :text
  defp shows(%{entry: %{}}), do: :text
  defp shows(_other), do: :closed

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <div class="flex min-w-0 items-center gap-1.5">
      <dt class="shrink-0 text-graphite">{@label}</dt>
      <dd class="min-w-0 text-ink">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :row, :map, required: true
  attr :scope, :string, default: "all"
  attr :here, :boolean, default: false
  attr :close, JS, default: nil, doc: "what a click on it closes first"
  attr :class, :any, default: nil

  attr :updated, :boolean, default: false, doc: "says when a later turn made it again"

  @doc """
  The agent that made a row, with its mark: a link to the turn, in place from a thread's page.
  In its own thread (`scope`) it names the turn, since every row there is that agent's.
  """
  def turn_link(assigns) do
    path = Artifacts.turn_path(assigns.row)
    patch? = assigns.here and path != nil and not String.starts_with?(path, "/sessions/")
    assigns = assign(assigns, path: path, patch?: patch?)

    ~H"""
    <.link
      :if={@path}
      id={@id}
      patch={@patch? && @path}
      navigate={!@patch? && @path}
      phx-click={@close}
      class={[
        "inline-flex max-w-full min-w-0 items-center font-medium text-ink-2 hover:text-ink hover:underline max-desk:min-h-(--o-hit)",
        @class
      ]}
    >
      <%= if @scope == "thread" && @row[:turn_seq] do %>
        <span class="truncate">Turn {@row.turn_seq}</span>
      <% else %>
        <.maker thread={@row.thread} updated={@updated && Artifacts.updated?(@row)} />
      <% end %>
    </.link>
    """
  end

  attr :thread, :map, required: true
  attr :updated, :boolean, default: false

  # A thread goes by the name it has in the sidebar. An older Ontic sends no mark.
  defp maker(assigns) do
    ~H"""
    <.agent_mark
      :if={@thread[:mark]}
      mark={@thread.mark}
      harness={@thread[:harness]}
      size={14}
      badge={false}
      class="mr-1.5"
    />
    <span class="truncate">{@thread.name}</span>
    <span :if={@updated} class="shrink-0 whitespace-pre font-regular text-graphite">, updated</span>
    """
  end

  attr :at, :any, required: true
  attr :now, :any, required: true
  attr :id, :string, default: nil
  attr :rest, :global

  @doc "When a row was made, as people say it, and the exact time on hover and for screen readers."
  def made_at(assigns) do
    ~H"""
    <time id={@id} datetime={DateTime.to_iso8601(@at)} title={Stamp.exact(@at)} {@rest}>
      <span aria-hidden="true">{Stamp.ago(@at, @now)}</span>
      <span class="sr-only">{Stamp.exact(@at)}</span>
    </time>
    """
  end

  attr :row, :map, required: true

  @doc "How many versions a row's artifact has, after a dot, when it has more than one."
  def version_count(assigns) do
    ~H"""
    <span :if={@row[:versions]} data-versions class="inline-flex gap-x-1.5 tabular-nums">
      <span aria-hidden="true">·</span>
      <span>{length(@row.versions)} versions</span>
    </span>
    """
  end

  attr :row, :map, required: true

  @doc "Where a row lives: its host's mark and its word, a harness's in its color."
  def provider(assigns) do
    assigns = assign(assigns, harness: provider_harness(assigns.row.provider))

    ~H"""
    <span class={[
      "inline-flex shrink-0 items-center gap-1 font-medium",
      if(@harness, do: harness_color(@harness), else: "text-ink-2")
    ]}>
      <.harness_mark :if={@harness} harness={@harness} />
      <.icon :if={!@harness} name={provider_icon(@row.provider)} class="size-3.5 shrink-0 text-icon" />
      {Artifacts.label(@row.provider)}
    </span>
    """
  end

  @doc "The harness whose mark a provider wears, or nil."
  def provider_harness("claude_artifact"), do: :claude
  def provider_harness("codex_site"), do: :codex
  def provider_harness(_other), do: nil

  defp provider_icon("exoterm"), do: "hero-globe-alt-mini"
  defp provider_icon("widget"), do: "hero-cube-mini"
  defp provider_icon("chart"), do: "hero-chart-bar-mini"
  defp provider_icon("field_note"), do: "hero-pencil-square-mini"
  defp provider_icon("link"), do: "hero-link-mini"
  defp provider_icon(_file), do: "hero-document-text-mini"

  attr :ctx, :map, required: true
  attr :row, :map, required: true
  attr :opener, :string, required: true, doc: "the id of the row it opened on"
  attr :show, JS, required: true
  attr :show_label, :string, default: "Show it here"
  attr :close, :any, required: true

  @doc "A row's right-click menu."
  def row_menu(assigns) do
    assigns =
      assign(assigns, place: place(assigns.row), turn: Artifacts.turn_path(assigns.row))

    ~H"""
    <.context_menu
      id="artifacts-ctx-menu"
      label="Artifact actions"
      x={@ctx.x}
      y={@ctx.y}
      close={@close}
      opener={@opener}
    >
      <:item
        id="artifacts-ctx-show"
        icon="hero-eye-mini"
        on_pick={@show}
      >
        {@show_label}
      </:item>
      <:item
        :if={WebLink.url(@row[:url])}
        id="artifacts-ctx-open"
        icon="hero-arrow-top-right-on-square-mini"
        href={@row.url}
      >
        Open in the browser
      </:item>
      <:item
        :if={@turn}
        id="artifacts-ctx-turn"
        icon="hero-chat-bubble-left-mini"
        navigate={@turn}
      >
        Go to its turn
      </:item>
      <:item
        :if={@place}
        id="artifacts-ctx-copy"
        icon="hero-clipboard-document-mini"
        copy={elem(@place, 1)}
        on_pick={copied(@place)}
      >
        Copy {elem(@place, 0)}
      </:item>
      <%!-- What hovering says on the desk, for a long press on the phone. --%>
      <:note>
        <p id="artifacts-ctx-at" class="px-1.5 text-meta text-graphite tabular-nums">
          {if Artifacts.updated?(@row), do: "Updated", else: "Made"} {Stamp.exact(@row.at)}
        </p>
      </:note>
    </.context_menu>
    """
  end

  @doc "What Copy puts on the clipboard, and what it is called."
  def place(%{url: "" <> url}), do: {"link", url}
  # Where its copy is unpacked is Ontic's own.
  def place(%{kept_from: _machine}), do: nil
  def place(%{path: "" <> path}), do: {"path", path}
  def place(_row), do: nil

  @doc "What an artifact of a retired machine says in place of its path."
  @spec from_copy() :: String.t()
  def from_copy, do: "Opens from the copy on #{Ontic.Instances.name()}"

  @doc "The page says what was copied. The sheet's own hook writes the text inside the click."
  def copied({what, _text}), do: JS.push("shell_copied", value: %{what: what})

  defp elsewhere_words(%{url: "" <> url} = row) do
    if WebLink.url(url),
      do: site_words(row),
      else: "Its address is #{url}. Ontic opens only http and https addresses."
  end

  defp elsewhere_words(row), do: site_words(row)

  defp site_words(%{provider: "claude_artifact"}),
    do: "Claude shows its artifacts only on its own site. Open it in the browser to see it."

  defp site_words(%{provider: "codex_site", url: _}),
    do: "This site runs on its own address. Open it in the browser to see it."

  defp site_words(%{provider: "codex_site"}),
    do: "This version is saved and has no address yet. It gets one once Codex deploys it."

  defp site_words(%{url: _}), do: "Open it in the browser to see it."
  defp site_words(_row), do: "There is no preview for this kind of file."

  @doc "What `<.failure>` tells Diagnose about a read that failed."
  def failure(records, words) do
    %{
      what: "Reading an artifact",
      error: words,
      at: DateTime.utc_now(),
      records: records,
      modules: ["Ontic.Artifacts", "Ontic.Artifacts.Exoterm", "OnticWeb.ArtifactComponents"]
    }
  end

  defp records(row) do
    for {name, key} <- [{"artifact", :external_id}, {"file", :path}, {"session", :session_id}],
        value = row[key],
        do: {name, to_string(value)}
  end
end
