defmodule OnticWeb.ArchiveLive do
  @moduledoc """
  The archive reader at /projects/:slug/archive
  (ontic.handover.archive_reader_unredacted): the records of the project's
  imported archive in file order, read straight from the frozen files under
  `Ontic.Paths`, so the owner reads them verbatim. Each record carries the DOM
  id r-<record uuid>; #open-archive on the Handover tab's Archive row links
  here, and Open on an archive_turn source links to its first record
  (`source_href/2`).

  The page indexes the files once, beside the page: each line's byte offset
  and uuid, with no text kept, so an archive of tens of thousands of records
  opens fast and pages through a stream 100 records at a time, down as they
  scroll and up with Show earlier. A followed #r-<uuid> loads the page
  around that record and scrolls to it.

  /instances/:instance/projects/:slug/archive reads the archive of a project on a linked machine
  the same way, a page at a time over the link (`OnticWeb.LinkedArchive`), and keeps none of it.

  It is routed only inside the signed-in live_session on the browser
  endpoint (ontic.handover.archive_reader_owner_only), and no agent route or
  tool serves it. A file missing from the archive dir, at mount or when a
  later page reads it, renders a state that names it, and the archive row
  stays as it was (ontic.handover.archive_reader_file_missing).
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page: 1, page_head: 1]
  import OnticWeb.ProjectComponents, only: [day: 1, days: 2, size: 1, number: 1, stamp: 1]

  alias Ontic.{Archive, Projects}
  alias Ontic.Archive.{ArchiveFile, IndexCache}
  alias Ontic.Ontology.Source
  alias OnticWeb.{ArchiveReader, LinkedArchive}

  @page ArchiveReader.page()

  @doc """
  Open on an archive_turn source: the reader at the first record of the
  source's range, or nil for any other source.
  """
  @spec source_href(Projects.Project.t(), Source.t()) :: String.t() | nil
  def source_href(%{slug: slug}, %Source{kind: :archive_turn, locator: locator}) do
    locator = locator || %{}

    case locator["first_uuid"] || locator["uuid"] do
      uuid when is_binary(uuid) -> "/projects/#{slug}/archive#r-#{uuid}"
      _ -> "/projects/#{slug}/archive"
    end
  end

  def source_href(_project, _source), do: nil

  @impl Phoenix.LiveView
  def mount(%{"instance" => instance, "slug" => slug}, _session, socket) do
    {:ok,
     socket
     |> blank()
     |> assign(there: {instance, slug}, project: nil, archive: nil, title: "Archive")
     |> open()}
  end

  def mount(%{"slug" => slug}, _session, socket) do
    case Projects.get_by_slug(slug, as: :owner) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, "No project has the short name #{slug}.")
         |> push_navigate(to: ~p"/projects")}

      project ->
        {:ok,
         socket
         |> blank()
         |> assign(
           project: project,
           archive: Archive.for_project(project),
           title: Ontic.Backfill.archive_label(project)
         )
         |> open()}
    end
  end

  defp blank(socket) do
    socket
    |> assign(there: nil, index: nil, total: 0, first: 0, last: 0)
    |> assign(expanded: %{}, slice_pending?: false)
    |> stream_configure(:records, dom_id: &("r-" <> &1.uuid))
    |> stream(:records, [])
  end

  defp open(%{assigns: %{there: {instance, slug}}} = socket),
    do: index(socket, fn -> LinkedArchive.open(instance, slug) end)

  defp open(%{assigns: %{archive: nil}} = socket), do: assign(socket, state: :empty)

  defp open(%{assigns: %{archive: archive}} = socket) do
    case ArchiveReader.missing(archive) do
      [] ->
        index(socket, fn ->
          with {:ok, index} <- ArchiveReader.open(archive),
               last = min(@page, index.count),
               {:ok, records} <- ArchiveReader.slice(index, archive, 0, last) do
            {:ok, %{index: index, total: index.count, last: last, records: records}}
          end
        end)

      missing ->
        assign(socket, state: {:missing, missing})
    end
  end

  defp index(socket, read) do
    socket = assign(socket, state: :loading)
    if connected?(socket), do: start_async(socket, :index, read), else: socket
  end

  # The records from `from` up to `last`, for a task beside the page.
  defp reader(%{there: {instance, slug}}, from, last),
    do: fn -> LinkedArchive.slice(instance, slug, from, last) end

  defp reader(%{index: index, archive: archive}, from, last),
    do: fn -> ArchiveReader.slice(index, archive, from, last) end

  @impl Phoenix.LiveView
  def handle_async(:index, {:ok, {:ok, %{archive: nil}}}, socket),
    do: {:noreply, assign(socket, state: :empty)}

  def handle_async(:index, {:ok, {:ok, %{records: records} = found}}, socket) do
    {:noreply,
     socket
     |> assign(Map.take(found, [:index, :archive, :title, :total, :last]))
     |> assign(state: :ready, first: 0, expanded: %{}, slice_pending?: false)
     |> stream(:records, records, reset: true)}
  end

  def handle_async(:index, {:ok, {:error, reason}}, socket),
    do: {:noreply, unreadable(socket, reason)}

  def handle_async(:index, {_status, reason}, socket), do: {:noreply, unreadable(socket, reason)}

  def handle_async(:archive_slice, {:ok, {:ok, {:more, next, page_records}}}, socket) do
    {:noreply,
     socket
     |> assign(last: next, slice_pending?: false)
     |> stream(:records, page_records)}
  end

  def handle_async(:archive_slice, {:ok, {:ok, {:earlier, from, page_records}}}, socket) do
    {:noreply,
     socket
     |> assign(first: from, slice_pending?: false)
     |> stream(:records, Enum.reverse(page_records), at: 0)}
  end

  def handle_async(:archive_slice, {:ok, {:error, reason}}, socket),
    do: {:noreply, socket |> assign(slice_pending?: false) |> unreadable(reason)}

  def handle_async(:archive_slice, {:exit, :shutdown}, socket),
    do: {:noreply, assign(socket, slice_pending?: false)}

  def handle_async(:archive_slice, {:exit, {:shutdown, _reason}}, socket),
    do: {:noreply, assign(socket, slice_pending?: false)}

  def handle_async(:archive_slice, {:exit, reason}, socket),
    do: {:noreply, socket |> assign(slice_pending?: false) |> unreadable(reason)}

  # The page around a record of a linked machine, and a record of it with other blocks open.
  def handle_async(:archive_page, {:ok, {:ok, %{records: records} = found}}, socket) do
    {:noreply,
     socket
     |> assign(Map.take(found, [:first, :last, :total]))
     |> assign(expanded: %{})
     |> stream(:records, records, reset: true)}
  end

  def handle_async(:archive_page, {:ok, :none}, socket), do: {:noreply, not_in(socket)}

  def handle_async({:archive_block, uuid}, {:ok, {:ok, {open, record}}}, socket) do
    {:noreply,
     socket
     |> assign(expanded: expanded(socket.assigns.expanded, uuid, open))
     |> stream_insert(:records, record)}
  end

  # What stands there stays.
  def handle_async(_page_or_block, answer, socket) do
    why =
      with {:ok, {:error, why}} when is_binary(why) <- answer,
           do: why,
           else: (_ -> ArchiveReader.why(nil))

    {:noreply, put_flash(socket, :error, why)}
  end

  # A read that failed: the file-missing state when a file has left the
  # archive dir, else the error, in place of the records.
  defp unreadable(%{assigns: %{there: {_instance, _slug}}} = socket, reason) do
    why = if is_binary(reason), do: reason, else: ArchiveReader.why(nil)
    socket |> stream(:records, [], reset: true) |> assign(state: {:error, why})
  end

  defp unreadable(socket, reason) do
    if socket.assigns.index, do: IndexCache.invalidate(socket.assigns.index.token)
    socket = stream(socket, :records, [], reset: true)

    case ArchiveReader.missing(socket.assigns.archive) do
      [] -> assign(socket, state: {:error, ArchiveReader.why(reason)})
      missing -> assign(socket, state: {:missing, missing})
    end
  end

  # Resets the stream to the page that starts at index `from`.
  defp page_at(%{assigns: %{index: index, archive: archive}} = socket, from) do
    last = min(from + @page, socket.assigns.total)

    case ArchiveReader.slice(index, archive, from, last) do
      {:ok, records} ->
        socket
        |> assign(first: from, last: last, expanded: %{})
        |> stream(:records, records, reset: true)

      {:error, reason} ->
        unreadable(socket, reason)
    end
  end

  defp not_in(socket), do: put_flash(socket, :error, "That message is not in this archive.")

  ## Events

  @impl Phoenix.LiveView
  def handle_event(
        "more",
        _params,
        %{assigns: %{state: :ready, slice_pending?: false}} = socket
      ) do
    %{last: last, total: total} = socket.assigns
    next = min(last + @page, total)

    if next > last,
      do: {:noreply, slice(socket, last, next, {:more, next})},
      else: {:noreply, socket}
  end

  def handle_event(
        "earlier",
        _params,
        %{assigns: %{state: :ready, slice_pending?: false}} = socket
      ) do
    %{first: first} = socket.assigns
    from = max(first - @page, 0)

    if from < first,
      do: {:noreply, slice(socket, from, first, {:earlier, from})},
      else: {:noreply, socket}
  end

  # The hook scrolls to the record once the page around it is there.
  def handle_event(
        "jump",
        %{"uuid" => uuid},
        %{assigns: %{state: :ready, there: {name, slug}}} = socket
      ) do
    {:reply, %{found: true},
     start_async(socket, :archive_page, fn -> LinkedArchive.around(name, slug, uuid) end)}
  end

  def handle_event("jump", %{"uuid" => uuid}, %{assigns: %{state: :ready}} = socket) do
    %{first: first, last: last, index: index, archive: archive} = socket.assigns

    case ArchiveReader.position(index, archive, uuid) do
      {:ok, i} when i >= first and i < last ->
        {:reply, %{found: true}, socket}

      {:ok, i} ->
        {:reply, %{found: true}, page_at(socket, max(i - 10, 0))}

      :error ->
        {:reply, %{found: false}, not_in(socket)}

      {:error, reason} ->
        {:reply, %{found: false}, unreadable(socket, reason)}
    end
  end

  def handle_event("toggle-block", %{"uuid" => uuid, "block" => block}, socket)
      when socket.assigns.state == :ready do
    case Integer.parse(block) do
      {block, ""} when block >= 0 ->
        open = Map.get(socket.assigns.expanded, uuid, MapSet.new())

        open =
          if MapSet.member?(open, block),
            do: MapSet.delete(open, block),
            else: MapSet.put(open, block)

        {:noreply, block(socket, uuid, open)}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp slice(socket, from, last, {way, at}) do
    read = reader(socket.assigns, from, last)

    socket
    |> assign(slice_pending?: true)
    |> start_async(:archive_slice, fn ->
      with {:ok, records} <- read.(), do: {:ok, {way, at, records}}
    end)
  end

  defp block(%{assigns: %{there: {instance, slug}}} = socket, uuid, open) do
    start_async(socket, {:archive_block, uuid}, fn ->
      with {:ok, record} <- LinkedArchive.record(instance, slug, uuid, open),
           do: {:ok, {open, record}}
    end)
  end

  defp block(socket, uuid, open) do
    %{first: first, last: last, index: index, archive: archive} = socket.assigns

    with {:ok, i} when i >= first and i < last <- ArchiveReader.position(index, archive, uuid),
         {:ok, record} <- ArchiveReader.record(index, archive, i, open) do
      socket
      |> assign(expanded: expanded(socket.assigns.expanded, uuid, open))
      |> stream_insert(:records, record)
    else
      {:error, reason} -> unreadable(socket, reason)
      _elsewhere -> socket
    end
  end

  defp expanded(expanded, uuid, open),
    do:
      if(MapSet.size(open) == 0,
        do: Map.delete(expanded, uuid),
        else: Map.put(expanded, uuid, open)
      )

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page width={:work}>
        <.page_head
          crumbs={@crumbs}
          title={@title}
        >
          <:description :if={@archive}>
            <%= if @archive.first_at do %>
              {days(@archive.first_at, @archive.last_at)}. {read_only(@there)}
            <% else %>
              {read_only(@there)}
            <% end %>
          </:description>
        </.page_head>

        <div class="desk:flex desk:items-start desk:gap-8">
          <div class="min-w-0 flex-1">
            <%= case @state do %>
              <% :empty -> %>
                <.empty_state id="archive-empty" icon="hero-archive-box">
                  No archive imported yet.
                  <.link
                    :if={@project}
                    navigate={
                      "/projects/#{@project.slug}?tab=" <>
                        if(@project.handover_from, do: "handover", else: "backfill")
                    }
                    class="font-semibold text-ink hover:underline"
                  >
                    {if(@project.handover_from,
                      do: "Import it on the Handover tab.",
                      else: "Import sessions on the Backfill tab."
                    )}
                  </.link>
                </.empty_state>
              <% :loading -> %>
                <p
                  id="archive-loading"
                  class="flex items-center gap-2.5 rounded-xl border border-line bg-raised px-5 py-6 text-body-sm text-graphite shadow-hairline"
                >
                  <.spinner size="lg" /> Loading the conversation
                </p>
              <% {:missing, names} -> %>
                <div
                  id="archive-missing"
                  role="alert"
                  class="rounded-xl border border-line bg-raised px-5 py-6 text-body-sm text-ink-2"
                >
                  <p class="flex items-start gap-2">
                    <.icon
                      name="hero-exclamation-triangle-mini"
                      class="mt-0.5 size-4.5 shrink-0 text-stuck-ink"
                    />
                    <span>
                      <b class="font-semibold text-ink">{Enum.join(names, ", ")}</b>
                      {if(length(names) == 1, do: "is", else: "are")} missing from the project's archive folder, so Ontic cannot show the conversation.
                    </span>
                  </p>
                  <p class="mt-2 pl-6.5 text-meta text-graphite">
                    Put {if(length(names) == 1, do: "the file", else: "the files")} back in
                    <span class="break-all font-mono text-code">{archive_folder(@archive)}</span>
                    and reload the page.
                  </p>
                </div>
              <% {:error, message} -> %>
                <.failure
                  id="archive-read-error"
                  linked={@there != nil}
                  failure={
                    if @project,
                      do: %{
                        what: "Reading #{@project.name}'s archive",
                        error: message,
                        records: [{"project", @project.id}],
                        modules: ["OnticWeb.ArchiveLive", "Ontic.Archive"]
                      },
                      else: %{}
                  }
                >
                  {message}
                </.failure>
              <% :ready -> %>
                <.button
                  :if={@first > 0}
                  id="archive-earlier"
                  intent={:tertiary}
                  size="sm"
                  phx-click="earlier"
                  disabled={@slice_pending?}
                  class="mb-2"
                >
                  <.icon name="hero-chevron-up-mini" class="size-4" /> Show earlier messages
                </.button>
            <% end %>

            <%!-- The anchor hook sits on a wrapper: phx-viewport-bottom gives
                 #archive-records LiveView's own scroll hook, which replaces any other. --%>
            <div
              :if={@state == :ready}
              id="archive-reader"
              phx-hook=".ArchiveAnchor"
              data-first={@first}
            >
              <%!-- Archive entries are text in the transcript reader. --%>
              <div
                id="archive-records"
                phx-update="stream"
                data-no-menu
                phx-viewport-bottom={@last < @total && "more"}
                class="flex flex-col"
              >
                <article
                  :for={{dom_id, r} <- @streams.records}
                  id={dom_id}
                  class="flex scroll-mt-6 gap-3 border-t border-l-2 border-t-line border-l-transparent py-3.5 pr-2 transition-colors duration-(--o-dur-settle) first:border-t-transparent data-hit:border-l-ink-2 data-hit:bg-well"
                >
                  <a
                    href={"#" <> dom_id}
                    class="w-12 shrink-0 pt-0.5 text-right text-meta text-graphite tabular-nums hover:text-ink"
                    aria-label={"Record #{r.n}"}
                  >
                    {r.n}
                  </a>
                  <div class="grid min-w-0 flex-1 gap-1.5">
                    <p class="flex flex-wrap items-baseline gap-x-2 text-meta">
                      <b class="font-semibold text-ink">{r.who}</b>
                      <time :if={r.at} class="text-graphite tabular-nums">{stamp(r.at)}</time>
                    </p>
                    <.record_block :for={b <- r.blocks} block={b} uuid={r.uuid} speaker={r.who} />
                  </div>
                </article>
              </div>
            </div>

            <div
              :if={@state == :ready and @last < @total}
              class="mt-3 flex items-center justify-between gap-3"
            >
              <span class="text-meta text-graphite tabular-nums">
                {number(@last)} of {number(@total)} messages
              </span>
              <.button id="archive-more" size="sm" phx-click="more" disabled={@slice_pending?}>
                Show next {min(100, @total - @last)}
              </.button>
            </div>
          </div>

          <aside
            :if={@archive}
            id="archive-record"
            aria-label="Archive record"
            class="mt-6 rounded-xl border border-line bg-raised px-4 py-3.5 shadow-hairline desk:sticky desk:top-6 desk:mt-0 desk:w-72 desk:shrink-0"
          >
            <h2 class="mb-2 text-body-sm font-semibold">Archive</h2>
            <dl class="grid gap-1.5 text-meta">
              <div :if={@there == nil} class="flex gap-3">
                <dt class="w-16 shrink-0 text-graphite">From</dt>
                <dd class="text-ink-2">{Ontic.Identity.archive_source()}</dd>
              </div>
              <div class="flex gap-3">
                <dt class="w-16 shrink-0 text-graphite">Files</dt>
                <dd class="grid min-w-0 gap-0.5 text-ink-2">
                  <span :for={f <- @archive.files} class="break-all">
                    {f.name}, <span class="whitespace-nowrap">{size(f.size)}</span>
                    <span class="whitespace-nowrap">
                      {protection(f)}
                    </span>
                  </span>
                </dd>
              </div>
              <div class="flex gap-3">
                <dt class="w-16 shrink-0 text-graphite">Imported</dt>
                <dd class="text-ink-2">{day(@archive.inserted_at)}</dd>
              </div>
            </dl>
          </aside>
        </div>
      </.page>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ArchiveAnchor">
        import {pushAside} from "@/js/push_aside.js"
        // A followed #r-<uuid> (from a source's Open or a record number):
        // asks the page for that record's page when it is not loaded, then
        // scrolls it into view and marks it with data-hit. On prepend
        // ("Show earlier messages"), restores scroll synchronously in
        // beforeUpdate/updated so the viewport never jumps.
        export default {
          mounted() {
            this.onHash = () => this.land(true)
            this.preAnchor = null
            window.addEventListener("hashchange", this.onHash)
            requestAnimationFrame(() => this.land(false))
          },
          beforeUpdate() {
            const first = this.el.querySelector("#archive-records article")
            const firstIdx = Number(this.el.dataset.first || 0)
            if (first && Number.isFinite(firstIdx)) {
              this.preAnchor = {
                first,
                top: first.getBoundingClientRect().top,
                firstIdx
              }
            } else {
              this.preAnchor = null
            }
          },
          updated() {
            const anchor = this.preAnchor
            this.preAnchor = null
            const nextFirst = Number(this.el.dataset.first || 0)
            if (
              anchor &&
              Number.isFinite(nextFirst) &&
              nextFirst < anchor.firstIdx &&
              anchor.first.isConnected &&
              this.el.querySelector("#archive-records article") !== anchor.first
            ) {
              const scroller = document.getElementById("main")
              if (scroller) {
                scroller.scrollTop += anchor.first.getBoundingClientRect().top - anchor.top
              }
            }
            this.land(false)
          },
          destroyed() { window.removeEventListener("hashchange", this.onHash) },
          land(again) {
            const hash = window.location.hash
            if (!/^#r-\S+$/.test(hash) || (!again && this.landed === hash)) return
            const record = document.getElementById(hash.slice(1))
            if (!record) {
              if (this.asked === hash) return
              this.asked = hash
              pushAside("jump", {uuid: hash.slice(3)}).then(() => requestAnimationFrame(() => this.land(true)), () => {})
              return
            }
            this.landed = hash
            this.el.querySelectorAll("[data-hit]").forEach(el => this.js().removeAttribute(el, "data-hit"))
            this.js().setAttribute(record, "data-hit", "")
            const still = window.matchMedia("(prefers-reduced-motion: reduce)").matches
            record.scrollIntoView({block: "start", behavior: still ? "auto" : "smooth"})
          }
        }
      </script>
    </Layouts.app>
    """
  end

  defp read_only({instance, _slug}), do: "Read only, on #{instance}."
  defp read_only(nil), do: "Read only."

  attr :block, :map, required: true
  attr :uuid, :string, required: true
  attr :speaker, :string, required: true

  defp record_block(%{block: %{folded?: true}} = assigns) do
    ~H"""
    <div class="flex min-w-0 flex-wrap items-center gap-2 rounded-md border border-line bg-well px-2.5 py-2">
      <p class="mr-auto text-meta font-normal text-graphite tabular-nums">
        <span
          :if={@block.kind != :text and block_title(@block) != @speaker}
          class="mr-1 font-medium text-ink-2"
        >
          {block_title(@block)}
        </span>
        {number(@block.count)} characters
      </p>
      <.button
        id={"archive-block-#{@uuid}-#{@block.index}"}
        intent={:secondary}
        size="sm"
        aria-expanded={to_string(@block.open?)}
        phx-click="toggle-block"
        phx-value-uuid={@uuid}
        phx-value-block={@block.index}
      >
        {disclosure(@block)}
      </.button>
      <pre
        :if={@block.text != ""}
        class={[
          "min-w-0 basis-full whitespace-pre-wrap wrap-anywhere text-body-sm text-ink",
          if(@block.kind == :text, do: "font-sans", else: "font-mono")
        ]}
        phx-no-format
      >{@block.text}<%= if not @block.open?, do: "…" %></pre>
    </div>
    """
  end

  defp record_block(%{block: %{kind: :text}} = assigns) do
    ~H"""
    <p class="text-body-sm break-words whitespace-pre-wrap text-ink">{@block.text}</p>
    """
  end

  defp record_block(assigns) do
    ~H"""
    <details
      open
      class="group/block rounded-md border border-line bg-well"
    >
      <summary class="flex min-h-(--o-control-sm) cursor-pointer list-none items-center gap-1.5 px-2.5 text-meta font-semibold text-ink-2">
        <.icon
          name="hero-chevron-right-micro"
          class="size-3.5 transition-transform group-open/block:rotate-90"
        />
        {block_title(@block)}
      </summary>
      <pre
        class="overflow-x-auto px-2.5 pb-2.5 font-mono text-code break-words whitespace-pre-wrap text-ink"
        phx-no-format
      >{@block.text}</pre>
    </details>
    """
  end

  defp disclosure(%{open?: true}), do: "Show less"
  defp disclosure(%{kind: kind}) when kind in [:tool, :result, :raw], do: "Show full output"
  defp disclosure(_block), do: "Show full message"

  defp block_title(%{kind: :tool, title: name}), do: "Tool call: " <> name
  defp block_title(%{kind: :result}), do: "Tool result"
  defp block_title(%{kind: :thinking}), do: "Thinking"
  defp block_title(_block), do: "Record"

  # A linked machine says how it protects its own files.
  defp protection(%{protection: words}), do: words
  defp protection(file), do: ArchiveFile.protection(file)

  defp archive_folder(%{files: [file | _]}), do: Path.dirname(file.path)
  defp archive_folder(_archive), do: "the project's archive folder"
end
