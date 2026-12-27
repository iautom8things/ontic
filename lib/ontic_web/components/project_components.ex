defmodule OnticWeb.ProjectComponents do
  @moduledoc """
  The project pages' parts (ontic.web.project): the project list rows, the
  project header with its one ink button and its phone overflow, the stats
  row whose counts open the review filters, the Overview tabs and sections,
  the review list with Confirm these N, the upload list and the project
  form. Labels and counts come from `OnticWeb.ProjectLive.Facts`.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1, page_bar: 1, thread_row: 1]

  alias OnticWeb.Glyphs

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
  lead. With `chat`, a repo project's row also offers Chat on the desktop,
  beside the link; on the phone the row stays one tap target, flat on the
  canvas over a hairline (docs/design/STYLE.md, Phone rows).
  """
  attr :project, :map, required: true
  attr :lead, :map, default: nil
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
            {about(@project)}{if(@lead, do: ", led by #{@lead.name}.", else: ", no lead agent yet.")}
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
        :if={@chat and not @archived}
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
            {domain_label(@entry.domain)} repo, no lead agent yet.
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

  attr :lead_there, :map,
    default: nil,
    doc: "the lead on another machine, when that one leads: `%{machine:, name:, link:}`"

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
              @lead_there && @lead_there.name ->
                ", led by #{@lead_there.name} on #{@lead_there.machine}."

              @lead_there ->
                ", led on #{@lead_there.machine}."

              @chat ->
                ", led by #{@chat.name}."

              @lead ->
                "."

              @project.repo_key ->
                ", no lead agent yet."

              true ->
                " with no lead agent. Pick one in Edit."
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
          <%!-- One lead: while another machine leads, its chat takes this place. --%>
          <.button
            :if={@lead_there && @lead_there.link}
            intent={:primary}
            id="chat-lead"
            class="max-w-full whitespace-normal! wrap-anywhere max-desk:min-w-0 max-desk:flex-1"
            {@lead_there.link}
          >
            <.icon name="hero-chat-bubble-left-right-mini" class="size-4 shrink-0" />
            Chat with {@lead_there.name || "the lead"} on {@lead_there.machine}
          </.button>
          <.button
            :if={@chat && !@lead_there}
            intent={:primary}
            id="chat-lead"
            navigate={"/chat/" <> @chat.slug}
            class="max-w-full whitespace-normal! wrap-anywhere max-desk:min-w-0 max-desk:flex-1"
          >
            <.icon name="hero-chat-bubble-left-right-mini" class="size-4 shrink-0" />
            Chat with {@chat.name}
          </.button>
          <.form
            :if={!@lead and !@lead_there and @project.repo_key}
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
  attr :rows, :list, required: true, doc: "from `thread_rows/4`"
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
        <li :for={row <- @shown}>
          <.thread_row
            id={row.id}
            row={row}
            link={[navigate: row.path]}
            instance={if @machines?, do: row[:instance] || Ontic.Instances.name()}
            offline={row[:offline] == true}
          />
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
  in `groups` (`OnticWeb.Live.Shell.threads/0`), and the linked machines' `peers`.
  """
  @spec thread_rows([map()], %{String.t() => [map()]}, [map()], map() | nil) :: [map()]
  def thread_rows(open, groups, peers, lead) do
    known =
      for {_group, rows} <- groups,
          %{presence: _} = row <- rows,
          row <- [row | row[:threads] || []],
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

    (here ++ there)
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
      row.presence == :working -> 2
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
  Which machine leads the project (`Ontic.Projects.LeadRecord`), and Move lead here.
  A host with no lead records draws nothing.
  """
  attr :place, :any, required: true, doc: "from LeadRecord.place/1"

  attr :others, :list,
    default: [],
    doc: "the leads linked machines have for it, `Ontic.Fleet.Remote.of_project/2`"

  attr :repo?, :boolean, default: true, doc: "false for a project with no shared repository"
  attr :targets, :list, default: [], doc: "from `Ontic.Fleet.Remote.lead_targets/2`"
  attr :error, :string, default: nil
  attr :moving, :string, default: nil, doc: "the machine a move is on its way to, or \"here\""

  attr :pick?, :boolean,
    default: false,
    doc: "whether no conversation leads here yet: the plain chat agent has none of its own"

  def lead_place(assigns) do
    leader =
      case assigns.place do
        {_where, record} -> record.machine
        _none -> nil
      end

    {[leading], targets} =
      case Enum.split_with(assigns.targets, &(&1.name == leader)) do
        {[], targets} -> {[nil], targets}
        found -> found
      end

    here? = assigns.place == :none or match?({:elsewhere, _}, assigns.place)

    assigns =
      assign(assigns,
        leading: leading,
        targets: if(assigns.place == :off, do: [], else: targets),
        here?: here?,
        moves?: here? or (assigns.place != :off and Enum.any?(targets, &(&1.state == :ready)))
      )

    ~H"""
    <section
      :if={@place != :off or @others != [] or @pick?}
      id="lead-place"
      class="mb-4 flex flex-wrap items-center gap-x-3 gap-y-2 text-body-sm text-ink-2"
    >
      <div class="min-w-0 max-w-(--o-measure) grow basis-56 text-pretty wrap-anywhere">
        <%= case @place do %>
          <% :off -> %>
            <p :if={@others != []}>
              <b class="font-semibold text-ink">{machines(@others)} a lead for this project too.</b>
              {if @repo?,
                do: "To choose the one that leads, set up lead records on each machine.",
                else: "Only a project with a shared repository can name the one that leads."}
            </p>
          <% :none -> %>
            <p>
              No machine is set as this project's lead yet. {if @others == [],
                do: "Another machine may have one too.",
                else: "#{machines(@others)} one too."}
            </p>
          <% {:here, record} -> %>
            <p>
              Led on {record.machine}, this machine, since {Ontic.Stamp.stamp(record.at)}.
              <span :if={record.from not in [nil, record.machine] and record.handovers == %{}}>
                The handover from {record.from} is missing so far.
              </span>
            </p>
          <% {:elsewhere, record} -> %>
            <p>
              <b class="font-semibold text-ink">Led on {record.machine}.</b>
              You can still start work here. The lead on {record.machine} does not know about it.
            </p>
        <% end %>
        <p :if={@pick? && not match?({:elsewhere, _}, @place)} id="lead-pick">
          No thread leads it here yet. Open the one that should, then More, and pick Make this the project's lead.
        </p>
        <%!-- What a move does, and why a machine cannot take the lead now. --%>
        <p :if={@moves?} id="lead-move-does" class="mt-1 text-meta text-graphite">
          A move tells the new lead to start from the ticket board, and the old one to stop planning and write it a handover.
          <span :if={@here? && @leading && @leading.state == :offline}>
            {@leading.name} is offline, so its handover comes once it is back.
          </span>
        </p>
        <p
          :for={target <- @targets}
          :if={target.state != :ready}
          id={"lead-target-" <> target.name}
          class="mt-1 text-meta text-graphite"
        >
          {cannot_move(target)}
        </p>
        <p :if={@error} id="lead-place-error" role="status" class="font-semibold text-ink">
          {@error}
        </p>
      </div>
      <.button
        :for={lead <- if(@place in [:off, :none], do: @others, else: [])}
        id={"lead-chat-" <> lead.key}
        size="sm"
        navigate={lead.path}
      >
        Open chat on {lead.instance}
      </.button>
      <.button
        :if={@here?}
        id="move-lead"
        type="button"
        size="sm"
        phx-click="move-lead"
        disabled={@moving != nil}
      >
        {if @moving == "here", do: "Moving", else: "Move lead here"}
      </.button>
      <.button
        :for={target <- @targets}
        :if={target.state == :ready}
        id={"move-lead-" <> target.name}
        type="button"
        size="sm"
        phx-click="move-lead"
        phx-value-to={target.name}
        disabled={@moving != nil}
      >
        {if @moving == target.name, do: "Moving", else: "Move lead to #{target.name}"}
      </.button>
    </section>
    """
  end

  defp cannot_move(%{state: :offline} = target) do
    heard = if target.heard_at, do: ", last heard #{Ontic.Stamp.stamp(target.heard_at)}"
    "#{target.name} is offline#{heard}. The lead can move there once it is back."
  end

  defp cannot_move(%{state: :old} = target),
    do: "#{target.name} needs a newer Ontic before the lead can move there."

  defp cannot_move(%{state: :off} = target),
    do: "#{target.name} has no lead records yet, so the lead cannot move there."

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
