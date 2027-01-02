defmodule OnticWeb.NewProjectLive.Steps do
  @moduledoc """
  What the wizard at /projects/new draws (ontic.web.project.req.new_project): the stepper, its three
  steps, the summary beside them, the footer and the list of what runs once the project is made.
  """
  use OnticWeb, :html

  alias Ontic.Agents.Icon
  alias Ontic.Projects.Project
  alias OnticWeb.{Glyphs, MachineLoad}
  alias OnticWeb.NewProjectLive.{Launch, Places, Wizard}

  @steps [{1, "Source", "Source"}, {2, "Identity", "Identity"}, {3, "Team & machines", "Team"}]

  @modes [
    {"existing", "hero-folder-open", "Existing folder or repo", "Existing",
     "Work in code you have"},
    {"new", "hero-folder-plus", "New folder", "New folder", "Start from nothing"},
    {"none", "hero-light-bulb", "No folder", "No folder", "Plan, triage or research"}
  ]

  @domains [
    {:personal, "Your own logins and machines."},
    {:work, "Work logins and machines only."}
  ]

  @kinds %{
    "unit" => "One repo or one goal with its own PM.",
    "initiative" => "An effort that other projects are a part of.",
    "program" => "The widest kind. Initiatives and units go under it."
  }

  # How many repos show before Show all.
  @cap 8

  @doc "Why the owner cannot go on from the step they are on, or nil."
  @spec blocked(Wizard.t(), Places.t()) :: String.t() | nil
  def blocked(%{step: 3} = wizard, places),
    do: Wizard.blocked(wizard, 3) || Places.blocked(wizard, places)

  def blocked(wizard, _places), do: Wizard.blocked(wizard, wizard.step)

  ## The stepper

  attr :wizard, :map, required: true
  attr :run, :map, default: nil

  def stepper(assigns) do
    assigns = assign(assigns, steps: @steps)

    ~H"""
    <ol
      id="wizard-steps"
      aria-label="Steps"
      class="flex shrink-0 items-center gap-2 border-b border-line px-4 py-1 max-desk:justify-between desk:gap-3 desk:px-5 desk:py-2.5"
    >
      <%= for {n, long, short} <- @steps do %>
        <li :if={n > 1} aria-hidden="true" class="h-px max-w-14 flex-1 bg-line-strong"></li>
        <li>
          <button
            type="button"
            id={"wizard-step-#{n}"}
            phx-click="step"
            phx-value-to={n}
            aria-current={@run == nil and n == @wizard.step and "step"}
            disabled={@run != nil or not Wizard.reach?(@wizard, n)}
            class="group/step -mx-1.5 flex min-h-(--o-hit) items-center gap-2 rounded-sm px-1.5 text-meta font-medium whitespace-nowrap text-graphite not-disabled:hover:text-ink disabled:cursor-not-allowed aria-[current=step]:font-semibold aria-[current=step]:text-ink desk:min-h-(--o-control)"
          >
            <span class="grid size-5.5 shrink-0 place-items-center rounded-round border border-edge text-caption leading-flat font-semibold group-aria-[current=step]/step:border-ink group-aria-[current=step]/step:bg-ink group-aria-[current=step]/step:text-canvas">
              <%= if done?(@wizard, @run, n) do %>
                <.icon name="hero-check-micro" class="size-3.5" />
                <span class="sr-only">Done</span>
              <% else %>
                {n}
              <% end %>
            </span>
            <span class="max-desk:hidden">{long}</span>
            <span class="desk:hidden">{short}</span>
          </button>
        </li>
      <% end %>
    </ol>
    """
  end

  defp done?(_wizard, run, _n) when run != nil, do: true
  defp done?(wizard, _run, n), do: n < wizard.step

  ## 1. Source

  attr :wizard, :map, required: true
  attr :places, :map, required: true

  def source(assigns) do
    assigns = assign(assigns, modes: @modes)

    ~H"""
    <.heading id="wizard-h">Where does this project live?</.heading>
    <div
      role="radiogroup"
      aria-labelledby="wizard-h"
      class="grid grid-cols-3 gap-2 desk:gap-2.5 [&>*]:min-w-0"
    >
      <.tile
        :for={{mode, icon, long, short, says} <- @modes}
        id={"wizard-mode-" <> mode}
        name="mode"
        value={mode}
        checked={@wizard.mode == mode}
        class="max-desk:p-2.5"
      >
        <.icon name={icon} class="size-6 text-icon" />
        <span class="mt-1.5 truncate text-body-sm font-semibold text-ink max-desk:text-meta">
          <span class="max-desk:hidden">{long}</span><span class="desk:hidden">{short}</span>
        </span>
        <span class="text-meta text-graphite max-desk:hidden">{says}</span>
      </.tile>
    </div>
    <%= case @wizard.mode do %>
      <% "existing" -> %>
        <.existing wizard={@wizard} places={@places} />
      <% "new" -> %>
        <.new_folder wizard={@wizard} />
      <% "none" -> %>
        <.no_folder />
    <% end %>
    """
  end

  attr :wizard, :map, required: true
  attr :places, :map, required: true

  defp existing(assigns) do
    rows = Wizard.rows(assigns.wizard)
    shown = if assigns.wizard.all?, do: rows, else: Enum.take(rows, @cap)
    assigns = assign(assigns, rows: shown, total: length(rows), here: assigns.wizard.here)

    ~H"""
    <div class="flex gap-2 max-desk:flex-col">
      <div class="relative min-w-0 flex-1">
        <.icon
          name="hero-magnifying-glass-mini"
          class="pointer-events-none absolute top-1/2 left-3 size-5 -translate-y-1/2 text-icon"
        />
        <.input
          bare
          id="wizard-filter"
          name="q"
          value={@wizard.q}
          class="pl-10! desk:min-h-(--o-hit)"
          placeholder="Filter detected repos or paste a path..."
          aria-label="Filter detected repos or paste a path"
          autocomplete="off"
          autocapitalize="off"
          spellcheck="false"
          phx-debounce="120"
          data-first
        />
      </div>
      <.button
        id="wizard-browse"
        type="button"
        phx-click="browse"
        phx-value-for="source"
        class="desk:min-h-(--o-hit)"
      >
        <.icon name="hero-folder-open-mini" class="size-5" /> Browse folders...
      </.button>
    </div>
    <div class="overflow-hidden rounded-lg border border-line-strong bg-canvas panel:flex panel:min-h-60 panel:flex-col">
      <div
        id="wizard-repos"
        role="radiogroup"
        aria-label="Detected repos"
        class="grid grid-cols-1 divide-y divide-line panel:min-h-0 panel:overflow-y-auto [&>*]:min-w-0"
      >
        <.repo :for={row <- @rows} row={row} wizard={@wizard} />
        <div :if={@total > length(@rows)} class="grid justify-items-center py-1">
          <.button
            id="wizard-show-all"
            type="button"
            intent={:tertiary}
            size="sm"
            phx-click="toggle"
            phx-value-what="all"
          >
            Show all {@total} repos
          </.button>
        </div>
      </div>
      <%= cond do %>
        <% @wizard.repos == nil or @wizard.typed == :reading -> %>
          <p
            id="wizard-reading"
            class="flex items-center justify-center gap-2 px-4 py-10 text-meta text-graphite"
          >
            <.spinner size="md" /> {if @wizard.repos,
              do: "Reading that folder",
              else: "Looking for your repos"}
          </p>
        <% @rows == [] -> %>
          <.empty_state id="wizard-none" icon="hero-folder">
            {nothing(@wizard)}
            <:action>
              <.button type="button" size="sm" phx-click="browse" phx-value-for="source">
                Browse folders...
              </.button>
            </:action>
          </.empty_state>
        <% true -> %>
      <% end %>
      <.strip id="wizard-says" class="mt-auto border-t border-line">
        <%= if source = @wizard.source do %>
          <.fact ok={source.git?}>{if source.git?, do: "Git repo", else: "No Git repo"}</.fact>
          <.fact ok={source.domain != nil}>
            {if source.domain,
              do: domain_word(source.domain) <> " domain detected",
              else: "No domain detected"}
          </.fact>
          <.fact ok={source.bw?}>
            {if source.bw?, do: "bw board found", else: "No bw board"}
          </.fact>
          <.fact :if={ready(@places, source) != []} ok>
            Checkout ready on {sentence(ready(@places, source))}
          </.fact>
        <% else %>
          <.icon name="hero-cursor-arrow-rays-micro" class="size-3.5 shrink-0 text-icon" />
          <span class="min-w-0 flex-1">
            Pick one and Ontic fills in the name, address and domain.
          </span>
        <% end %>
      </.strip>
    </div>
    """
  end

  defp nothing(%{typed: %{error: why}, q: q} = wizard),
    do: if(Wizard.path?(q), do: why, else: nothing(%{wizard | typed: nil}))

  defp nothing(%{q: q}) do
    if String.trim(q) == "",
      do: "No repos found on this machine yet. Pick any folder.",
      else: "No detected repo matches “#{String.trim(q)}”."
  end

  defp ready(places, source) do
    for machine <- places.machines,
        machine != source.machine,
        match?(%{kind: :ready}, places.found[machine]),
        do: machine
  end

  attr :row, :map, required: true
  attr :wizard, :map, required: true

  defp repo(assigns) do
    assigns =
      assign(assigns,
        entry: assigns.row.entry,
        on?: Wizard.same?(assigns.row, assigns.wizard.picked)
      )

    ~H"""
    <label
      data-repo={@entry.name}
      class={[
        "relative flex min-h-13 cursor-pointer items-center gap-3 px-3.5 py-1.5 hover:bg-hover max-desk:min-h-15 max-desk:gap-2.5 max-desk:px-3",
        "has-focus-visible:rounded-lg has-focus-visible:ring-2 has-focus-visible:ring-focus has-focus-visible:ring-inset",
        "has-disabled:cursor-not-allowed has-disabled:hover:bg-transparent",
        picked_bar()
      ]}
    >
      <input
        type="radio"
        name="source"
        value={Wizard.row_value(@row)}
        checked={@on?}
        disabled={@entry.already_in_ontic?}
        class="peer sr-only"
      />
      <.tick class="peer-disabled:opacity-50" />
      <span class="grid min-w-0 flex-1 gap-px">
        <span class="flex min-w-0 items-center gap-2">
          <span class={[
            "truncate text-body-sm",
            if(@entry.already_in_ontic?,
              do: "font-medium text-graphite",
              else: "font-semibold text-ink"
            )
          ]}>
            {Wizard.title(@entry.path)}
          </span>
          <.domain_tag :if={@entry.domain} domain={@entry.domain} class="shrink-0" />
          <.instance_tag :if={@row.machine != @wizard.here} name={@row.machine} variant={:pill} />
        </span>
        <span class="flex min-w-0 items-center gap-3 text-caption text-graphite">
          <.path path={@entry.display_path} />
          <span :if={@entry.branch} class="flex min-w-0 shrink-0 items-center gap-1">
            <.icon name="hero-share-micro" class="size-3 shrink-0 rotate-90 text-icon" />
            <span class="max-w-40 truncate max-desk:max-w-20">{@entry.branch}</span>
          </span>
          <span :if={@entry.remote} class="flex min-w-0 items-center gap-1 max-desk:hidden">
            <.icon name="hero-cloud-micro" class="size-3 shrink-0 text-icon" />
            <span class="truncate">{@entry.remote}</span>
          </span>
        </span>
      </span>
      <span
        :if={@entry.already_in_ontic?}
        class="flex shrink-0 items-center gap-1 text-caption font-medium text-graphite"
      >
        <.icon name="hero-check-micro" class="size-3.5" />
        <span class="max-desk:hidden">Already in Ontic</span><span class="desk:hidden">In Ontic</span>
      </span>
      <span :if={not @entry.already_in_ontic?} class="flex shrink-0 items-center gap-1">
        <.chip :if={@entry.bw?} mono>bw</.chip>
        <.chip :if={@entry.spec?} mono>.spec</.chip>
      </span>
    </label>
    """
  end

  attr :wizard, :map, required: true

  defp new_folder(assigns) do
    assigns = assign(assigns, error: Wizard.folder_error(assigns.wizard))

    ~H"""
    <div class="grid grid-cols-1 gap-3.5 desk:grid-cols-5 [&>*]:min-w-0">
      <div class="desk:col-span-3">
        <span id="wizard-parent-l" class="mb-1 block text-meta font-semibold text-ink-2">
          Parent folder
        </span>
        <div class="flex gap-2">
          <output
            id="wizard-parent"
            aria-labelledby="wizard-parent-l"
            class="flex min-h-(--o-hit) min-w-0 flex-1 items-center gap-2 rounded-md border border-line bg-well px-3 text-ink-2"
          >
            <.path path={shown(@wizard.parent)} class="text-meta" />
          </output>
          <.button
            id="wizard-browse-parent"
            type="button"
            phx-click="browse"
            phx-value-for="parent"
            class="min-h-(--o-hit)"
          >
            Browse...
          </.button>
        </div>
      </div>
      <div class="desk:col-span-2">
        <label for="wizard-folder" class="mb-1 block text-meta font-semibold text-ink-2">
          Folder name
        </label>
        <.input
          bare
          id="wizard-folder"
          name="folder"
          value={@wizard.folder}
          errors={List.wrap(@error)}
          class="font-mono min-h-(--o-hit)"
          placeholder="juniper"
          autocomplete="off"
          autocapitalize="off"
          spellcheck="false"
          data-first
        />
      </div>
    </div>
    <.field_error :if={@error}>{@error}</.field_error>
    <div class="overflow-hidden rounded-lg border border-line-strong bg-canvas">
      <.setting
        id="wizard-git"
        what="git"
        on={@wizard.git?}
        label="Initialize Git repository"
        says="Workers need one to work on branches."
      />
      <.setting
        id="wizard-bw"
        what="bw"
        on={@wizard.git? and @wizard.bw?}
        disabled={not @wizard.git?}
        label="Initialize bw ticket board"
        says={
          if @wizard.git?,
            do: "Keeps the tickets in the repo, beside the code.",
            else: "Needs a Git repository."
        }
      />
      <.strip id="wizard-creates">
        <.icon name="hero-folder-plus-micro" class="size-3.5 shrink-0 text-icon" />
        <%= if @wizard.source && !@error do %>
          <span>Creates</span>
          <span class="min-w-0 font-mono wrap-anywhere text-ink">{@wizard.source.shown}</span>
          <span>on</span>
          <.instance_tag name={@wizard.source.machine} variant={:pill} />
        <% else %>
          <span class="min-w-0 flex-1">Name the folder to see the exact path.</span>
        <% end %>
      </.strip>
    </div>
    """
  end

  defp shown(%{entry: entry}), do: entry.display_path
  defp shown(nil), do: "Pick a folder"

  attr :id, :string, required: true
  attr :what, :string, required: true
  attr :on, :boolean, required: true
  attr :disabled, :boolean, default: false
  attr :label, :string, required: true
  attr :says, :string, required: true

  defp setting(assigns) do
    ~H"""
    <div class="flex items-center gap-4 border-b border-line px-3.5 py-2">
      <span class="grid min-w-0 flex-1">
        <span class="text-body-sm font-semibold text-ink">{@label}</span>
        <span class="text-meta text-graphite">{@says}</span>
      </span>
      <.switch
        id={@id}
        on={@on}
        disabled={@disabled}
        label={@label}
        phx-click="toggle"
        phx-value-what={@what}
      />
    </div>
    """
  end

  defp no_folder(assigns) do
    ~H"""
    <div
      id="wizard-no-folder"
      class="grid flex-1 content-center justify-items-center gap-1.5 px-6 py-8 text-center text-graphite"
    >
      <.icon name="hero-chat-bubble-left-right" class="mb-1.5 size-8 text-icon" />
      <p class="text-body-sm font-semibold text-ink">A project without code</p>
      <p class="max-w-md text-body-sm text-pretty">
        It has threads, tickets, facts and a PM, and no folder on any machine.
      </p>
      <ul class="mt-2.5 grid gap-1.5 text-left text-meta">
        <li class="flex items-center gap-1.5">
          <.icon name="hero-check-micro" class="size-3.5 shrink-0 text-live-ink" />
          Good for planning, triage and research
        </li>
        <li class="flex items-center gap-1.5">
          <.icon name="hero-check-micro" class="size-3.5 shrink-0 text-live-ink" />
          Add a folder later in Edit project
        </li>
      </ul>
    </div>
    """
  end

  ## 2. Identity

  attr :wizard, :map, required: true
  attr :parents, :list, required: true

  def identity(assigns) do
    wizard = assigns.wizard

    assigns =
      assign(assigns,
        fields: wizard.fields,
        address_error: Wizard.address_error(wizard),
        domain: Wizard.domain(wizard),
        detected: wizard.source && wizard.source.domain,
        domains: @domains,
        kind: wizard.fields["kind"] || "unit",
        kinds: @kinds,
        description_error: wizard.form.errors[:description] != nil,
        max: Project.description_max()
      )

    ~H"""
    <.heading id="wizard-h">Name it and pick its domain</.heading>
    <div>
      <label for="wizard-name" class="mb-1 block text-meta font-semibold text-ink-2">
        Project name
      </label>
      <.input
        bare
        id="wizard-name"
        name="project[name]"
        value={@fields["name"]}
        class="min-h-13! px-3.5! text-lead! font-semibold"
        placeholder="Meadow"
        autocomplete="off"
        data-first
      />
      <div class="mt-1 flex min-h-(--o-hit) items-center gap-1 text-meta text-graphite desk:min-h-(--o-control-sm)">
        <%= if @wizard.address? do %>
          <label for="wizard-slug" class="shrink-0 pl-0.5 font-mono">/projects/</label>
          <.input
            bare
            id="wizard-slug"
            name="project[slug]"
            value={@fields["slug"]}
            size="sm"
            errors={List.wrap(@address_error)}
            class="w-full max-w-70 font-mono"
            autocomplete="off"
            autocapitalize="off"
            spellcheck="false"
            phx-mounted={JS.focus()}
          />
        <% else %>
          <span id="wizard-address" class="min-w-0 truncate pl-0.5 font-mono">
            /projects/{if @fields["slug"] in [nil, ""], do: "short-name", else: @fields["slug"]}
          </span>
        <% end %>
        <.button
          id="wizard-address-edit"
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click="toggle"
          phx-value-what="address"
          aria-label={if @wizard.address?, do: "Done with the address", else: "Edit the address"}
        >
          {if @wizard.address?, do: "Done", else: "Edit"}
        </.button>
      </div>
      <.field_error :if={@address_error}>{@address_error}</.field_error>
    </div>
    <div>
      <p id="wizard-domain-l" class="mb-1 text-meta font-semibold text-ink-2">Domain</p>
      <div
        role="radiogroup"
        aria-labelledby="wizard-domain-l"
        class="grid grid-cols-1 gap-2.5 desk:grid-cols-2 [&>*]:min-w-0"
      >
        <.tile
          :for={{domain, says} <- @domains}
          id={"wizard-domain-#{domain}"}
          name="project[domain]"
          value={to_string(domain)}
          checked={@domain == domain}
        >
          <span class="flex items-center gap-3">
            <span class="grid size-9 shrink-0 place-items-center rounded-md bg-well">
              <.icon name={tile_icon(domain)} class={["size-5", tint(domain)]} />
            </span>
            <span class="grid min-w-0 flex-1 gap-0.5">
              <span class="flex min-w-0 flex-wrap items-center gap-x-2.5 pr-7 text-body-sm font-semibold text-ink">
                {domain_word(domain)}
                <span
                  :if={@detected == domain}
                  data-detected
                  class="inline-flex items-center gap-1 text-caption font-medium text-graphite"
                >
                  <.icon name="hero-folder-micro" class="size-3" />Detected from folder
                </span>
              </span>
              <span class="text-meta text-graphite">{says}</span>
            </span>
          </span>
        </.tile>
      </div>
      <p
        :if={@domain == nil and @wizard.source != nil}
        id="wizard-domain-open"
        class="mt-1.5 text-meta text-graphite"
      >
        No rule says whose this folder is. Pick one.
      </p>
      <.refusal :if={@wizard.refusal} id="wizard-domain-refusal" class="mt-2">
        {@wizard.refusal}
      </.refusal>
    </div>
    <div>
      <label for="wizard-description" class="mb-1 block text-meta font-semibold text-ink-2">
        Description <span class="ml-1 font-regular text-graphite">Optional</span>
      </label>
      <.input
        bare
        type="textarea"
        rows="2"
        id="wizard-description"
        name="project[description]"
        value={@fields["description"]}
        placeholder="What the project is for, in a sentence or two"
        maxlength={@max}
      />
      <.field_error :if={@description_error}>At most {@max} characters</.field_error>
    </div>
    <div class="border-t border-line pt-1">
      <.fold id="wizard-more" label="More options" detail="Kind, parent project, takes over from">
        <div class="grid grid-cols-1 gap-3 [&>*]:min-w-0">
          <div>
            <p class="mb-1 text-meta font-semibold text-ink-2">Kind</p>
            <div class="flex items-center gap-3.5 max-desk:flex-col max-desk:items-stretch max-desk:gap-1.5">
              <.segmented
                id="wizard-kind"
                label="Kind"
                name="kind"
                value={@kind}
                on_pick="kind"
                options={
                  for kind <- ~w(unit initiative program),
                      do: %{value: kind, label: String.capitalize(kind)}
                }
                class="shrink-0"
              />
              <span class="text-meta text-graphite">{@kinds[@kind]}</span>
            </div>
          </div>
          <div class="grid grid-cols-1 gap-x-4 desk:grid-cols-2 [&>*]:min-w-0">
            <.picker
              id="wizard-parent-project"
              name="project[parent_id]"
              label="Parent project"
              prompt="No parent project"
              value={@fields["parent_id"] || ""}
              options={@parents}
            />
            <.input
              id="wizard-handover"
              name="project[handover_from]"
              label="Takes over from"
              value={@fields["handover_from"]}
              placeholder="An old agent, such as garden-chief"
              autocomplete="off"
            />
          </div>
          <p
            :if={String.trim(@fields["handover_from"] || "") != ""}
            class="text-meta text-graphite"
          >
            Adds a Handover tab for moving this agent's work into Ontic.
          </p>
        </div>
      </.fold>
    </div>
    """
  end

  defp tile_icon(:personal), do: "hero-home-mini"
  defp tile_icon(:work), do: "hero-briefcase-mini"
  defp tint(:personal), do: "text-domain-personal"
  defp tint(:work), do: "text-domain-work"

  ## 3. Team and machines

  attr :wizard, :map, required: true
  attr :places, :map, required: true
  attr :agents, :list, required: true

  def team(assigns) do
    %{wizard: wizard, places: places} = assigns
    host = Places.host(wizard, places)

    assigns =
      assign(assigns,
        host: host,
        hosts: Places.hosts(wizard, places),
        led: Places.led(places),
        others: places.machines -- [host],
        name: String.trim(wizard.fields["name"] || "")
      )

    ~H"""
    <.heading id="wizard-h">Who runs it, and where?</.heading>
    <div>
      <p id="wizard-pm-l" class="mb-1 text-meta font-semibold text-ink-2">Project manager</p>
      <div
        id="wizard-pms"
        role="radiogroup"
        aria-labelledby="wizard-pm-l"
        class="rounded-lg border border-line-strong bg-canvas"
      >
        <.pm value="new" wizard={@wizard} title={"Create " <> Wizard.pm_name(@wizard)}>
          <:mark><.agent_mark mark={:template} size={24} /></:mark>
          <:says>Plans the work, starts workers and reports to you.</:says>
          <p :if={@led} id="wizard-led" class="text-meta text-graphite">
            {@led.lead.name} on {@led.machine} runs it already, so no second PM is made.
          </p>
          <div
            :if={@led == nil and match?([_here, _other | _], @hosts)}
            class="flex flex-wrap items-center gap-x-3 gap-y-2"
          >
            <span id="wizard-host-l" class="text-meta font-medium text-graphite">Runs on</span>
            <div
              id="wizard-hosts"
              role="radiogroup"
              aria-labelledby="wizard-host-l"
              class="flex min-w-0 flex-wrap gap-1.5"
            >
              <label
                :for={machine <- @hosts}
                class="inline-flex min-h-(--o-hit) max-w-full cursor-pointer items-center gap-1.5 rounded-full border border-edge px-3 text-meta text-ink hover:bg-hover has-checked:border-ink has-checked:bg-ink has-checked:text-canvas has-focus-visible:ring-2 has-focus-visible:ring-focus has-focus-visible:ring-offset-2 has-focus-visible:ring-offset-canvas desk:min-h-(--o-control-sm)"
              >
                <input
                  type="radio"
                  name="host"
                  value={machine}
                  checked={machine == @host}
                  class="peer sr-only"
                />
                <span
                  aria-hidden="true"
                  class="size-1.75 shrink-0 rounded-round bg-live peer-checked:bg-canvas"
                />
                <span class="truncate font-mono">{machine}</span>
                <span
                  :if={load = MachineLoad.text(machine)}
                  class="text-caption tabular-nums"
                  title={"Load #{load} its cores"}
                >
                  {load}
                </span>
              </label>
            </div>
          </div>
          <p
            :if={match?(%{kind: :clone}, @places.found[@host])}
            class="flex items-center gap-1.5 text-meta text-graphite"
          >
            <.icon name="hero-arrow-down-tray-micro" class="size-3.5 shrink-0" />
            Clones the repo to {@host} first. That can take a while.
          </p>
        </.pm>
        <.pm value="agent" wizard={@wizard} title="Use an existing agent">
          <:mark><.icon name="hero-user-group" class="size-6 text-icon" /></:mark>
          <:says>An agent you have leads this project too.</:says>
          <.picker
            id="wizard-agent"
            name="agent"
            label="Agent"
            label_class="sr-only"
            class="w-full"
            prompt="Pick an agent"
            value={@wizard.agent || ""}
            options={
              for agent <- @agents,
                  do: %{value: agent.id, label: agent.name, mark: Icon.mark_for(agent)}
            }
          >
            <:option :let={agent}>
              <.agent_mark :if={agent[:mark]} mark={agent.mark} size={20} />
              <span class="min-w-0 truncate">{agent.label}</span>
            </:option>
          </.picker>
        </.pm>
        <.pm value="none" wizard={@wizard} title="No PM for now">
          <:mark><.icon name="hero-minus-circle" class="size-6 text-icon" /></:mark>
          <:says>You start threads yourself. Add a PM any time.</:says>
        </.pm>
      </div>
    </div>
    <div :if={@others != [] or @places.closed != []}>
      <p class="mb-1 text-meta font-semibold text-ink-2">Also set up on other machines</p>
      <ul
        id="wizard-places"
        class="divide-y divide-line overflow-hidden rounded-lg border border-line-strong bg-canvas"
      >
        <.place
          :for={machine <- @others}
          machine={machine}
          place={@places.found[machine]}
          wizard={@wizard}
          on?={Places.on?(@wizard, @places, machine)}
        />
        <li
          :for={{machine, domain} <- @places.closed}
          id={"wizard-place-" <> machine}
          class="flex min-h-14.5 items-center gap-3 px-3.5 py-1.5"
        >
          <span class="grid size-8 shrink-0 place-items-center">
            <.icon name="hero-lock-closed-mini" class="size-5 text-icon" />
          </span>
          <span class="grid min-w-0 flex-1">
            <span class="truncate font-mono text-meta font-semibold text-graphite">{machine}</span>
            <span class="text-meta text-graphite wrap-anywhere">
              Takes {domain} projects only, so {@name} stays off it.
            </span>
          </span>
        </li>
      </ul>
    </div>
    """
  end

  attr :value, :string, required: true
  attr :wizard, :map, required: true
  attr :title, :string, required: true
  slot :mark, required: true
  slot :says, required: true
  slot :inner_block

  defp pm(assigns) do
    assigns = assign(assigns, on?: assigns.wizard.pm == assigns.value)

    ~H"""
    <div class={["relative border-b border-line last:border-b-0", picked_bar()]}>
      <label
        id={"wizard-pm-" <> @value}
        class="flex min-h-14 cursor-pointer items-center gap-3 rounded-lg px-3.5 py-1.75 hover:bg-hover has-focus-visible:ring-2 has-focus-visible:ring-focus has-focus-visible:ring-inset"
      >
        <input type="radio" name="pm" value={@value} checked={@on?} class="peer sr-only" />
        <span class="grid size-8 shrink-0 place-items-center" aria-hidden="true">
          {render_slot(@mark)}
        </span>
        <span class="grid min-w-0 flex-1">
          <span class="text-body-sm font-semibold text-ink wrap-anywhere">{@title}</span>
          <span class="text-meta text-graphite">{render_slot(@says)}</span>
        </span>
        <.tick />
      </label>
      <div
        :if={@on? and @inner_block != []}
        class="grid grid-cols-1 gap-2 px-3.5 pb-3 empty:hidden desk:pl-14.5 [&>*]:min-w-0"
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  attr :machine, :string, required: true
  attr :place, :map, default: nil
  attr :wizard, :map, required: true
  attr :on?, :boolean, required: true

  defp place(assigns) do
    knows? = Places.knows?(assigns.wizard, assigns.machine)
    folder? = Places.folder?(assigns.wizard, assigns.machine)
    kind = assigns.place && assigns.place.kind

    assigns =
      assign(assigns,
        knows?: knows?,
        folder?: folder?,
        kind: kind,
        switch?: knows? and (folder? or kind in [:ready, :there, :clone, :bare]) and kind != :no
      )

    ~H"""
    <li
      id={"wizard-place-" <> @machine}
      data-kind={@kind}
      class="flex min-h-14.5 items-center gap-3 px-3.5 py-1.5"
    >
      <span class="grid size-8 shrink-0 place-items-center rounded-sm bg-well">
        <.icon
          name="hero-server-stack-mini"
          class={["size-5", if(@on?, do: "text-ink", else: "text-icon")]}
        />
      </span>
      <span class="grid min-w-0 flex-1">
        <span class="truncate font-mono text-meta font-semibold text-ink">{@machine}</span>
        <span class="text-meta text-graphite wrap-anywhere">
          <%= cond do %>
            <% not @knows? -> %>
              Update Ontic on {@machine} to set it up there without a PM.
            <% @place == nil -> %>
              <span class="inline-flex items-center gap-1.5"><.spinner /> Looking there</span>
            <% @kind == :ready -> %>
              {@place.say} · <span class="font-semibold text-live-ink">Ready</span>
            <% true -> %>
              {@place.say}
          <% end %>
        </span>
      </span>
      <.switch
        :if={@switch?}
        id={"wizard-tick-" <> @machine}
        on={@on?}
        disabled={@folder?}
        label={"Set up on " <> @machine}
        phx-click="tick"
        phx-value-machine={@machine}
      />
    </li>
    """
  end

  ## The run

  attr :run, :map, required: true
  attr :name, :string, required: true

  def run(assigns) do
    ~H"""
    <div
      id="wizard-run"
      class="mx-auto grid w-full max-w-md flex-1 grid-cols-1 content-center gap-5 py-6"
    >
      <.heading id="wizard-h">Setting up {@name}</.heading>
      <ol aria-live="polite">
        <li
          :for={step <- @run.steps}
          data-state={Launch.state(@run, step)}
          class="group/run relative flex min-h-14.5 gap-3.5 text-graphite not-last:before:absolute not-last:before:top-6.5 not-last:before:bottom-0.5 not-last:before:left-2.75 not-last:before:w-px not-last:before:bg-line-strong data-[state=done]:text-ink data-[state=now]:text-ink"
        >
          <span
            aria-hidden="true"
            class="grid size-5.75 shrink-0 place-items-center rounded-round border border-edge group-data-[state=done]/run:border-transparent group-data-[state=done]/run:bg-live-wash group-data-[state=done]/run:text-live-ink group-data-[state=now]/run:border-transparent"
          >
            <.icon
              :if={Launch.state(@run, step) == :done}
              name="hero-check-micro"
              class="size-3.5"
            />
            <.spinner :if={Launch.state(@run, step) == :now} size="lg" />
          </span>
          <span class="grid min-w-0 content-start gap-px">
            <span class="text-body-sm font-semibold wrap-anywhere">
              {step.title}<span :if={Launch.state(@run, step) == :done} class="sr-only">, done</span>
            </span>
            <span :if={step.detail} class="text-meta text-graphite wrap-anywhere">
              {step.detail}
            </span>
          </span>
        </li>
      </ol>
    </div>
    """
  end

  ## The footer

  attr :wizard, :map, required: true
  attr :places, :map, required: true
  attr :run, :map, default: nil

  def footer(assigns) do
    assigns = assign(assigns, why: !assigns.run && blocked(assigns.wizard, assigns.places))

    ~H"""
    <footer
      id="wizard-foot"
      data-band="bottom"
      class="layer-sticky flex shrink-0 items-center gap-3 border-t border-line px-5 py-3 max-desk:fixed max-desk:inset-x-0 max-desk:bottom-on-tabbar max-desk:flex-wrap max-desk:gap-2 max-desk:bg-canvas max-desk:px-4 max-desk:py-2.5 max-desk:in-data-keyboard-open:bottom-0 desk:sticky desk:bottom-0 desk:rounded-b-xl desk:bg-raised"
    >
      <.button
        :if={@run == nil and @wizard.step == 1}
        id="wizard-cancel"
        intent={:tertiary}
        navigate={~p"/projects"}
        class="desk:-ml-2"
      >
        Cancel
      </.button>
      <.button
        :if={@run == nil and @wizard.step > 1}
        id="wizard-back"
        type="button"
        phx-click="step"
        phx-value-to={@wizard.step - 1}
      >
        <.icon name="hero-arrow-left-micro" class="size-4" /> Back
      </.button>
      <span
        id="wizard-why"
        aria-live="polite"
        class="min-w-0 flex-1 text-right text-meta text-graphite empty:hidden max-desk:order-first max-desk:basis-full max-desk:text-center"
        phx-no-format
      >{@why || nil}</span>
      <.button
        id="wizard-next"
        type="submit"
        intent={:primary}
        disabled={@run != nil or @why != nil}
        aria-describedby={@why && "wizard-why"}
        class="ml-auto max-desk:min-h-12! max-desk:flex-1"
      >
        <%= cond do %>
          <% @run -> %>
            <.spinner size="md" /> Creating
          <% @wizard.step == 3 -> %>
            Create project <.keys />
          <% true -> %>
            Continue <.keys />
        <% end %>
      </.button>
    </footer>
    """
  end

  # The button's own ink, since a key on well would stand on its ink fill.
  defp keys(assigns) do
    ~H"""
    <kbd class="hidden text-caption font-medium pointer-fine:inline" aria-hidden="true">
      <span class="pc-keys:hidden">⌘↵</span><span class="hidden pc-keys:inline">Ctrl ↵</span>
    </kbd>
    """
  end

  ## The summary

  attr :wizard, :map, required: true
  attr :places, :map, required: true
  attr :agents, :list, required: true

  def summary(assigns) do
    %{wizard: wizard, places: places} = assigns

    assigns =
      assign(assigns,
        fields: wizard.fields,
        name: String.trim(wizard.fields["name"] || ""),
        says: String.trim(wizard.fields["description"] || ""),
        domain: Wizard.domain(wizard),
        source: wizard.source,
        host: Places.host(wizard, places),
        agent: Enum.find(assigns.agents, &(&1.id == wizard.agent)),
        led: Places.led(places),
        also: Places.ticked(wizard, places)
      )

    ~H"""
    <aside
      id="wizard-summary"
      aria-labelledby="wizard-summary-h"
      class="min-w-0 rounded-xl border border-line bg-raised p-4.5 shadow-hairline max-desk:rounded-none max-desk:border-0 max-desk:border-t max-desk:bg-transparent max-desk:px-0 max-desk:shadow-none panel:max-h-full panel:w-78 panel:shrink-0 panel:overflow-y-auto"
    >
      <h2 id="wizard-summary-h" class="text-meta font-semibold text-graphite">Project summary</h2>
      <div class="mt-3.5 flex items-center gap-3">
        <span class="grid size-10 shrink-0 place-items-center rounded-md bg-well" aria-hidden="true">
          <Glyphs.kind_glyph kind={:project} class="size-5" />
        </span>
        <div class="grid min-w-0">
          <p class={[
            "text-lead font-semibold tracking-snug wrap-anywhere",
            if(@name == "", do: "text-graphite", else: "text-ink")
          ]}>
            {if @name == "", do: "Untitled project", else: @name}
          </p>
          <p class="truncate font-mono text-caption text-graphite">
            /projects/{if @fields["slug"] in [nil, ""], do: "...", else: @fields["slug"]}
          </p>
        </div>
      </div>
      <p :if={@says != ""} class="mt-3 text-meta text-ink-2 wrap-anywhere">{@says}</p>
      <dl class="mt-4 text-meta">
        <.line label="Domain">
          <.domain_tag :if={@domain} domain={@domain} class="w-fit" />
          <span :if={@domain == nil} class="text-graphite">Not picked yet</span>
        </.line>
        <.line :if={@fields["kind"] not in [nil, "unit"]} label="Kind">
          {String.capitalize(@fields["kind"])}
        </.line>
        <.line label="Folder">
          <%= if @source do %>
            <.path path={@source.shown} class="text-caption text-ink" />
            <span class="flex min-w-0 flex-wrap items-center gap-1">
              <.instance_tag name={@source.machine} variant={:pill} />
              <.chip :if={@source.git?}>Git</.chip>
              <.chip :if={@source.bw?} mono>bw</.chip>
              <.chip :if={@source.spec?} mono>.spec</.chip>
            </span>
          <% else %>
            <span class="text-graphite">
              {if @wizard.mode == "none", do: "No folder", else: "Not picked yet"}
            </span>
          <% end %>
        </.line>
        <.line label="PM">
          <%= cond do %>
            <% @wizard.pm == "none" -> %>
              <span class="text-graphite">No PM for now</span>
            <% @wizard.pm == "agent" and @agent == nil -> %>
              <span class="text-graphite">Not picked yet</span>
            <% @wizard.pm == "agent" -> %>
              <span class="flex min-w-0 items-center gap-2 font-semibold text-ink">
                <.agent_mark mark={Icon.mark_for(@agent)} size={20} />
                <span class="min-w-0 wrap-anywhere">{@agent.name}</span>
              </span>
              <span class="flex"><.instance_tag name={@host} variant={:pill} /></span>
            <% true -> %>
              <span class="flex min-w-0 items-center gap-2 font-semibold text-ink">
                <.agent_mark mark={:template} size={20} />
                <span class="min-w-0 wrap-anywhere">
                  {if @led, do: @led.lead.name, else: Wizard.pm_name(@wizard)}
                </span>
              </span>
              <span class="flex">
                <.instance_tag name={if(@led, do: @led.machine, else: @host)} variant={:pill} />
              </span>
          <% end %>
        </.line>
        <.line label="Also on">
          <span :if={@also == []} class="text-graphite">No other machine</span>
          <span
            :for={machine <- @also}
            data-also={machine}
            class="flex min-w-0 items-center justify-between gap-2"
          >
            <.instance_tag name={machine} variant={:pill} />
            <.also place={@places.found[machine]} />
          </span>
        </.line>
      </dl>
    </aside>
    """
  end

  attr :place, :map, default: nil

  defp also(%{place: %{kind: kind}} = assigns) when kind in [:ready, :there, :folder] do
    ~H"""
    <span class="flex shrink-0 items-center gap-1 font-semibold text-live-ink">
      <.icon name="hero-check-micro" class="size-3.5" /> Ready
    </span>
    """
  end

  defp also(assigns) do
    ~H"""
    <span class="shrink-0 text-graphite">
      {if match?(%{kind: :clone}, @place), do: "Clones the repo", else: "No folder"}
    </span>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp line(assigns) do
    ~H"""
    <div class="flex border-t border-line py-2.5">
      <dt class="w-15 shrink-0 text-graphite">{@label}</dt>
      <dd class="grid min-w-0 flex-1 grid-cols-1 gap-1.5">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  ## Parts

  attr :id, :string, required: true
  slot :inner_block, required: true

  defp heading(assigns) do
    ~H"""
    <h2 id={@id} class="text-lead font-semibold tracking-snug text-ink">
      {render_slot(@inner_block)}
    </h2>
    """
  end

  # A card that is one choice, with its check at the top right.
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :checked, :boolean, required: true
  attr :class, :any, default: nil
  slot :inner_block, required: true

  defp tile(assigns) do
    ~H"""
    <label
      id={@id}
      class={[
        "relative grid cursor-pointer grid-cols-1 content-start gap-0.5 rounded-lg border border-edge px-3.5 py-3 transition-colors duration-(--o-dur-fast) hover:bg-hover",
        "has-checked:border-ink has-checked:bg-canvas has-checked:inset-ring has-checked:inset-ring-ink",
        "has-focus-visible:ring-2 has-focus-visible:ring-focus has-focus-visible:ring-offset-2 has-focus-visible:ring-offset-raised",
        @class
      ]}
    >
      <input type="radio" name={@name} value={@value} checked={@checked} class="peer sr-only" />
      <.tick class="absolute top-3 right-3 max-desk:top-2 max-desk:right-2" />
      {render_slot(@inner_block)}
    </label>
    """
  end

  # Stands after its radio, which lights it before the server answers.
  attr :class, :any, default: nil

  defp tick(assigns) do
    ~H"""
    <span
      aria-hidden="true"
      class={[
        "grid size-4.5 shrink-0 place-items-center rounded-round border border-edge text-canvas transition-colors duration-(--o-dur-fast)",
        "peer-checked:border-ink peer-checked:bg-ink peer-checked:*:visible",
        @class
      ]}
    >
      <.icon name="hero-check-micro" class="invisible size-3" />
    </span>
    """
  end

  defp picked_bar,
    do:
      "has-checked:before:absolute has-checked:before:inset-y-2 has-checked:before:left-0 " <>
        "has-checked:before:w-0.75 has-checked:before:rounded-full has-checked:before:bg-ink"

  attr :mono, :boolean, default: false
  slot :inner_block, required: true

  @doc "A small fact about a folder, such as Git or bw."
  def chip(assigns) do
    ~H"""
    <span class={[
      "inline-flex h-5 shrink-0 items-center gap-1 rounded-xs bg-well px-1.5 text-caption leading-flat text-ink-2",
      if(@mono, do: "font-mono font-medium", else: "font-semibold")
    ]}>
      {render_slot(@inner_block)}
    </span>
    """
  end

  attr :path, :string, required: true
  attr :class, :any, default: nil

  @doc "A path that gives way in the middle, so that the folder's own name stays."
  def path(assigns) do
    name = Path.basename(assigns.path)
    assigns = assign(assigns, name: name, way: String.replace_suffix(assigns.path, name, ""))

    ~H"""
    <span class={["flex min-w-0 font-mono", @class]} title={@path} phx-no-format><span class="truncate">{@way}</span><span class="max-w-2/3 shrink-0 truncate">{@name}</span></span>
    """
  end

  attr :id, :string, required: true
  attr :class, :any, default: nil
  slot :inner_block, required: true

  defp strip(assigns) do
    ~H"""
    <div
      id={@id}
      role="status"
      class={[
        "flex min-h-(--o-hit) shrink-0 flex-wrap items-center gap-x-3.5 gap-y-1 bg-well px-3.5 py-2 text-meta text-graphite",
        @class
      ]}
    >
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :ok, :boolean, required: true
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <span class={["inline-flex min-w-0 items-center gap-1", @ok && "text-ink-2"]}>
      <.icon
        name={if @ok, do: "hero-check-micro", else: "hero-minus-micro"}
        class={["size-3.5 shrink-0", @ok && "text-live-ink"]}
      />
      {render_slot(@inner_block)}
    </span>
    """
  end

  defp sentence([one]), do: one
  defp sentence(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)
end
