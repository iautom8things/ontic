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
    only: [badge: 1, lamp: 1, page_bar: 1, thread_row: 1]

  alias OnticWeb.{DomainFocus, Glyphs, RailList, RailRows, RailTree}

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
  ontology already holds about it. One of a linked machine names that machine
  in place of its folder. Opening it writes nothing. Chat with
  its PM, Track as project and Add repo and local board can track it.
  """
  attr :sheet, :map, required: true
  attr :close, :string, required: true

  attr :attached, :boolean, default: false
  attr :busy, :boolean, default: false, doc: "whether a linked machine works on a tap"
  slot :inner_block

  def repo_sheet(assigns) do
    entry = assigns.sheet.entry
    there = assigns.sheet[:there]

    # A linked machine sends the key only of a repo that other machines can have too.
    entry =
      if there,
        do: Map.merge(entry, %{repo_key: entry.key, display_name: entry.name, path: nil}),
        else: entry

    assigns =
      assign(assigns,
        entry: entry,
        there: there,
        on: if(there, do: %{id: entry.id, on: there}, else: %{key: entry.repo_key}),
        pm: pm_name(entry.display_name)
      )

    ~H"""
    <.sheet
      id="repo-sheet"
      width={:panel}
      close={JS.patch(@close)}
      desk={:drawer}
      key={if @there, do: @there <> @entry.id, else: @entry.repo_key}
      pad={false}
      class="max-desk:max-h-sheet"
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
          <div :if={@there} class="flex items-baseline gap-4">
            <dt class="w-14 shrink-0 text-meta text-graphite">Machine</dt>
            <dd id="repo-sheet-machine"><.instance_tag name={@there} /></dd>
          </div>
          <div :if={!@there} class="flex items-baseline gap-4">
            <dt class="w-14 shrink-0 text-meta text-graphite">Folder</dt>
            <dd id="repo-sheet-path" class="min-w-0 font-mono text-meta wrap-break-word text-ink">
              {slashes(@entry.path)}
            </dd>
          </div>
          <div :if={@entry.repo_key} class="flex items-baseline gap-4">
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
          <p
            :if={@sheet.facts == nil}
            id="repo-sheet-reading"
            class="flex items-center gap-2 text-body-sm text-graphite"
          >
            <.spinner size="sm" /> Asking {@there}
          </p>
          <p :if={@sheet.facts == []} class="text-body-sm text-graphite">
            Nothing about this repo yet.
          </p>
          <ul :if={@sheet.facts not in [nil, []]} class="flex flex-col gap-1.5">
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
          phx-click={if @there, do: "track-repo-there", else: "track-repo"}
          disabled={@busy}
          {values(@on)}
        >
          Track as project
        </.button>
        <.button
          intent={:secondary}
          id="repo-chat"
          phx-click={if @there, do: "chat-repo-there", else: "chat-repo"}
          disabled={@busy}
          {values(@on)}
        >
          <.icon name="hero-chat-bubble-left-right-mini" class="size-4" /> Chat with {@pm}
        </.button>
      </footer>
    </.sheet>
    """
  end

  defp values(on), do: for({key, value} <- on, do: {"phx-value-#{key}", value})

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
  The project header (ontic.web.project.req.machine_strip): the crumbs with Artifacts, Pin and
  More, the title and a line about the project, New thread and Chat, then the PM with the
  machines it can run on (`project_pm/1`).

  The one ink button is Chat with the PM, or on a project with none, the same button, which
  makes the PM. New thread names the machine it starts on once there is more than one
  (`new_thread_split/1`). Edit, Upload files, Reload project and Archive sit in #project-more, a
  `Surfaces.menu/1`.
  """
  attr :project, :map, required: true
  attr :lead, :map, default: nil

  attr :chat, :map,
    default: nil,
    doc: "the conversation that leads here, `Ontic.Projects.Lead.chat/2`"

  attr :machines, :map, required: true, doc: "from `OnticWeb.ProjectLive.Machines.read/1`"
  attr :facts, :map, default: nil, doc: "from `OnticWeb.ProjectLive.FactsLine.read/2`"
  attr :crumbs, :list, required: true
  attr :upload_ref, :string, required: true

  def project_head(assigns) do
    assigns = assign(assigns, there: assigns.machines.there, start: assigns.machines.new_thread)

    ~H"""
    <%!-- On the phone the bar names the project and goes back to Projects. Its add action
         starts a thread while there is nothing to choose. Else the button below has the choice,
         so the bar has none (docs/design/STYLE.md, Phone rows). --%>
    <.page_bar crumbs={@crumbs} title={@project.name}>
      <:trailing>
        <.icon_button
          :if={@start && @start.main && !chooses?(@start)}
          id="new-thread-bar"
          icon="hero-plus"
          label="New thread"
          phx-click="new_thread"
          disabled={@start.main.name in @machines.starting}
        />
      </:trailing>
    </.page_bar>
    <header id="project-head" class="mb-4">
      <div class="flex min-h-8 items-center gap-1">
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
        <p class="min-w-0 truncate text-body-sm text-graphite desk:hidden">{about(@project)}</p>
        <.lamp
          :if={not is_nil(@project.archived_at)}
          id="project-archived-lamp"
          kind="quiet"
          variant={:text}
          class="ml-2"
        >
          Archived
        </.lamp>
        <div class="ml-auto flex shrink-0 items-center gap-0.5">
          <.button
            :if={not is_nil(@project.archived_at)}
            id="head-restore-project"
            type="button"
            intent={:recovery}
            size="xs"
            phx-click="unarchive-project"
          >
            Restore
          </.button>
          <.live_component
            module={OnticWeb.DrawerToggle}
            id="artifacts-trigger"
            look={:button}
            quiet
          />
          <.icon_button
            :if={is_nil(@project.archived_at)}
            id="head-pin"
            icon={if @project.rail_pinned, do: "hero-bookmark-solid", else: "hero-bookmark"}
            label={if @project.rail_pinned, do: "Unpin from sidebar", else: "Pin to sidebar"}
            title={if @project.rail_pinned, do: "Unpin from sidebar", else: "Pin to sidebar"}
            phx-click="pin-toggle"
          />
          <.menu id="project-more" label="Project actions">
            <:trigger icon="hero-ellipsis-horizontal" label="More actions" />
            <:item
              id="edit-project"
              icon="hero-pencil-mini"
              navigate={"/projects/#{@project.slug}/edit"}
            >
              Edit project
            </:item>
            <:item id="menu-upload" icon="hero-arrow-up-tray-mini" for={@upload_ref}>
              Upload files
            </:item>
            <:item id="menu-refresh" icon="hero-arrow-path-mini" on_pick="refresh">
              Reload project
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
      </div>

      <%!-- The actions wrap under the title once the title would keep less
           than 20rem, so it never breaks a word to a line. --%>
      <div class="flex flex-col gap-3.5 desk:flex-row desk:flex-wrap desk:items-end desk:justify-between desk:gap-4">
        <div class="min-w-0 desk:flex-1 desk:basis-80">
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
            class={[
              "mt-1.5 max-w-(--o-measure) wrap-anywhere text-body-sm text-graphite",
              is_nil(@project.handover_from) && "max-desk:hidden"
            ]}
          >
            <span class="max-desk:hidden">{about(@project)}.</span>
            <span :if={@project.handover_from}>Takes over from {@project.handover_from}.</span>
          </p>
        </div>
        <div class="flex max-w-full gap-2">
          <.new_thread_split :if={@start} start={@start} starting={@machines.starting} />
          <.button
            :if={@chat}
            intent={:primary}
            id="chat-lead"
            navigate={"/chat/" <> @chat.slug}
            class="max-desk:min-w-20 max-desk:flex-1"
          >
            <span>Chat<span class="sr-only"> with {@chat.name}</span></span>
          </.button>
          <.button
            :if={@there && @there.path}
            intent={:primary}
            id="chat-lead-there"
            navigate={@there.path}
            class="max-desk:min-w-20 max-desk:flex-1"
          >
            <span>Chat<span class="sr-only"> with {@there.name} on {@there.machine}</span></span>
          </.button>
          <.form
            :if={!@lead and !@there and is_nil(@project.archived_at)}
            for={%{}}
            id="start-pm-form"
            phx-submit="start-pm"
            class="max-desk:min-w-0 max-desk:flex-1"
          >
            <.button
              intent={:primary}
              type="submit"
              id="chat-lead"
              phx-disable-with="Opening chat"
              class="max-desk:w-full"
            >
              <span>Chat<span class="sr-only"> with {pm_name(@project.name)}</span></span>
            </.button>
          </.form>
        </div>
      </div>
      <.project_pm :if={is_nil(@project.archived_at)} view={@machines} />
      <.facts_line :if={@facts} facts={@facts} slug={@project.slug} />
    </header>
    """
  end

  attr :start, :map, required: true, doc: "`new_thread` of `OnticWeb.ProjectLive.Machines`"
  attr :starting, :list, required: true

  # New thread. The first half starts at once on the machine its tag names, and the arrow lists
  # the other machines and the logins of this one. A host that cannot take one leaves the list
  # alone, with the reason.
  defp new_thread_split(assigns) do
    assigns = assign(assigns, list?: assigns.start.others != [] or assigns.start.logins != [])

    ~H"""
    <div id="new-thread-split" class={["flex min-w-0", !chooses?(@start) && "max-desk:hidden"]}>
      <.button
        :if={@start.main}
        id="new-thread"
        phx-click={start_thread(@start.main)}
        disabled={@start.main.name in @starting}
        class={["min-w-0 shrink", @list? && "rounded-r-none"]}
      >
        <.new_thread_words tag={@start.tag} />
      </.button>
      <.menu
        :if={@list?}
        id="new-thread-on"
        label={if @start.others != [], do: "Start the thread on", else: "Start the thread with"}
        title
        class="flex shrink-0"
      >
        <:trigger
          label={list_label(@start)}
          chevron="hero-chevron-down-mini"
          class={[
            "inline-flex items-center gap-1.5 border border-control-edge text-meta font-medium text-ink-2 contrast-more:border-edge hover:border-edge hover:bg-hover hover:text-ink aria-expanded:bg-hover aria-expanded:text-ink",
            if(@start.main,
              do: "rounded-r-md border-l-0 px-2 max-desk:min-w-(--o-hit) max-desk:justify-center",
              else: "min-h-(--o-control) rounded-md px-3.5 max-desk:min-h-(--o-hit)"
            )
          ]}
        >
          <.new_thread_words :if={is_nil(@start.main)} tag={@start.tag} />
        </:trigger>
        <:item
          :for={machine <- @start.others}
          id={"new-thread-on-" <> dom(machine)}
          icon="hero-server-stack-mini"
          disabled={machine.name in @starting}
          on_pick={start_thread(machine)}
        >
          {machine.name}<span :if={machine.here?} class="text-graphite"> · this machine</span>
        </:item>
        <:item
          :for={{login, i} <- Enum.with_index(@start.logins)}
          id={"new-thread-#{login.harness}-#{login.profile}"}
          heading={i == 0 && @start.others != [] && "This machine, with"}
          on_pick={JS.push("new_thread", value: %{pair: "#{login.harness}:#{login.profile}"})}
        >
          <OnticWeb.ThreadComponents.pair
            harness={login.harness}
            profile={login.profile}
            domain={login.domain}
            account={login.account}
          />
        </:item>
        <:note :if={@start.why}>{@start.why}</:note>
      </.menu>
    </div>
    """
  end

  # Whether New thread shows on the phone's page, not as the bar's plus.
  defp chooses?(start), do: start.tag != nil or start.others != [] or start.logins != []

  defp list_label(%{main: nil}), do: "New thread"
  defp list_label(%{logins: []}), do: "New thread on another machine"
  defp list_label(%{others: []}), do: "New thread with another login"
  defp list_label(_both), do: "New thread on another machine or login"

  attr :tag, :string, required: true

  defp new_thread_words(assigns) do
    ~H"""
    <%!-- One line high. With no room for both, the machine's name wraps out of sight and the
         words stay. It is still in the button's name. --%>
    <span class="flex h-5 min-w-0 flex-wrap content-start items-center justify-center gap-x-1.5 overflow-hidden">
      <span class="flex h-5 items-center gap-1.5">
        <.icon name="hero-plus-mini" class="size-4" />
        <span>New thread<span :if={@tag} class="sr-only"> on</span></span>
      </span>
      <.instance_tag :if={@tag} name={@tag} variant={:pill} class="max-w-32" />
    </span>
    """
  end

  defp start_thread(%{here?: true}), do: JS.push("new_thread")

  defp start_thread(%{name: name}),
    do: JS.push("new-thread-there", value: %{instance: name})

  attr :view, :map, required: true

  # The PM, where it runs, and one strip with every machine that has the project. A tap on a
  # machine opens what it offers. With one machine there is no strip.
  defp project_pm(assigns) do
    ~H"""
    <section id="project-pm" aria-label="PM" class="mt-4 grid min-w-0 gap-2">
      <p class="flex flex-wrap items-baseline gap-x-2 text-body-sm text-graphite">
        <b class="text-body font-semibold wrap-anywhere text-ink">
          {@view.pm || if(@view.there, do: "PM", else: "No PM yet")}
        </b>
        <span :if={!@view.busy? and @view.says != ""} id="lead-pin" class="text-pretty wrap-anywhere">
          {@view.says}
        </span>
        <span :if={@view.busy?} id="lead-busy" role="status" class="inline-flex items-center gap-1.5">
          <.spinner size="sm" /> Moving the PM
        </span>
      </p>
      <div
        :if={@view.machines != []}
        id="lead-place"
        role="group"
        aria-label="Machines"
        class="relative flex flex-wrap rounded-lg border border-line-strong"
      >
        <.machine
          :for={{machine, i} <- Enum.with_index(@view.machines)}
          machine={machine}
          first={i == 0}
          many={length(@view.machines) > 3}
          busy={@view.busy?}
          starting={machine.name in @view.starting}
        />
        <.menu
          :if={@view.places != []}
          id="project-places"
          label="Not set up yet"
          title
          class="shrink-0 max-desk:static"
        >
          <:trigger
            label={"#{length(@view.places)} more, not set up yet"}
            hide_chevron
            class={["h-full min-w-(--o-hit) px-3 text-graphite", segment(), divider()]}
          >
            +{length(@view.places)}
          </:trigger>
          <:item
            :for={place <- Enum.filter(@view.places, & &1.button?)}
            id={"set-up-" <> place.instance}
            icon="hero-plus-mini"
            disabled={place.busy?}
            stay
            on_pick={JS.push("set-up-project", value: %{instance: place.instance})}
          >
            <span class="grid min-w-0 py-1.5">
              <span>Set up on {place.instance}</span>
              <span
                id={"project-place-" <> place.instance}
                class="text-caption text-pretty text-graphite"
              >
                {if place.busy?, do: "Setting it up", else: place.say}
              </span>
            </span>
          </:item>
          <:note :for={place <- Enum.reject(@view.places, & &1.button?)}>
            <span id={"project-place-" <> place.instance}>{place.say}</span>
          </:note>
        </.menu>
      </div>
      <div
        :if={@view.notice}
        id="lead-notice"
        class={[
          "flex flex-wrap items-center gap-x-4 gap-y-2.5 rounded-lg py-2.5 pr-2.5 pl-3.5 text-body-sm text-ink",
          if(@view.notice.kind == :tied, do: "bg-turn-wash", else: "bg-well")
        ]}
      >
        <p
          id={if @view.notice.kind == :pick, do: "lead-pick", else: "lead-notice-text"}
          class="min-w-0 grow basis-60 text-pretty wrap-anywhere"
        >
          {@view.notice.text}
        </p>
        <div :if={@view.notice.hosts != []} class="flex gap-2 max-desk:w-full">
          <.button
            :for={machine <- @view.notice.hosts}
            id={"notice-host-" <> dom(machine)}
            phx-click={make_host(machine)}
            disabled={@view.busy?}
            class="max-desk:flex-1"
          >
            {if @view.notice.kind == :tied, do: "Use ", else: "Make "}{if machine.here?,
              do: "this machine",
              else: machine.name}{if @view.notice.kind == :gone, do: " host"}
          </.button>
        </div>
      </div>
    </section>
    """
  end

  attr :facts, :map, required: true
  attr :slug, :string, required: true

  # Whether the project's facts are the same on its machines. One quiet line, and a tap says what
  # stayed home and why.
  defp facts_line(assigns) do
    ~H"""
    <div
      id="project-facts"
      class="mt-1 flex flex-wrap items-start gap-x-3 text-meta text-graphite desk:mt-2"
    >
      <details
        id="facts-line"
        phx-mounted={JS.ignore_attributes("open")}
        class="group/facts min-w-0 open:basis-full"
      >
        <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-1.5 hover:text-ink desk:min-h-0 [&::-webkit-details-marker]:hidden">
          <.spinner :if={@facts.running?} size="sm" />
          <span class="min-w-0 text-pretty wrap-anywhere">
            {@facts.says}<span :if={@facts.at} class="tabular-nums"> · {@facts.at}</span>
          </span>
          <.icon
            name="hero-chevron-down-micro"
            class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-open/facts:rotate-180"
          />
        </summary>
        <dl class="grid max-w-(--o-measure) gap-2 pt-1 pb-2 desk:pt-2">
          <div :for={one <- @facts.more} id={"facts-on-" <> dom(%{key: one.machine})}>
            <dt class="font-semibold wrap-anywhere text-ink-2">{one.machine}</dt>
            <dd :for={say <- one.says} class="text-pretty wrap-anywhere">{say}</dd>
          </div>
          <div :if={@facts.kept != []} id="facts-kept">
            <dt class="font-semibold text-ink-2">
              Kept on this machine by the check for passwords and keys
            </dt>
            <dd :for={fact <- @facts.kept} class="text-pretty wrap-anywhere">
              <.link
                navigate={"/memory?" <> URI.encode_query(fact: fact.ref)}
                class="inline-flex min-h-(--o-hit) items-center font-semibold text-ink-2 underline decoration-line-strong underline-offset-2 hover:text-ink desk:min-h-0"
              >{fact.ref}</.link>, rule “{fact.rule}”
            </dd>
          </div>
        </dl>
      </details>
      <.link
        :if={@facts.conflicts > 0}
        id="facts-conflicts"
        patch={"/projects/" <> @slug <> "?review=conflict"}
        class="inline-flex min-h-(--o-hit) items-center font-semibold text-ink-2 underline decoration-line-strong underline-offset-2 hover:text-ink desk:min-h-0"
      >
        {@facts.conflicts} {if @facts.conflicts == 1, do: "fact", else: "facts"} in conflict
      </.link>
    </div>
    """
  end

  attr :machine, :map, required: true
  attr :first, :boolean, required: true
  attr :many, :boolean, required: true, doc: "more than fit one line of a phone"
  attr :busy, :boolean, required: true
  attr :starting, :boolean, required: true

  defp machine(%{machine: machine} = assigns) do
    assigns =
      assign(assigns,
        id: "lead-row-" <> dom(machine),
        key: dom(machine),
        room: [
          "min-w-0 grow max-desk:static",
          if(assigns.many, do: "basis-36", else: "basis-0")
        ],
        class: ["w-full", segment(), !assigns.first && divider()],
        menu?: machine.make? or machine.chat != nil or machine.thread? or machine.older?
      )

    ~H"""
    <.menu :if={@menu?} id={@id} label={facts(@machine, " · ")} title class={@room}>
      <:trigger label={facts(@machine, ", ")} hide_chevron class={@class}>
        <.machine_words machine={@machine} many={@many} />
        <.icon
          name="hero-chevron-down-micro"
          class="ml-auto size-4 shrink-0 text-icon max-desk:hidden"
        />
      </:trigger>
      <:item
        :if={@machine.make?}
        id={if @machine.here?, do: "take-lead", else: "make-lead-" <> @key}
        icon="hero-check-mini"
        disabled={@busy}
        on_pick={make_host(@machine)}
      >
        Make host
      </:item>
      <:item
        :if={@machine.chat}
        id={"lead-chat-" <> @key}
        icon="hero-chat-bubble-left-right-mini"
        navigate={@machine.chat}
      >
        Open chat
      </:item>
      <:item
        :if={@machine.thread?}
        id={"lead-new-thread-" <> @key}
        icon="hero-plus-mini"
        disabled={@starting}
        on_pick={start_thread(@machine)}
      >
        New thread
      </:item>
      <:note :if={@machine.older?}>
        <span id={"lead-older-" <> @key}>
          {@machine.name} has an older Ontic. It keeps its own PM until it is updated.
        </span>
      </:note>
    </.menu>
    <div :if={!@menu?} id={@id} class={@room}>
      <div class={@class}><.machine_words machine={@machine} many={@many} /></div>
    </div>
    """
  end

  attr :machine, :map, required: true
  attr :many, :boolean, required: true

  defp machine_words(assigns) do
    ~H"""
    <%!-- The bar marks the host. In the turn color it asks the owner to pick one of two. --%>
    <span
      :if={@machine.host? or @machine.tied?}
      class={[
        "absolute inset-y-2 left-0 w-1 rounded-r-full",
        if(@machine.tied?, do: "bg-turn", else: "bg-ink")
      ]}
      aria-hidden="true"
    >
    </span>
    <span
      :if={mark = !@many && (@machine.host? or @machine.tied?) && @machine.pm && @machine.pm.mark}
      class="flex max-desk:hidden"
    >
      <.agent_mark mark={mark} size={24} presence={if !@machine.down?, do: @machine.pm.presence} />
    </span>
    <span class={[
      "min-w-0 truncate",
      if(@machine.host? or @machine.tied?, do: "font-semibold text-ink", else: "font-medium"),
      @machine.down? && !@machine.host? && "max-desk:text-stuck-ink"
    ]}>
      {@machine.name}
    </span>
    <span
      :if={@machine.pm && @machine.pm[:unread_reply?]}
      id={"lead-unread-" <> dom(@machine)}
      class="flex shrink-0 items-center"
      data-unread
    >
      <span class="size-2 rounded-full bg-ink" aria-hidden="true"></span>
      <span class="sr-only">New reply</span>
    </span>
    <span
      :if={@machine.state}
      class={[
        "min-w-0 shrink-9999 truncate font-regular max-desk:sr-only",
        if(@machine.down?, do: "text-stuck-ink", else: "text-graphite")
      ]}
    >
      {if @many && @machine.state == "This machine", do: "Here", else: @machine.state}
    </span>
    <span :if={@machine.pm && @machine.pm[:harness]} class="flex shrink-0 max-desk:hidden">
      <.harness_mark harness={@machine.pm.harness} />
    </span>
    """
  end

  defp segment do
    "relative flex h-(--o-row) items-center gap-2 rounded-lg px-3 text-left text-body-sm text-ink-2 " <>
      "enabled:hover:bg-hover aria-expanded:bg-hover max-desk:h-(--o-hit) max-desk:justify-center max-desk:px-2.5"
  end

  defp divider,
    do: "before:absolute before:inset-y-2.5 before:-left-px before:w-px before:bg-line-strong"

  defp facts(machine, between) do
    [
      machine.name,
      machine.state,
      if(machine.host?, do: "PM host"),
      machine.pm && machine.pm[:name],
      if(machine.pm && machine.pm[:unread_reply?], do: "New reply")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(between)
  end

  defp make_host(%{here?: true}), do: JS.push("take-lead")
  defp make_host(%{name: name}), do: JS.push("make-lead", value: %{instance: name})

  # The menus find their parts by selector, and a machine's name may hold a dot.
  defp dom(%{key: key}), do: String.replace(key, ~r/[^\w-]/u, "-")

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
  attr :instance, :string, default: nil, doc: "the linked machine that has the project"

  def project_threads(assigns) do
    {busy, quiet} = Enum.split_with(assigns.rows, &busy?/1)
    {first, more} = Enum.split(quiet, @quiet_shown)

    assigns =
      assign(assigns,
        shown: if(assigns.show_all, do: assigns.rows, else: busy ++ first),
        more: length(more),
        machines?: Enum.any?(assigns.rows, & &1[:instance]),
        mark: assigns.lead && lead_mark(assigns.lead, assigns.instance)
      )

    ~H"""
    <section
      :if={@rows != [] or @archived != []}
      id="project-threads"
      aria-labelledby="project-threads-h"
      class="my-4"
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
          <RailRows.tree_buttons row={Map.drop(row, [:helpers])} dom={row.id} />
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
          <.thread_link thread={thread} lead={@lead} mark={@mark} instance={@instance} />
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

    active = RailList.active_below(groups, peers, focus)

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
  attr :instance, :string, required: true

  defp thread_link(assigns) do
    ~H"""
    <.link
      navigate={
        if @instance,
          do: Ontic.Fleet.Remote.thread_path(@instance, @thread.id),
          else: "/chat/" <> @thread.id
      }
      id={"project-thread-" <> @thread.id}
      class={[
        "flex min-h-(--o-hit) items-center gap-2.5 rounded-md px-2 py-1.5 text-body-sm hover:bg-hover",
        "text-graphite"
      ]}
    >
      <.agent_mark :if={@mark} mark={@mark} size={24} />
      <span class="min-w-0 flex-1 truncate font-semibold">
        {Ontic.Threads.Thread.display_title(@thread.title) || (@lead && @lead.name) || "Thread"}
      </span>
      <.harness_mark :if={@thread.harness} harness={@thread.harness} />
    </.link>
    """
  end

  # A linked machine sends the mark of its lead ready to draw.
  defp lead_mark(lead, nil), do: Ontic.Agents.Icon.mark_for(lead)
  defp lead_mark(lead, _instance), do: lead[:mark]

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
  attr :href, :string, default: nil, doc: "the facts that cite it"

  attr :open, :any,
    default: nil,
    doc: "where a source of a linked machine opens, as {:file | :archive | :link, href}"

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
      <.button
        :if={@open}
        id={"source-open-" <> @source.id}
        size="sm"
        intent={:tertiary}
        aria-label={"Open " <> @label}
        {opens(@open)}
      >
        Open
      </.button>
      <span
        :if={@count > 0 and @href == nil}
        class="shrink-0 px-2 text-meta text-graphite tabular-nums"
      >
        {@count} {if(@count == 1, do: "fact", else: "facts")}
      </span>
      <%= if @count > 0 and @href != nil do %>
        <.link
          patch={@href}
          id={"source-count-" <> @source.id}
          class="inline-flex min-h-(--o-control-sm) shrink-0 items-center rounded-md px-2 text-meta font-semibold text-ink-2 tabular-nums hover:bg-hover hover:text-ink"
        >
          {@count} {if(@count == 1, do: "fact", else: "facts")}
        </.link>
      <% else %>
        <span
          :if={@count == 0}
          class={["shrink-0 px-2 text-meta text-graphite", @open && "max-desk:hidden"]}
        >
          No facts yet
        </span>
      <% end %>
    </div>
    """
  end

  defp opens({:archive, href}), do: [navigate: href]
  defp opens({_file_or_link, href}), do: [href: href, target: "_blank", rel: "noopener"]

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
  Files being uploaded, each with its own progress, or why it failed. One that this machine has
  whole goes on `to` a linked machine, one after the other.
  """
  attr :upload, :map, required: true
  attr :to, :string, default: nil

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
          {if @to && entry.done?, do: "Sending to #{@to}", else: "#{entry.progress}%"}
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

  @doc "What the owner reads once a file is stored."
  def uploaded(upload) do
    if Ontic.Sources.readable?(upload.path),
      do: "Uploaded #{upload.name}.",
      else:
        "Uploaded #{upload.name}. Ontic can't read this kind of file, so it finds no facts in it."
  end

  @doc "Why the file `name` was not stored."
  def not_saved(:enospc, name),
    do: "The disk is full, so #{name} was not saved. Free some space, then upload it again."

  def not_saved(_reason, name), do: "Could not save #{name}. Upload it again."

  @doc "Why an upload was refused."
  def upload_error({:writer_failure, :enospc}),
    do: "Not uploaded. The disk is full. Free some space, then try again."

  def upload_error(:too_many_files), do: "Upload up to 1,000 files at a time."
  def upload_error(_other), do: "Not uploaded. Try again."
end
