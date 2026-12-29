defmodule OnticWeb.ProjectComponents do
  @moduledoc """
  The project pages' parts (ontic.web.project): the project list rows, the
  project header with its one ink button and its phone overflow, the stats
  row whose counts open the review filters, the Overview tabs and sections,
  the review list with Confirm these N, the upload list and the project
  form. Labels and counts come from `OnticWeb.ProjectLive.Facts`.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents,
    only: [badge: 1, lamp: 1, last_heard: 1, page_bar: 1, thread_row: 1]

  alias OnticWeb.{DomainFocus, Glyphs, Rail, RailTree}

  # How many quiet threads show before Show N more.
  @quiet_shown 5

  @doc "A date in the display zone, such as \"Dec 1\"."
  @spec day(DateTime.t() | nil) :: String.t()
  def day(nil), do: ""
  def day(%DateTime{} = at), do: at |> Ontic.Stamp.local() |> Calendar.strftime("%b %-d")

  @doc "A span of days, \"Oct 20 to Oct 24\", or one day when both ends share it."
  @spec days(DateTime.t(), DateTime.t()) :: String.t()
  def days(from, to) do
    case {day(from), day(to)} do
      {same, same} -> same
      {first, last} -> "#{first} to #{last}"
    end
  end

  @doc "A time in the display zone, such as \"Dec 4, 09:10\"."
  @spec stamp(DateTime.t()) :: String.t()
  def stamp(%DateTime{} = at), do: day(at) <> ", " <> Ontic.Stamp.clock(at)

  @doc "A byte size as people read it, such as \"41.2 MB\"."
  @spec size(non_neg_integer()) :: String.t()
  def size(bytes) when bytes < 1024, do: "#{bytes} B"
  def size(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} KB"
  def size(bytes), do: "#{Float.round(bytes / (1024 * 1024), 1)} MB"

  @doc "An integer with thousands separators, such as \"4,812\"."
  @spec number(integer()) :: String.t()
  def number(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  @doc """
  One row on /projects: the project's name, its domain and kind, and its
  lead, or the machine that leads it. With `chat`, a repo project's row also offers Chat on the desktop,
  beside the link; on the phone the row stays one tap target, flat on the
  canvas over a hairline (docs/design/STYLE.md, Phone rows).
  """
  attr :project, :map, required: true
  attr :pm, :string, default: nil, doc: "what its PM goes by, from `Ontic.Projects.Lead.names/2`"
  attr :there, :map, default: nil, doc: "as in `project_head/1`"
  attr :chat, :boolean, default: false
  attr :archived, :boolean, default: false

  def project_row(assigns) do
    ~H"""
    <li class="flex items-center rounded-xl border border-line bg-raised shadow-hairline transition duration-(--o-dur-fast) hover:border-line-strong hover:shadow-xs max-desk:rounded-none max-desk:border-x-0 max-desk:border-t-0 max-desk:bg-transparent max-desk:shadow-none max-desk:hover:shadow-none">
      <.link
        navigate={"/projects/" <> @project.slug}
        id={"project-row-" <> @project.slug}
        data-row-link
        class="group flex min-h-(--o-row-lg) min-w-0 flex-1 items-center gap-3.5 rounded-xl px-4 py-3 max-desk:rounded-none max-desk:px-0 max-desk:py-2 max-desk:active:bg-hover"
      >
        <span class="grid size-9 shrink-0 place-items-center rounded-lg bg-well" aria-hidden="true">
          <Glyphs.kind_glyph kind={:project} class="size-4.5" />
        </span>
        <span class="flex min-w-0 flex-1 flex-col gap-0.5">
          <span class="flex flex-wrap items-center gap-2">
            <span class="truncate text-body font-semibold text-ink">{@project.name}</span>
            <.lamp :if={@archived} kind="quiet" variant={:text} class="shrink-0">Archived</.lamp>
          </span>
          <span
            :if={@project.description}
            id={"project-row-description-" <> @project.slug}
            class="line-clamp-2 text-meta text-ink-2"
          >
            {@project.description}
          </span>
          <span class="truncate text-meta text-graphite">
            {about(@project)}{cond do
              @there -> ", PM on #{@there.machine}."
              @pm -> ". PM: #{@pm}."
              true -> ", no PM yet."
            end}
          </span>
        </span>
        <span
          :if={@project.handover_from}
          class="hidden shrink-0 rounded-sm bg-well px-2 py-1 text-caption font-semibold text-ink-2 sm:inline"
        >
          Takes over from {@project.handover_from}
        </span>
        <.icon
          name="hero-chevron-right-mini"
          class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5"
        />
      </.link>
      <.button
        :if={@archived}
        id={"project-restore-" <> @project.slug}
        type="button"
        intent={:recovery}
        size="sm"
        phx-click="restore-project"
        phx-value-id={@project.id}
        class="mr-3 shrink-0"
      >
        Restore
      </.button>
      <.button
        :if={@chat && !@archived && @there && @there.path}
        id={"project-chat-there-" <> @project.slug}
        size="sm"
        navigate={@there.path}
        class="mr-3 max-desk:hidden"
      >
        <.icon name="hero-chat-bubble-left-right-mini" class="size-4" /> Chat on {@there.machine}
      </.button>
      <.button
        :if={@chat and not @archived and !@there}
        id={"project-chat-" <> @project.slug}
        size="sm"
        phx-click="chat-repo"
        phx-value-key={@project.repo_key}
        class="mr-3 max-desk:hidden"
      >
        <.icon name="hero-chat-bubble-left-right-mini" class="size-4" /> Chat
      </.button>
    </li>
    """
  end

  @doc """
  A local repo no project tracks yet, on /projects: its name and domain.
  The row opens its read-only sheet at /projects?repo=<key>; on the
  desktop Chat beside it starts or opens the repo's PM in one tap.
  """
  attr :entry, :map, required: true

  def repo_row(assigns) do
    assigns = assign(assigns, :dom, repo_dom(assigns.entry.repo_key))

    ~H"""
    <li class="flex items-center rounded-xl border border-line bg-raised shadow-hairline transition duration-(--o-dur-fast) hover:border-line-strong hover:shadow-xs max-desk:rounded-none max-desk:border-x-0 max-desk:border-t-0 max-desk:bg-transparent max-desk:shadow-none max-desk:hover:shadow-none">
      <.link
        patch={"/projects?" <> URI.encode_query(%{repo: @entry.repo_key})}
        id={"repo-row-" <> @dom}
        data-repo={@entry.repo_key}
        data-row-link
        class="group flex min-h-(--o-row-lg) min-w-0 flex-1 items-center gap-3.5 rounded-xl px-4 py-3 max-desk:rounded-none max-desk:px-0 max-desk:py-2 max-desk:active:bg-hover"
      >
        <span class="grid size-9 shrink-0 place-items-center rounded-lg bg-well" aria-hidden="true">
          <Glyphs.kind_glyph kind={:ticket} class="size-4.5" />
        </span>
        <span class="flex min-w-0 flex-1 flex-col gap-0.5">
          <span class="truncate text-body font-semibold text-ink">{@entry.display_name}</span>
          <span class="truncate text-meta text-graphite">
            {domain_label(@entry.domain)} repo, no PM yet.
          </span>
        </span>
        <.icon
          name="hero-chevron-right-mini"
          class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5"
        />
      </.link>
      <.button
        id={"repo-chat-" <> @dom}
        size="sm"
        phx-click="chat-repo"
        phx-value-key={@entry.repo_key}
        class="mr-3 max-desk:hidden"
      >
        <.icon name="hero-chat-bubble-left-right-mini" class="size-4" /> Chat
      </.button>
    </li>
    """
  end

  @doc "A repo key as a DOM id part: example/app reads example-app."
  @spec repo_dom(String.t()) :: String.t()
  def repo_dom(key), do: String.replace(key, ~r/[^A-Za-z0-9_-]/, "-")

  @doc """
  The read-only sheet for a local repo no project tracks, opened by
  /projects?repo=<key>: its folder, key, domain and bw board, and what the
  ontology already holds about it. Opening it writes nothing. Chat with
  its PM, Track as project and Add repo and local board can track it.
  """
  attr :sheet, :map, required: true
  attr :close, :string, required: true

  attr :attached, :boolean, default: false
  slot :inner_block

  def repo_sheet(assigns) do
    assigns =
      assign(assigns,
        entry: assigns.sheet.entry,
        dom: repo_dom(assigns.sheet.entry.repo_key),
        pm: pm_name(assigns.sheet.entry.display_name)
      )

    ~H"""
    <.sheet
      id="repo-sheet"
      width={:panel}
      close={JS.patch(@close)}
      desk={:drawer}
      key={@entry.repo_key}
      pad={false}
      role="dialog"
      aria-labelledby="repo-sheet-title"
    >
      <header class="flex shrink-0 items-center gap-2.5 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5">
        <span class="grid size-8 shrink-0 place-items-center rounded-md bg-well" aria-hidden="true">
          <Glyphs.kind_glyph kind={:ticket} class="size-4" />
        </span>
        <h2 id="repo-sheet-title" class="min-w-0 flex-1 truncate text-title font-semibold text-ink">
          {@entry.display_name}
        </h2>
        <.icon_button
          patch={@close}
          id="repo-sheet-close"
          icon="hero-x-mark-mini"
          label="Close"
          size="sm"
        />
      </header>
      <div
        id="repo-sheet-body"
        class="flex min-h-0 flex-1 flex-col gap-4 overflow-y-auto overscroll-contain px-4 pt-3.5 pb-4"
      >
        <dl class="flex flex-col gap-2 text-body-sm">
          <div class="flex items-baseline gap-4">
            <dt class="w-14 shrink-0 text-meta text-graphite">Domain</dt>
            <dd><.domain_tag id="repo-sheet-domain" domain={@entry.domain} /></dd>
          </div>
          <div class="flex items-baseline gap-4">
            <dt class="w-14 shrink-0 text-meta text-graphite">Folder</dt>
            <dd id="repo-sheet-path" class="min-w-0 font-mono text-meta wrap-break-word text-ink">
              {slashes(@entry.path)}
            </dd>
          </div>
          <div class="flex items-baseline gap-4">
            <dt class="w-14 shrink-0 text-meta text-graphite">Repo</dt>
            <dd id="repo-sheet-key" class="min-w-0 font-mono text-meta wrap-break-word text-ink">
              {slashes(@entry.repo_key)}
            </dd>
          </div>
          <div class="flex items-baseline gap-4">
            <dt class="w-14 shrink-0 text-meta text-graphite">Board</dt>
            <dd id="repo-sheet-board" class="text-ink-2">
              {if @attached, do: "Local board attached.", else: board_status(@entry)}
            </dd>
          </div>
        </dl>
        {render_slot(@inner_block)}
        <section :if={!@attached} id="repo-sheet-facts" aria-labelledby="repo-sheet-facts-h">
          <h3 id="repo-sheet-facts-h" class="mb-1.5 text-meta font-semibold text-graphite">
            What Ontic knows
          </h3>
          <p :if={@sheet.facts == []} class="text-body-sm text-graphite">
            Nothing about this repo yet.
          </p>
          <ul :if={@sheet.facts != []} class="flex flex-col gap-1.5">
            <li
              :for={fact <- @sheet.facts}
              id={"repo-fact-" <> fact.ref}
              class="text-body-sm break-words text-ink"
            >
              {fact.statement}
            </li>
          </ul>
          <p :if={@sheet.more > 0} class="mt-1.5 text-meta text-graphite">
            {@sheet.more} more once you track it.
          </p>
        </section>
      </div>
      <footer
        :if={!@attached and !@entry[:selected?]}
        class="grid shrink-0 gap-2 border-t border-line px-4 pt-3 pb-safe-sheet desk:pb-3"
      >
        <.button
          intent={:secondary}
          id="repo-track"
          phx-click="track-repo"
          phx-value-key={@entry.repo_key}
        >
          Track as project
        </.button>
        <.button
          intent={:secondary}
          id="repo-chat"
          phx-click="chat-repo"
          phx-value-key={@entry.repo_key}
        >
          <.icon name="hero-chat-bubble-left-right-mini" class="size-4" /> Chat with {@pm}
        </.button>
      </footer>
    </.sheet>
    """
  end

  # A path or key that breaks only after a slash.
  defp slashes(text) do
    text
    |> String.split("/")
    |> Enum.map(&Phoenix.HTML.html_escape/1)
    |> Enum.intersperse(Phoenix.HTML.raw("/<wbr>"))
  end

  # Ontic.Projects.Lead names a PM for its project, and the project for the
  # checkout's folder.
  defp pm_name(name), do: String.slice(name, 0, 57) <> " PM"

  defp board_status(%{bw_listed?: true}), do: "Its bw board is on your list."
  defp board_status(%{has_bw_board?: true}), do: "It has a bw board you have not added."
  defp board_status(_entry), do: "No bw board."

  @doc """
  The repo list's failure: a folder Ontic could not finish reading, so
  repos there may be missing. The repos it did read stay listed.
  """
  attr :status, :map, required: true

  def repo_scan_failure(assigns) do
    assigns =
      assign(assigns,
        roots: Map.keys(assigns.status.root_errors),
        failure: %{
          what: "Reading the local repo folders for /projects",
          error:
            Enum.map_join(
              assigns.status.root_errors,
              "; ",
              fn {root, reason} -> "#{root}: #{inspect(reason)}" end
            ) <> if(assigns.status.error, do: "; #{inspect(assigns.status.error)}", else: ""),
          at: assigns.status.last_scan_at || DateTime.utc_now(),
          records: Enum.map(assigns.status.root_errors, fn {root, _} -> {"folder", root} end),
          modules: ["Ontic.Repos.Catalog", "Ontic.Repos.GitMeta", "Ontic.Ops.Disk"]
        }
      )

    ~H"""
    <.failure
      id="repos-failure"
      failure={@failure}
      class="mb-4 rounded-xl border border-line bg-raised px-4 py-3 shadow-hairline"
    >
      {scan_message(@roots)}
      <:retry>
        <.button id="repos-retry" size="sm" phx-click="refresh-repos">Retry</.button>
      </:retry>
    </.failure>
    """
  end

  defp scan_message([]), do: "Ontic could not read your repo folders. Some repos may be missing."

  defp scan_message([root]),
    do: "Ontic could not finish reading #{root}, so some repos there may be missing."

  defp scan_message(roots),
    do:
      "Ontic could not finish reading #{length(roots)} folders, so some repos there may be missing."

  @doc "How a domain reads."
  def domain_label(:work), do: "Work"
  def domain_label(:personal), do: "Personal"
  def domain_label(other), do: to_string(other)

  @doc ~s(A project's domain and kind as one phrase: "Work unit".)
  def about(project),
    do: "#{domain_label(project.domain)} #{String.downcase(kind_label(project.kind))}"

  @doc "How a project kind reads."
  def kind_label(:unit), do: "Unit"
  def kind_label(:initiative), do: "Initiative"
  def kind_label(:program), do: "Program"
  def kind_label(other), do: to_string(other)

  @doc """
  The project header: crumbs with Edit beside them on the desktop, the
  title, a line about the project, and the actions. The one ink button is
  Chat with the lead, or on a repo project with none, Chat with its PM,
  which makes the PM. Pin to sidebar, beside the crumbs at every width,
  is a toggle: unpinned it shows an outline bookmark and "Pin to sidebar"
  ("Pin" on the phone), pinned a solid bookmark, the ink fill and "Pinned".
  The Handover page's byte budget has no room for a second
  copy in the phone menu. On the phone, Upload, Refresh and Edit project
  sit in
  #project-more, a `Surfaces.menu/1` that closes after a pick, on Escape
  or on a tap outside it, never on a toast.
  """
  attr :project, :map, required: true
  attr :lead, :map, default: nil

  attr :chat, :map,
    default: nil,
    doc: "the conversation that leads here, `Ontic.Projects.Lead.chat/2`"

  attr :there, :map,
    default: nil,
    doc: "the machine that leads instead of this one, `OnticWeb.ProjectLive.Leading.there/2`"

  attr :new_thread, :map, default: nil, doc: "the open New thread popover's pairs, or nil"
  attr :crumbs, :list, required: true
  attr :upload_ref, :string, required: true
  slot :inner_block

  def project_head(assigns) do
    ~H"""
    <%!-- On the phone the bar names the project and goes back to Projects,
         with New thread as its add action. Pin and More sit at the top
         right beside the description, and Chat with the lead leads the one
         row of actions, so the project's threads and tabs start near the
         top (docs/design/STYLE.md, Phone rows). --%>
    <.page_bar crumbs={@crumbs} title={@project.name}>
      <:trailing>
        <.icon_button
          :if={@lead}
          id="new-thread-bar"
          icon="hero-plus"
          label="New thread"
          phx-click="open_new_thread"
          aria-expanded={to_string(@new_thread != nil)}
          aria-controls="new-thread-sheet"
        />
      </:trailing>
    </.page_bar>
    <header id="project-head" class="relative mb-4">
      <%!-- An archived project's row also holds its lamp and Restore, too
           wide to sit beside the description, so it keeps its own line. --%>
      <div class={[
        "mb-2 flex min-h-8 items-center gap-2",
        is_nil(@project.archived_at) &&
          "max-desk:absolute max-desk:top-0 max-desk:right-0 max-desk:mb-0"
      ]}>
        <nav
          id="crumbs"
          aria-label="Breadcrumb"
          class="flex min-w-0 flex-wrap items-center gap-1.5 text-meta text-graphite max-desk:hidden"
        >
          <%= for {crumb, i} <- Enum.with_index(@crumbs) do %>
            <span :if={i > 0} aria-hidden="true">/</span>
            <%= if i < length(@crumbs) - 1 do %>
              <.link navigate={crumb.path} class="font-semibold text-ink-2 hover:text-ink">
                {crumb.label}
              </.link>
            <% else %>
              <span aria-current="page" class="truncate">{crumb.label}</span>
            <% end %>
          <% end %>
        </nav>
        <.link
          navigate={"/projects/#{@project.slug}/edit"}
          id="edit-project"
          class="inline-flex min-h-7 items-center gap-1.5 rounded-md px-2 text-meta font-medium text-ink-2 hover:bg-hover hover:text-ink max-desk:hidden"
        >
          <.icon name="hero-pencil-mini" class="size-3.5 text-icon" /> Edit
        </.link>
        <.button
          :if={is_nil(@project.archived_at)}
          id="head-pin"
          size="xs"
          pressed={@project.rail_pinned}
          phx-click="pin-toggle"
          class="max-desk:ml-auto max-desk:min-w-(--o-hit) max-desk:px-0"
        >
          <%= if @project.rail_pinned do %>
            <.icon name="hero-bookmark-mini" class="size-3.5" />
            <span class="max-desk:sr-only">Pinned</span>
          <% else %>
            <.icon name="hero-bookmark" class="size-3.5" />
            <span class="max-desk:sr-only">Pin<span class="max-desk:hidden"> to sidebar</span></span>
          <% end %>
        </.button>
        <.lamp
          :if={not is_nil(@project.archived_at)}
          id="project-archived-lamp"
          kind="quiet"
          variant={:text}
        >
          Archived
        </.lamp>
        <.button
          :if={not is_nil(@project.archived_at)}
          id="head-restore-project"
          type="button"
          intent={:recovery}
          size="xs"
          phx-click="unarchive-project"
          class="max-desk:ml-auto"
        >
          Restore
        </.button>
        <.menu id="project-more" label="Project actions">
          <:trigger icon="hero-ellipsis-horizontal" label="More actions" />
          <:item id="menu-upload" icon="hero-arrow-up-tray-mini" for={@upload_ref} class="desk:hidden">
            Upload files
          </:item>
          <:item id="menu-refresh" icon="hero-arrow-path-mini" on_pick="refresh" class="desk:hidden">
            Refresh
          </:item>

          <:item
            id="menu-edit"
            icon="hero-pencil-mini"
            navigate={"/projects/#{@project.slug}/edit"}
            class="desk:hidden"
          >
            Edit project
          </:item>
          <:item
            :if={is_nil(@project.archived_at)}
            id="menu-archive"
            icon="hero-archive-box-mini"
            on_pick="archive-project"
          >
            Archive project
          </:item>
          <:item
            :if={not is_nil(@project.archived_at)}
            id="menu-restore"
            icon="hero-arrow-uturn-left-mini"
            on_pick="unarchive-project"
          >
            Restore project
          </:item>
        </.menu>
      </div>

      <%!-- The actions wrap under the title once the title would keep less
           than 20rem, so it never breaks a word to a line. --%>
      <div class="flex flex-col gap-4 desk:flex-row desk:flex-wrap desk:items-end desk:justify-between">
        <div class={[
          "min-w-0 desk:flex-1 desk:basis-80",
          is_nil(@project.archived_at) && "max-desk:min-h-11 max-desk:pr-28"
        ]}>
          <h1
            id="project-title"
            class="wrap-anywhere text-large font-bold tracking-tight max-desk:sr-only"
          >
            {@project.name}
          </h1>
          <p
            :if={@project.description}
            id="project-description"
            class="mt-1.5 max-w-(--o-measure) text-body text-pretty text-ink-2 max-desk:mt-0"
          >
            {@project.description}
          </p>
          <p
            id="project-about"
            class="mt-1.5 max-w-(--o-measure) wrap-anywhere text-body-sm text-graphite"
          >
            {about(@project)}{cond do
              @there ->
                ", PM on #{@there.machine}."

              @chat ->
                ". PM: #{@chat.name}."

              @lead ->
                "."

              @project.repo_key ->
                ", no PM yet."

              true ->
                ", no PM yet."
            end}
            <span :if={@project.handover_from}>Takes over from {@project.handover_from}.</span>
          </p>
        </div>
        <div class="flex max-w-full flex-wrap gap-2 max-desk:flex-nowrap">
          <.live_component
            module={OnticWeb.DrawerToggle}
            id="artifacts-trigger"
            look={:button}
            class="max-desk:order-last max-desk:shrink-0"
          />
          <.button as="label" for={@upload_ref} id="head-upload" class="max-desk:hidden">
            <.icon name="hero-arrow-up-tray-mini" class="size-4" /> Upload files
          </.button>
          <.button id="head-refresh" phx-click="refresh" class="max-desk:hidden">
            <.icon name="hero-arrow-path-mini" class="size-4" /> Refresh
          </.button>
          <%!-- The popover opens under the box it renders in, so it sits here. --%>
          <div :if={@lead} class="relative max-desk:contents">
            <.button
              intent={:secondary}
              id="new-thread"
              phx-click="open_new_thread"
              aria-expanded={to_string(@new_thread != nil)}
              aria-controls="new-thread-sheet"
              class="max-desk:hidden"
            >
              <.icon name="hero-plus-mini" class="size-4" /> New thread
            </.button>
            <.new_thread_sheet :if={@new_thread} project={@project} lead={@lead} picker={@new_thread} />
          </div>
          <.button
            :if={@chat}
            intent={:primary}
            id="chat-lead"
            navigate={"/chat/" <> @chat.slug}
            class="max-w-full whitespace-normal! wrap-anywhere max-desk:min-w-0 max-desk:flex-1"
          >
            <.icon name="hero-chat-bubble-left-right-mini" class="size-4 shrink-0" />
            Chat with {@chat.name}
          </.button>
          <.button
            :if={@there && @there.path}
            intent={:primary}
            id="chat-lead-there"
            navigate={@there.path}
            class="max-w-full whitespace-normal! wrap-anywhere max-desk:min-w-0 max-desk:flex-1"
          >
            <.icon name="hero-chat-bubble-left-right-mini" class="size-4 shrink-0" />
            Chat with {@there.name} on {@there.machine}
          </.button>
          <.form
            :if={!@lead and !@there and is_nil(@project.archived_at)}
            for={%{}}
            id="start-pm-form"
            phx-submit="start-pm"
            class="max-w-full max-desk:min-w-0 max-desk:flex-1"
          >
            <.button
              intent={:primary}
              type="submit"
              id="chat-lead"
              phx-disable-with="Opening chat"
              class="max-w-full whitespace-normal! wrap-anywhere max-desk:w-full"
            >
              <.icon name="hero-chat-bubble-left-right-mini" class="size-4 shrink-0" />
              Chat with {pm_name(@project.name)}
            </.button>
          </.form>
        </div>
      </div>
      {render_slot(@inner_block)}
    </header>
    """
  end

  @doc """
  The project's threads on every linked machine (ontic.web.project.req.threads),
  beside its lead's own chat, which #chat-lead opens and this list leaves out:
  each open one as the row the sidebar draws, with its state, age and count of
  what waits on the owner, and its machine once a linked one has threads here
  too. What waits, is stuck or runs comes first, then the newest active, and
  Show N more holds the quiet ones past the fifth. Show N archived lists
  this machine's archived ones under it. With no thread at all it draws nothing.
  """
  attr :lead, :map, default: nil
  attr :rows, :list, required: true, doc: "from `thread_rows/5`"
  attr :archived, :list, required: true
  attr :show_archived, :boolean, default: false
  attr :show_all, :boolean, default: false

  def project_threads(assigns) do
    {busy, quiet} = Enum.split_with(assigns.rows, &busy?/1)
    {first, more} = Enum.split(quiet, @quiet_shown)

    assigns =
      assign(assigns,
        shown: if(assigns.show_all, do: assigns.rows, else: busy ++ first),
        more: length(more),
        machines?: Enum.any?(assigns.rows, & &1[:instance]),
        mark: assigns.lead && Ontic.Agents.Icon.mark_for(assigns.lead)
      )

    ~H"""
    <section
      :if={@rows != [] or @archived != []}
      id="project-threads"
      aria-labelledby="project-threads-h"
      class="mt-4"
    >
      <h2 id="project-threads-h" class="mb-1 px-2 text-meta font-semibold text-graphite">
        Threads
      </h2>
      <ul :if={@rows != []} id="project-threads-open" class="max-w-(--o-layout-column)">
        <li :for={row <- @shown} class="o-triage-row">
          <.thread_row
            id={row.id}
            row={row}
            link={[navigate: row.path]}
            instance={if @machines?, do: row[:instance] || Ontic.Instances.name()}
            offline={row[:offline] == true}
          />
          <Rail.tree_buttons row={Map.drop(row, [:helpers])} dom={row.id} />
        </li>
      </ul>
      <.button
        :if={@more > 0}
        id="project-threads-more"
        type="button"
        intent={:tertiary}
        size="sm"
        phx-click="show_all_threads"
        aria-expanded={to_string(@show_all)}
        aria-controls="project-threads-open"
      >
        {if @show_all, do: "Show fewer", else: "Show #{@more} more"}
      </.button>
      <.button
        :if={@archived != []}
        id="project-threads-archived"
        type="button"
        intent={:tertiary}
        size="sm"
        phx-click="show_archived_threads"
        aria-expanded={to_string(@show_archived)}
        aria-controls="project-threads-archived-list"
      >
        <.icon
          name={if(@show_archived, do: "hero-chevron-down-mini", else: "hero-chevron-right-mini")}
          class="size-4"
        />
        {if @show_archived, do: "Hide archived", else: "Show #{length(@archived)} archived"}
      </.button>
      <ul
        :if={@show_archived}
        id="project-threads-archived-list"
        class="max-w-(--o-layout-column)"
      >
        <li :for={thread <- @archived}>
          <.thread_link thread={thread} lead={@lead} mark={@mark} />
        </li>
      </ul>
    </section>
    """
  end

  @doc """
  The rows of `project_threads/1`: this machine's `open` threads, each as the sidebar has it
  in `groups` (`OnticWeb.Live.Shell.threads/0`), and the linked machines' `peers`, with what
  works below each.
  """
  @spec thread_rows(
          [map()],
          %{String.t() => [map()]},
          [map()],
          map() | nil,
          DomainFocus.focus()
        ) :: [map()]
  def thread_rows(open, groups, peers, lead, focus \\ :all) do
    known =
      for {_group, rows} <- groups,
          %{presence: _} = row <- rows,
          into: %{},
          do: {row.slug, row}

    here =
      for thread <- open do
        known[thread.id]
        |> Kernel.||(put_away(thread, lead))
        |> Map.merge(%{id: "project-thread-" <> thread.id, project: nil})
      end

    there =
      for row <- peers, do: Map.merge(row, %{id: "project-thread-" <> row.key, project: nil})

    active = Rail.active_below(groups, peers, focus)

    (here ++ there)
    |> Enum.map(&Map.put(&1, :active, active[&1.slug] || RailTree.none()))
    |> Enum.sort_by(&(&1[:last_active_at] || &1.created_at), {:desc, DateTime})
    |> Enum.sort_by(&rank/1)
  end

  # Settled, snoozed or never written in: the sidebar has no row for it.
  defp put_away(thread, lead) do
    %{
      slug: thread.id,
      label: Ontic.Threads.Thread.display_title(thread.title) || (lead && lead.name) || "Thread",
      sub: if(thread.settled_at, do: "Settled"),
      path: "/chat/" <> thread.id,
      mark: Ontic.Agents.Icon.mark_for(lead),
      presence: :off,
      harness: thread.harness,
      last_active_at: nil,
      created_at: thread.inserted_at
    }
  end

  defp rank(row) do
    cond do
      (row[:count] || 0) > 0 or row.presence == :waiting -> 0
      row.presence == :stuck -> 1
      row.presence == :working or RailTree.active_count(row) > 0 -> 2
      true -> 3
    end
  end

  defp busy?(row), do: rank(row) < 3 or row[:unread?] == true

  attr :thread, :map, required: true
  attr :lead, :map, required: true
  attr :mark, :any, required: true

  defp thread_link(assigns) do
    ~H"""
    <.link
      navigate={"/chat/" <> @thread.id}
      id={"project-thread-" <> @thread.id}
      class={[
        "flex min-h-(--o-hit) items-center gap-2.5 rounded-md px-2 py-1.5 text-body-sm hover:bg-hover",
        "text-graphite"
      ]}
    >
      <.agent_mark mark={@mark} size={24} />
      <span class="min-w-0 flex-1 truncate font-semibold">
        {Ontic.Threads.Thread.display_title(@thread.title) || (@lead && @lead.name) || "Thread"}
      </span>
      <.harness_mark harness={@thread.harness} />
    </.link>
    """
  end

  @doc """
  The leads that linked machines have for the project, each a row with its state, its chat and
  New thread there, which thread to pick when none leads here yet, and a row for each linked
  machine that can set the project up or says why not.
  """
  attr :others, :list,
    default: [],
    doc: "the leads linked machines have for it, `OnticWeb.ProjectLive.SetUp.leads/1`"

  attr :starting, :any, default: [], doc: "the machines that start a thread now"

  attr :pick?, :boolean,
    default: false,
    doc: "whether no conversation leads here yet: the plain chat agent has none of its own"

  attr :places, :list, default: [], doc: "from `OnticWeb.ProjectLive.SetUp.rows/1`"
  attr :leading, :map, default: nil, doc: "from `OnticWeb.ProjectLive.Leading.read/2`"
  attr :there, :map, default: nil, doc: "as in `project_head/1`, which opens the chat there"

  def lead_place(assigns) do
    ~H"""
    <section
      :if={@others != [] or @pick? or @leading}
      id="lead-place"
      class="group/leads mb-4 grid gap-2 text-body-sm text-ink-2"
    >
      <.lead_place_line :if={@others != []} others={@others} there={@there} />
      <div class={[
        "min-w-0 max-w-(--o-measure) text-pretty wrap-anywhere",
        if(@pick?, do: folded(@others), else: "max-desk:hidden")
      ]}>
        <p :if={@others != [] and !@there} class="max-desk:hidden">
          <b class="font-semibold text-ink">{machines(@others)} a PM for this project too.</b>
        </p>
        <p :if={@pick?} id="lead-pick">
          It has no PM here yet. Open the thread that should be it, then More, and pick Make this thread the PM.
        </p>
      </div>
      <div
        :if={@leading && (@leading.says != [] or @leading.here?)}
        id="lead-pin"
        class={["flex flex-wrap items-center gap-x-3 gap-y-2", folded(@others)]}
      >
        <p class="min-w-0 max-w-(--o-measure) grow basis-56 text-pretty wrap-anywhere">
          {Enum.join(@leading.says, " ")}
        </p>
        <.button
          :if={@leading.here?}
          id="take-lead"
          size="sm"
          phx-click="take-lead"
          disabled={@leading.busy?}
          class="desk:ml-auto"
        >
          Run the PM here
        </.button>
      </div>
      <ul :if={@others != []} class={["grid gap-2", folded(@others)]}>
        <li
          :for={lead <- @others}
          id={"lead-row-" <> lead.key}
          class="flex flex-wrap items-center gap-x-3 gap-y-2"
        >
          <div class="flex min-w-0 grow basis-56 items-center gap-2.5">
            <.agent_mark
              :if={lead.mark}
              mark={lead.mark}
              size={24}
              presence={if !lead.down, do: lead.presence}
            />
            <span class="min-w-0 truncate font-semibold text-ink">{lead.name}</span>
            <.instance_tag name={lead.instance} variant={:pill} />
            <.last_heard :if={lead.down} at={nil} />
            <span :if={!lead.down and lead.presence} class="shrink-0 text-graphite">
              {Ontic.Agents.Presence.word(lead.presence)}
            </span>
            <span
              :if={lead.unread_reply?}
              id={"lead-unread-" <> lead.key}
              class="flex shrink-0 items-center"
              data-unread
            >
              <span class="size-2 rounded-full bg-ink" aria-hidden="true"></span>
              <span class="sr-only">New reply</span>
            </span>
            <.harness_mark :if={lead.harness} harness={lead.harness} />
          </div>
          <%!-- An older Ontic does not say what the project is called there. --%>
          <.button
            :if={lead.project_slug && !lead.down}
            id={"lead-new-thread-" <> lead.key}
            size="sm"
            phx-click="new-thread-there"
            phx-value-instance={lead.instance}
            disabled={lead.instance in @starting}
          >
            New thread on {lead.instance}
          </.button>
          <.button
            :if={@leading && !lead.down && lead.instance in @leading.can}
            id={"make-lead-" <> lead.key}
            size="sm"
            phx-click="make-lead"
            phx-value-instance={lead.instance}
            disabled={@leading.busy?}
          >
            Run the PM on {lead.instance}
          </.button>
          <.button
            :if={!@there or @there.path != lead.path}
            id={"lead-chat-" <> lead.key}
            size="sm"
            navigate={lead.path}
          >
            Open chat on {lead.instance}
          </.button>
          <p
            :if={@leading && lead.instance in @leading.older}
            id={"lead-older-" <> lead.key}
            class="basis-full text-pretty wrap-anywhere text-graphite"
          >
            {lead.instance} has an older Ontic. It keeps its own PM until it is updated.
          </p>
        </li>
      </ul>
    </section>
    <ul
      :if={@places != []}
      id="project-places"
      class="mb-4 grid gap-2 text-body-sm text-graphite"
    >
      <li
        :for={place <- @places}
        id={"project-place-" <> place.instance}
        class="flex flex-wrap items-center gap-x-3 gap-y-2"
      >
        <p class="min-w-0 max-w-(--o-measure) grow basis-56 text-pretty wrap-anywhere">
          {place.say}
        </p>
        <.button
          :if={place.button?}
          id={"set-up-" <> place.instance}
          size="sm"
          phx-click="set-up-project"
          phx-value-instance={place.instance}
          disabled={place.busy?}
        >
          Set up on {place.instance}
        </.button>
      </li>
    </ul>
    """
  end

  # On the phone the leads of other machines are one line that opens the rest. The chat of
  # an only lead stays beside it, and wraps out of the line's height when it does not fit.
  attr :others, :list, required: true
  attr :there, :map, required: true

  defp lead_place_line(assigns) do
    assigns =
      assign(assigns,
        chat:
          case assigns.others do
            [lead] -> if !assigns.there || assigns.there.path != lead.path, do: lead
            _ -> nil
          end
      )

    ~H"""
    <div class="flex h-(--o-hit) flex-wrap items-center justify-between gap-x-2 overflow-y-clip desk:hidden">
      <button
        id="lead-more"
        type="button"
        aria-expanded="false"
        aria-controls="lead-place"
        phx-click={
          JS.toggle_attribute({"aria-expanded", "true", "false"})
          |> JS.toggle_attribute({"data-open", "true"}, to: "#lead-place")
        }
        class="group flex min-h-(--o-hit) min-w-0 cursor-pointer items-center gap-1.5 text-left font-semibold text-ink"
      >
        <span class="min-w-0 truncate">{machines(@others)} a PM{if !@there, do: " too"}</span>
        <span
          :if={Enum.any?(@others, & &1.unread_reply?)}
          class="flex shrink-0 items-center group-aria-expanded:hidden"
          data-unread
        >
          <span class="size-2 rounded-full bg-ink" aria-hidden="true"></span>
          <span class="sr-only">New reply</span>
        </span>
        <.icon
          name="hero-chevron-down-micro"
          class="size-3.5 shrink-0 text-icon group-aria-expanded:rotate-180"
        />
      </button>
      <.button
        :if={@chat}
        id="lead-more-chat"
        size="xs"
        navigate={@chat.path}
        class="group-data-open/leads:hidden"
      >
        Open chat<span class="sr-only"> on {@chat.instance}</span>
      </.button>
    </div>
    """
  end

  defp folded([]), do: nil
  defp folded(_others), do: "max-desk:group-not-data-open/leads:hidden"

  @doc """
  What each linked machine has of the project the form would make: a tick that sets it up
  there too, or one line with its lead or the reason.
  """
  attr :places, :list, required: true, doc: "from `OnticWeb.ProjectLive.SetUp.rows/1`"
  attr :leads, :list, required: true, doc: "from `OnticWeb.ProjectLive.SetUp.leads/1`"
  attr :ticked, :list, required: true

  def new_project_places(assigns) do
    ~H"""
    <ul
      :if={@places != [] or @leads != []}
      id="new-project-places"
      class="mt-2 grid gap-2 text-body-sm text-graphite"
    >
      <li :for={lead <- @leads} id={"new-project-lead-" <> lead.instance}>
        {machines([lead])} a PM for this project too.
      </li>
      <li :for={place <- @places} id={"new-project-place-" <> place.instance}>
        <p class="text-pretty wrap-anywhere">{place.say}</p>
        <.input
          :if={place.button?}
          type="checkbox"
          id={"new-project-set-up-" <> place.instance}
          name={"set_up[" <> place.instance <> "]"}
          label={"Set up on " <> place.instance}
          value={place.instance in @ticked}
        />
      </li>
    </ul>
    """
  end

  defp machines([lead]), do: lead.instance <> " has"

  defp machines(leads),
    do: Enum.map_join(leads, " and ", & &1.instance) <> " have"

  @doc """
  The New thread popover: every signed-in harness and profile pair of this
  machine, the project's own first, each drawn as the thread's picker draws it. A pick opens
  the new thread, which starts its session with the first message.
  """
  attr :project, :map, default: nil
  attr :lead, :map, required: true
  attr :picker, :map, required: true, doc: "%{pairs:, domains:} from ThreadLive.Thread.picker/1"

  def new_thread_sheet(assigns) do
    domain = assigns.project && assigns.project.domain
    domains = assigns.picker.domains
    pairs = Enum.sort_by(assigns.picker.pairs, &(domains[{&1.harness, &1.profile}] != domain))
    assigns = assign(assigns, :pairs, pairs)

    ~H"""
    <.sheet
      id="new-thread-sheet"
      close="close_new_thread"
      anchor="#new-thread"
      trigger="#new-thread, #new-thread-bar"
      role="dialog"
      aria-labelledby="new-thread-title"
    >
      <p id="new-thread-title" class="text-body-sm font-semibold text-ink">
        New thread with {@lead.name}
      </p>
      <p class="text-meta text-graphite">
        Pick where it runs. It starts when you send your first message.
      </p>
      <div
        :if={@pairs != []}
        id="new-thread-pairs"
        class="grid grid-cols-1 gap-0.5"
      >
        <.button
          :for={p <- @pairs}
          id={"new-thread-#{p.harness}-#{p.profile}"}
          type="button"
          intent={:tertiary}
          phx-click="new_thread"
          phx-value-pair={"#{p.harness}:#{p.profile}"}
          class="w-full justify-start py-1.5 whitespace-normal"
        >
          <OnticWeb.ThreadComponents.pair
            harness={p.harness}
            profile={p.profile}
            domain={Map.get(@picker.domains, {p.harness, p.profile}, :work)}
            account={p.account}
          />
        </.button>
      </div>
      <p :if={@picker.pairs == []} id="new-thread-none" class="text-meta text-graphite">
        No harness can run this project yet.
      </p>
    </.sheet>
    """
  end

  @doc "The stats row: one link per review bucket with a count above zero."
  attr :stats, :map, required: true
  attr :base, :string, required: true

  def stats_row(assigns) do
    assigns =
      assign(assigns, :entries, [
        {"unreviewed", "unreviewed", "hero-minus-circle-mini", false},
        {"conflict", "in conflict", "hero-arrows-right-left-mini", true},
        {"changed", "changed by an agent", "hero-sparkles-mini", true},
        {"gone", "with a missing source", "hero-link-slash-mini", false}
      ])

    ~H"""
    <p id="project-stats" class="mt-4 flex flex-wrap items-center gap-x-1 gap-y-1">
      <%= for {key, label, icon, turn?} <- @entries, @stats[key] > 0 do %>
        <.link
          patch={@base <> "?review=" <> key}
          id={"stat-" <> key}
          class="inline-flex min-h-(--o-control-sm) items-center gap-1.5 rounded-md px-2 text-body-sm text-ink-2 hover:bg-hover hover:text-ink"
        >
          <.icon name={icon} class={["size-4", if(turn?, do: "text-turn-ink", else: "text-icon")]} />
          <b class="font-semibold text-ink tabular-nums">{@stats[key]}</b> {label}
        </.link>
      <% end %>
      <span
        :if={Enum.all?(@entries, fn {key, _, _, _} -> @stats[key] == 0 end)}
        id="stats-clear"
        class="inline-flex min-h-(--o-control-sm) items-center gap-1.5 px-2 text-body-sm text-graphite"
      >
        <.icon name="hero-check-circle-mini" class="size-4 text-icon" /> Nothing waits for review
      </span>
    </p>
    """
  end

  @doc """
  An Overview section: its kind glyph, its title and how many of what it
  lists, such as "79 facts", then its rows. A section whose title already
  names what it counts, such as Sources, leaves out `noun` and reads "7".
  """
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :glyph, :atom, required: true
  attr :count, :integer, default: nil
  attr :noun, :string, default: nil, doc: "what the section counts, singular, such as fact"
  slot :inner_block, required: true

  def section(assigns) do
    ~H"""
    <section id={"sec-" <> @id} aria-labelledby={"h-" <> @id} class="mb-6 scroll-mt-16">
      <h2
        id={"h-" <> @id}
        class="mb-2 flex items-center gap-2 px-1 text-body font-semibold tracking-snug"
      >
        <Glyphs.kind_glyph kind={@glyph} class="size-3.5" />
        {@title}
        <.badge :if={@count} id={"count-" <> @id} tone={:quiet}>
          {count_label(@count, @noun)}
        </.badge>
      </h2>
      <div class="flex flex-col gap-0.5 rounded-xl border border-line bg-raised p-1.5 shadow-hairline">
        {render_slot(@inner_block)}
      </div>
    </section>
    """
  end

  defp count_label(count, nil), do: to_string(count)
  defp count_label(1, noun), do: "1 #{noun}"
  defp count_label(count, noun), do: "#{count} #{noun}s"

  @doc "A row in Sources: the source's label, its kind, and how many facts cite it."
  attr :source, :map, required: true
  attr :label, :string, required: true
  attr :count, :integer, required: true
  attr :href, :string, required: true

  def source_row(assigns) do
    ~H"""
    <div
      id={"source-row-" <> @source.id}
      class="flex min-h-(--o-row) items-center gap-3 rounded-lg px-3 py-2"
    >
      <span class="grid size-7 shrink-0 place-items-center rounded-md bg-well" aria-hidden="true">
        <Glyphs.kind_glyph
          kind={:source}
          marks={if(@source.gone_at, do: [:gone], else: [])}
          class="size-3.5"
        />
      </span>
      <span class="flex min-w-0 flex-1 flex-col gap-0.5">
        <span class="truncate text-body-sm text-ink">{@label}</span>
        <span class="truncate text-meta text-graphite">{source_kind(@source.kind)}</span>
      </span>
      <%= if @count > 0 do %>
        <.link
          patch={@href}
          id={"source-count-" <> @source.id}
          class="inline-flex min-h-(--o-control-sm) shrink-0 items-center rounded-md px-2 text-meta font-semibold text-ink-2 tabular-nums hover:bg-hover hover:text-ink"
        >
          {@count} {if(@count == 1, do: "fact", else: "facts")}
        </.link>
      <% else %>
        <span class="shrink-0 px-2 text-meta text-graphite">No facts yet</span>
      <% end %>
    </div>
    """
  end

  defp source_kind(:slack_message), do: "Slack message"
  defp source_kind(:slack_thread), do: "Slack thread"
  defp source_kind(:jira_issue), do: "Jira issue"
  defp source_kind(:jira_comment), do: "Jira comment"
  defp source_kind(:bw_ticket), do: "bw ticket"
  defp source_kind(:archive_turn), do: "Archive"
  defp source_kind(:upload), do: "Upload"
  defp source_kind(:artifact), do: "File"
  defp source_kind(:manual), do: "Added by hand"
  defp source_kind(:harness_turn), do: "Conversation"
  defp source_kind(kind), do: Ontic.Ontology.Source.label(kind)

  @doc """
  Files being uploaded, each with its own progress, or why it failed.
  """
  attr :upload, :map, required: true

  def upload_list(assigns) do
    ~H"""
    <div
      :if={@upload.entries != [] or upload_errors(@upload) != []}
      id="uploads"
      class="mb-5 flex flex-col gap-2 rounded-xl border border-line bg-raised p-3 shadow-hairline"
    >
      <p :for={err <- upload_errors(@upload)} class="text-meta text-stuck-ink">{upload_error(err)}</p>
      <div :for={entry <- @upload.entries} id={"upload-" <> entry.ref} class="flex items-center gap-3">
        <.icon
          name={if(entry.valid?, do: "hero-document-text-mini", else: "hero-no-symbol-mini")}
          class={["size-4 shrink-0", if(entry.valid?, do: "text-icon", else: "text-stuck-ink")]}
        />
        <span class="min-w-0 flex-1">
          <span class="block truncate text-body-sm text-ink">{entry.client_name}</span>
          <%= if entry.valid? do %>
            <span class="mt-1 block h-1 overflow-hidden rounded-full bg-track" aria-hidden="true">
              <span
                class="block h-full rounded-full bg-ink transition-all"
                style={"width: #{entry.progress}%"}
              >
              </span>
            </span>
          <% else %>
            <span
              :for={err <- upload_errors(@upload, entry)}
              id={"upload-error-" <> entry.ref}
              class="block text-meta text-stuck-ink"
            >
              {upload_error(err)}
            </span>
          <% end %>
        </span>
        <span :if={entry.valid?} class="shrink-0 text-meta text-graphite tabular-nums">
          {entry.progress}%
        </span>
        <.icon_button
          icon="hero-x-mark-mini"
          label={"Remove " <> entry.client_name}
          size="sm"
          phx-click="cancel-upload"
          phx-value-ref={entry.ref}
        />
      </div>
    </div>
    """
  end

  @doc "Why an upload was refused."
  def upload_error({:writer_failure, :enospc}),
    do: "Not uploaded. The disk is full. Free some space, then try again."

  def upload_error(:too_many_files), do: "Upload up to 1,000 files at a time."
  def upload_error(_other), do: "Not uploaded. Try again."
end
