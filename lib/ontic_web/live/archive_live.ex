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

  @page 100
  @fold 1_500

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
  def mount(%{"slug" => slug}, _session, socket) do
    case Projects.get_by_slug(slug, as: :owner) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, "No project has the short name #{slug}.")
         |> push_navigate(to: ~p"/projects")}

      project ->
        archive = Archive.for_project(project)

        socket =
          socket
          |> assign(
            project: project,
            archive: archive,
            total: 0,
            first: 0,
            last: 0,
            slice_pending?: false
          )
          |> assign(index: nil, expanded: %{})
          |> stream_configure(:records, dom_id: &("r-" <> &1.uuid))
          |> stream(:records, [])

        {:ok, open(socket, archive)}
    end
  end

  defp open(socket, nil), do: assign(socket, state: :empty)

  defp open(socket, archive) do
    files = Enum.sort_by(archive.files, & &1.name)

    case Enum.reject(files, &File.regular?(&1.path)) do
      [] ->
        socket = assign(socket, state: :loading)

        if connected?(socket) do
          start_async(socket, :index, fn ->
            with {:ok, index} <- IndexCache.open(archive.id, files, &index/1),
                 last = min(@page, index.count),
                 {:ok, page_records} <- read_records_slice(index, archive, 0, last) do
              {:ok, %{index: index, last: last, records: page_records}}
            end
          end)
        else
          socket
        end

      missing ->
        assign(socket, state: {:missing, Enum.map(missing, & &1.name)})
    end
  end

  ## The index

  # Each record as {file, offset, bytes, uuid}, in file order, a uuid kept
  # once. Lines decode in parallel batches; no record text is kept.
  defp index(files) do
    with {:ok, groups} <- map_ok(files, &file_entries/1) do
      groups |> Enum.concat() |> Enum.uniq_by(&elem(&1, 3))
    end
  end

  defp file_entries(file) do
    ArchiveFile.open(file, fn io -> {:ok, entries(io, file.path)} end)
  end

  defp entries(io, path) do
    ArchiveFile.lines(io)
    |> Stream.transform(0, fn line, offset -> {[{offset, line}], offset + byte_size(line)} end)
    |> Stream.chunk_every(1_000)
    |> Task.async_stream(fn batch -> Enum.flat_map(batch, &entry(path, &1)) end,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, entries} -> entries end)
  end

  # The uuid is copied out of the line, so the index holds no record text.
  defp entry(path, {offset, line}) do
    case Jason.decode(line) do
      {:ok, %{"uuid" => uuid}} when is_binary(uuid) and uuid != "" ->
        [{path, offset, byte_size(line), :binary.copy(uuid)}]

      _ ->
        []
    end
  end

  @impl Phoenix.LiveView
  def handle_async(
        :index,
        {:ok, {:ok, %{index: index, last: last, records: page_records}}},
        socket
      ) do
    {:noreply,
     socket
     |> assign(
       state: :ready,
       index: index,
       total: index.count,
       first: 0,
       last: last,
       expanded: %{},
       slice_pending?: false
     )
     |> stream(:records, page_records, reset: true)}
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

  # A read that failed: the file-missing state when a file has left the
  # archive dir, else the error, in place of the records.
  defp unreadable(socket, reason) do
    if socket.assigns.index, do: IndexCache.invalidate(socket.assigns.index.token)
    socket = stream(socket, :records, [], reset: true)

    case Enum.reject(socket.assigns.archive.files, &File.regular?(&1.path)) do
      [] -> assign(socket, state: {:error, read_error(reason)})
      missing -> assign(socket, state: {:missing, Enum.map(missing, & &1.name)})
    end
  end

  # Resets the stream to the page that starts at index `from`.
  defp page_at(socket, from) do
    last = min(from + @page, socket.assigns.total)

    case records(socket, from, last) do
      {:ok, records} ->
        socket
        |> assign(first: from, last: last, expanded: %{})
        |> stream(:records, records, reset: true)

      {:error, reason} ->
        unreadable(socket, reason)
    end
  end

  # The records from index `from` up to `last`, read at their indexed
  # offsets, or {:error, reason} when a file vanished or changed since.
  defp records(_socket, from, last) when from >= last, do: {:ok, []}

  defp records(%{assigns: %{index: index, archive: archive}}, from, last),
    do: read_records_slice(index, archive, from, last)

  defp read_records_slice(_index, _archive, from, last) when from >= last, do: {:ok, []}

  defp read_records_slice(index, archive, from, last) do
    with {:ok, token} <- cache_token_for(index, archive),
         {:ok, rows} <- map_ok(from..(last - 1), &indexed_row(token, &1)) do
      rows
      |> Enum.chunk_by(fn {_i, {path, _offset, _bytes, _uuid}} -> path end)
      |> map_ok(&read_group(&1, archive, %{}))
      |> case do
        {:ok, groups} -> {:ok, Enum.concat(groups)}
        error -> error
      end
    end
  end

  defp cache_token(%{assigns: %{index: index, archive: archive}}),
    do: cache_token_for(index, archive)

  defp cache_token_for(index, archive) do
    if IndexCache.present?(index.token) do
      {:ok, index.token}
    else
      files = Enum.sort_by(archive.files, & &1.name)

      with {:ok, fresh} <- IndexCache.open(archive.id, files, &index/1) do
        if fresh.fingerprint == index.fingerprint,
          do: {:ok, fresh.token},
          else: {:error, :changed}
      end
    end
  end

  defp indexed_row(token, i) do
    case IndexCache.row(token, i) do
      {:ok, row} -> {:ok, {i, row}}
      :error -> {:error, :changed}
    end
  end

  defp read_group([{_i, {path, _o, _b, _u}} | _] = group, archive, expanded) do
    file = Enum.find(archive.files, &(&1.path == path))

    ArchiveFile.open(file, fn fd ->
      map_ok(group, fn {i, {_path, offset, bytes, uuid}} ->
        with {:ok, map} <- read_record(fd, offset, bytes, uuid),
             do:
               {:ok,
                record(i, uuid, map, archive.handover_from, Map.get(expanded, uuid, MapSet.new()))}
      end)
    end)
  end

  defp read_record(fd, offset, bytes, uuid) do
    case :file.pread(fd, offset, bytes) do
      {:ok, line} when byte_size(line) == bytes ->
        case Jason.decode(line) do
          {:ok, %{"uuid" => ^uuid} = map} -> {:ok, map}
          _other -> {:error, :changed}
        end

      {:error, reason} ->
        {:error, reason}

      _short ->
        {:error, :changed}
    end
  end

  # Maps `fun` over `list` in order, stopping at the first error.
  defp map_ok(list, fun) do
    list
    |> Enum.reduce_while({:ok, []}, fn x, {:ok, acc} ->
      case fun.(x) do
        {:ok, y} -> {:cont, {:ok, [y | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  ## Records

  defp record(i, uuid, map, from, expanded) do
    blocks = blocks(map)

    %{
      uuid: uuid,
      n: i + 1,
      at: Ontic.Backfill.Records.parse_time(map["timestamp"]),
      who: who(map, blocks, from),
      blocks: Enum.with_index(blocks, &fold(&1, &2, expanded))
    }
  end

  defp fold(block, i, expanded) do
    count = String.length(block.text)
    folded? = block.kind == :thinking or count > @fold
    open? = MapSet.member?(expanded, i)

    text =
      cond do
        not folded? or open? -> block.text
        block.kind == :thinking -> ""
        true -> block.text |> String.slice(0, 180) |> :binary.copy()
      end

    Map.merge(block, %{text: text, count: count, index: i, folded?: folded?, open?: open?})
  end

  defp who(%{"type" => "assistant"}, _blocks, from), do: from || "Claude"

  defp who(%{"type" => "user"}, blocks, _from) do
    if blocks != [] and Enum.all?(blocks, &(&1.kind == :result)), do: "Tool result", else: "You"
  end

  defp who(%{"type" => type}, _blocks, _from) when is_binary(type), do: String.capitalize(type)
  defp who(_map, _blocks, _from), do: "Record"

  defp blocks(%{"message" => %{"content" => content}}), do: content_blocks(content)
  defp blocks(%{"summary" => text}) when is_binary(text), do: [text(text)]
  defp blocks(%{"content" => text}) when is_binary(text), do: [text(text)]
  defp blocks(%{"text" => text}) when is_binary(text), do: [text(text)]

  defp blocks(map) do
    rest =
      Map.drop(
        map,
        ~w(uuid parentUuid timestamp type sessionId cwd version gitBranch userType isSidechain)
      )

    [%{kind: :raw, title: nil, text: Jason.encode!(rest, pretty: true)}]
  end

  defp text(text), do: %{kind: :text, title: nil, text: text}

  defp content_blocks(text) when is_binary(text), do: [text(text)]
  defp content_blocks(list) when is_list(list), do: Enum.flat_map(list, &block/1)

  defp content_blocks(other),
    do: [%{kind: :raw, title: nil, text: Jason.encode!(other, pretty: true)}]

  # A block whose text or name is not a string (a null thinking, say) falls
  # through to the raw block, so it shows as the file holds it.
  defp block(%{"type" => "text", "text" => text}) when is_binary(text), do: [text(text)]

  defp block(%{"type" => "thinking", "thinking" => text}) when is_binary(text),
    do: [%{kind: :thinking, title: "Thinking", text: text}]

  defp block(%{"type" => "tool_use", "name" => name} = b) when is_binary(name),
    do: [%{kind: :tool, title: name, text: Jason.encode!(b["input"] || %{}, pretty: true)}]

  defp block(%{"type" => "tool_result"} = b),
    do: [%{kind: :result, title: "Result", text: result_text(b["content"])}]

  defp block(%{"type" => "image"}), do: [%{kind: :raw, title: nil, text: "[an image]"}]
  defp block(other), do: [%{kind: :raw, title: nil, text: Jason.encode!(other, pretty: true)}]

  defp result_text(nil), do: ""
  defp result_text(text) when is_binary(text), do: text

  defp result_text(list) when is_list(list) do
    Enum.map_join(list, "\n", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      %{"type" => "image"} -> "[an image]"
      other -> Jason.encode!(other)
    end)
  end

  defp result_text(other), do: Jason.encode!(other)

  ## Events

  @impl Phoenix.LiveView
  def handle_event(
        "more",
        _params,
        %{assigns: %{state: :ready, slice_pending?: false}} = socket
      ) do
    %{last: last, total: total, index: index, archive: archive} = socket.assigns
    next = min(last + @page, total)

    if next > last do
      {:noreply,
       socket
       |> assign(slice_pending?: true)
       |> start_async(:archive_slice, fn ->
         with {:ok, page_records} <- read_records_slice(index, archive, last, next) do
           {:ok, {:more, next, page_records}}
         end
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event(
        "earlier",
        _params,
        %{assigns: %{state: :ready, slice_pending?: false}} = socket
      ) do
    %{first: first, index: index, archive: archive} = socket.assigns
    from = max(first - @page, 0)

    if from < first do
      {:noreply,
       socket
       |> assign(slice_pending?: true)
       |> start_async(:archive_slice, fn ->
         with {:ok, page_records} <- read_records_slice(index, archive, from, first) do
           {:ok, {:earlier, from, page_records}}
         end
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("jump", %{"uuid" => uuid}, %{assigns: %{state: :ready}} = socket) do
    %{first: first, last: last} = socket.assigns

    with {:ok, token} <- cache_token(socket),
         {:ok, i} <- IndexCache.position(token, uuid) do
      if i >= first and i < last,
        do: {:reply, %{found: true}, socket},
        else: {:reply, %{found: true}, page_at(socket, max(i - 10, 0))}
    else
      :error ->
        {:reply, %{found: false},
         put_flash(socket, :error, "That message is not in this archive.")}

      {:error, reason} ->
        {:reply, %{found: false}, unreadable(socket, reason)}
    end
  end

  def handle_event("toggle-block", %{"uuid" => uuid, "block" => block}, socket)
      when socket.assigns.state == :ready do
    %{first: first, last: last, archive: archive, expanded: expanded} = socket.assigns

    with {block, ""} when block >= 0 <- Integer.parse(block),
         {:ok, token} <- cache_token(socket),
         {:ok, i} when i >= first and i < last <- IndexCache.position(token, uuid),
         {:ok, row} <- indexed_row(token, i) do
      open = Map.get(expanded, uuid, MapSet.new())

      open =
        if MapSet.member?(open, block),
          do: MapSet.delete(open, block),
          else: MapSet.put(open, block)

      expanded =
        if MapSet.size(open) == 0,
          do: Map.delete(expanded, uuid),
          else: Map.put(expanded, uuid, open)

      case read_group([row], archive, expanded) do
        {:ok, [record]} ->
          {:noreply, socket |> assign(expanded: expanded) |> stream_insert(:records, record)}

        {:error, reason} ->
          {:noreply, unreadable(socket, reason)}
      end
    else
      {:error, reason} when is_atom(reason) and reason != :error ->
        {:noreply, unreadable(socket, reason)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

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
          title={Ontic.Backfill.archive_label(@project)}
        >
          <:description :if={@archive}>
            <%= if @archive.first_at do %>
              {days(@archive.first_at, @archive.last_at)}. Read only.
            <% else %>
              Read only.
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
                  failure={
                    %{
                      what: "Reading #{@project.name}'s archive",
                      error: message,
                      records: [{"project", @project.id}],
                      modules: ["OnticWeb.ArchiveLive", "Ontic.Archive"]
                    }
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
                Show the next {min(100, @total - @last)}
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
              <div class="flex gap-3">
                <dt class="w-16 shrink-0 text-graphite">From</dt>
                <dd class="text-ink-2">{Ontic.Identity.archive_source()}</dd>
              </div>
              <div class="flex gap-3">
                <dt class="w-16 shrink-0 text-graphite">Files</dt>
                <dd class="grid min-w-0 gap-0.5 text-ink-2">
                  <span :for={f <- @archive.files} class="break-all">
                    {f.name}, <span class="whitespace-nowrap">{size(f.size)}</span>
                    <span class="whitespace-nowrap">{ArchiveFile.protection(f)}</span>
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

  # Why the records could not be read, in words: :changed means a file no
  # longer matches the index this page built when it opened.
  defp read_error(:changed),
    do: "An archive file changed. Check the copy against the original before using it."

  defp read_error(reason) when is_atom(reason),
    do: "Could not read the archive: #{:file.format_error(reason)}. Reload the page."

  defp read_error(_reason), do: "Could not read the archive. Reload the page."

  defp archive_folder(%{files: [file | _]}), do: Path.dirname(file.path)
  defp archive_folder(_archive), do: "the project's archive folder"
end
