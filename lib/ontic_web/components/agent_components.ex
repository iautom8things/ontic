defmodule OnticWeb.AgentComponents do
  @moduledoc """
  The parts of the agent pages (ontic.agents), shared by /agents/new and
  /agents/:slug: agent rows, the tool switches, the skill and mcpd mount
  chips, the Runs on grid, the permission picker and the version list with
  its diffs and Restore.

  Components render what they are given and send events; the LiveView
  decides whether an event saves a version (an agent page) or edits the
  new agent's draft (/agents/new). Restore draws on the
  seed-only --o-safe-* tokens.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1]

  alias Ontic.Agents.Agent
  alias Ontic.Autonomy
  alias Ontic.Schedules.Cadence
  alias Ontic.Stamp
  alias OnticWeb.AgentLive.Grid
  alias OnticWeb.Glyphs

  # Categorized tool groups shown on every agent form, in order.
  # Any other grant a definition holds shows under "Other granted tools",
  # named from @held when Ontic knows it, else as written.
  @tool_groups [
    {"Memory and files",
     [
       {"ontology.*", "Ontology", "Search, read and assert facts, each with its sources."},
       {"sources.*", "Sources", "Read and refresh the project's sources."},
       {"thread.*", "Show files", "Show you files in the thread without typing them out."},
       {"shared.*", "Shared folder", "Write and list files in this project's shared folder."},
       {"conversations.read", "Past threads", "Read an earlier session's conversation."},
       {"archive.*", "Archive", "Read the frozen triage-chief archive."},
       {"candidates.*", "Candidates",
        "Read standing facts and propose candidates for the backfill."}
     ]},
    {"Work and coordination",
     [
       {"status.*", "Status", "What waits on you, who is working and what changed."},
       {"bw.*", "bw", "List, create and label tickets on the configured boards."},
       {"workers.*", "Workers", "Start and steer workers, one per bw ticket."},
       {"helpers.*", "Helpers", "Ask another agent or model for a check or a second opinion."},
       {"flows.*", "Flows", "Run multi-stage sequential, parallel and fan-out flows."},
       {"messages.*", "Messages", "Send messages to other agents and reply to them."},
       {"decisions.*", "Decisions", "Ask you to pick between choices and record the decision."},
       {"commitments.*", "Commitments", "Track follow-ups and promises across sessions."}
     ]},
    {"Timers and automation",
     [
       {"watches.*", "Timers", "Schedule reminders and follow-ups for this thread."},
       {"pr.*", "Pull requests", "Watch pull requests and wake when checks or reviews change."},
       {"routines.*", "Routines", "Propose routines, and read and start commands you approved."},
       {"outbox.*", "Outbox", "Draft messages that wait for your sign-off in mcpd."}
     ]},
    {"Workspace and diagnostics",
     [
       {"projects.*", "Projects", "Create and change projects."},
       {"agents.*", "Agents", "Create and change agents."},
       {"logs.*", "Logs", "Read Ontic's log files."},
       {"look.set_tokens", "Change the look",
        "Change Ontic's colors, fonts and spacing. The chief of staff has this on by default."}
     ]}
  ]

  @tools Enum.flat_map(@tool_groups, &elem(&1, 1))

  # Narrow read-only grants outside the main switches that seeded agents hold:
  # shown only on an agent that holds one.
  @held %{
    "archive.search" => {"Search the archive", "Find earlier conversations in the archive."},
    "ontology.search" => {"Search facts", "Find facts by word, without changing any."},
    "ontology.explain" =>
      {"Explain facts", "Show a fact's sources, what replaced it and any open conflict."},
    "shared.list" => {"List shared files", "List files in this project's shared folder."}
  }

  @autonomy_groups [
    {"Slack",
     [
       {"slack_reply", "Reply in Slack threads"},
       {"slack_post", "Post top-level Slack messages"},
       {"slack_react_mark", "Add reactions and mark read"}
     ]},
    {"Jira",
     [
       {"jira_comment", "Comment on Jira issues"},
       {"jira_transition", "Transition Jira issues"},
       {"jira_edit", "Create and edit Jira issues"}
     ]},
    {"Coordination",
     [
       {"cross_domain", "Cross domains without asking"},
       {"routines_auto", "Start routines and commands without asking"},
       {"outside_agents", "Run outside agent CLIs in guarded mode"}
     ]}
  ]

  @autonomy_labels Map.new(
                     Enum.flat_map(@autonomy_groups, &elem(&1, 1)) ++
                       [
                         {"slack_channels", "Slack channel IDs"},
                         {"jira_projects", "Jira project keys"}
                       ]
                   )

  # Explicitly list every blueprint icon class under lib/ontic_web/ so
  # Tailwind v4 (`source(none)`) always emits each Heroicon CSS rule.
  @blueprint_icons %{
    "project_pm" => "hero-clipboard-document-check",
    "slack_jira_monitor" => "hero-inbox-stack",
    "pr_watchdog" => "hero-code-bracket-square",
    "research_analyst" => "hero-magnifying-glass",
    "worker_template" => "hero-wrench"
  }

  @autonomy_boolean_keys Autonomy.boolean_keys()

  @doc """
  The tool switches of an agent's form, by group: each grant with its label and what it does.
  """
  @spec tool_groups() :: [{String.t(), [{String.t(), String.t(), String.t()}]}]
  def tool_groups, do: @tool_groups

  def known_tool?(grant), do: Map.has_key?(@held, grant) or List.keymember?(@tools, grant, 0)

  @doc "The labels of the grants that are on, for a page that switches none."
  @spec held_tools([String.t()], [String.t()]) :: [String.t()]
  def held_tools(tools, off) do
    known = for {grant, label, _about} <- @tools, tool_on?(grant, tools, off), do: label

    held =
      for grant <- tools, not List.keymember?(@tools, grant, 0) do
        with {label, _about} <- Map.get(@held, grant, grant), do: label
      end

    known ++ held
  end

  @doc "Plain human label for an autonomy setting key."
  @spec autonomy_label(String.t()) :: String.t()
  def autonomy_label(key), do: Map.get(@autonomy_labels, key, String.replace(key, "_", " "))

  @diff_shown 8

  @doc """
  Icon picks for the chat agents, by agent id: each agent's stored pick
  (`agents.icon_shape` and `agents.icon_hue`, written as the row is
  inserted by `Ontic.Agents.Agent.changeset/2`), read through
  `Ontic.Agents.Icon.picks/1`. Templates and system
  agents take no pick. The chief of staff hashes from "chief", the id the
  rail draws it from, so its icon is the same everywhere.
  """
  @spec picks([Agent.t()]) :: %{String.t() => Glyphs.pick()}
  defdelegate picks(agents), to: Ontic.Agents.Icon

  @doc "The id an agent's icon hashes from."
  @spec icon_id(String.t()) :: String.t()
  defdelegate icon_id(slug), to: Ontic.Agents.Icon

  @doc """
  The chief of staff's icon, the one the Look specimen draws: its stored pick (ontic.web.shell.req.pick_stored),
  or the pick it hashes to from "chief" when the row stores none or the
  seeds have not run yet.
  """
  @spec chief_pick() :: Glyphs.pick()
  def chief_pick, do: Ontic.Agents.Icon.chief_pick()

  @doc ~s(How a pick reads: "dome, navy".)
  @spec pick_words(Glyphs.pick()) :: String.t()
  def pick_words(%{shape: shape, hue: hue}) do
    name = Enum.at(Glyphs.shapes(), shape).name
    String.downcase(name) <> ", " <> String.downcase(Enum.at(Glyphs.hue_names(), hue))
  end

  @doc """
  A row on /agents, #agent-row-<slug>, linking to the agent page: the mark,
  the name, where it runs in one line (`<.runs_on>`) and a tag (the
  project, or the template's kind).
  """
  attr :agent, :map, required: true
  attr :version, :map, required: true
  attr :pick, :map, default: nil
  attr :tag, :string, required: true
  attr :archived, :boolean, default: false

  def agent_row(assigns) do
    ~H"""
    <div
      :if={@archived}
      class="flex items-center border-t border-line first:border-t-0"
    >
      <.link
        navigate={~p"/agents/#{@agent.slug}"}
        id={"agent-row-" <> @agent.slug}
        class="group flex min-h-(--o-row-lg) min-w-0 flex-1 items-center gap-3 px-4 py-2.5 transition-colors duration-(--o-dur-fast) hover:bg-hover"
      >
        <.agent_mark mark={Ontic.Agents.Icon.mark_for(@pick || @agent)} />
        <span class="flex min-w-0 flex-1 flex-col gap-0.5">
          <span class="flex flex-wrap items-center gap-2">
            <b class="truncate text-body-sm leading-meta font-semibold">{@agent.name}</b>
            <.lamp kind="quiet" variant={:text} class="shrink-0">Archived</.lamp>
          </span>
          <.runs_on
            {runs(@version)}
            id={"agent-runs-" <> @agent.slug}
            class="truncate text-meta text-graphite"
          />
        </span>
        <span class="shrink-0 rounded-xs bg-well px-2 py-0.5 text-caption font-semibold text-graphite max-desk:hidden">
          {@tag}
        </span>
      </.link>
      <.button
        id={"agent-restore-" <> @agent.slug}
        type="button"
        intent={:recovery}
        size="sm"
        phx-click="restore_agent"
        phx-value-id={@agent.id}
        class="mr-3 shrink-0"
      >
        Restore
      </.button>
    </div>
    <.link
      :if={not @archived}
      navigate={~p"/agents/#{@agent.slug}"}
      id={"agent-row-" <> @agent.slug}
      class="group flex min-h-(--o-row-lg) items-center gap-3 border-t border-line px-4 py-2.5 transition-colors duration-(--o-dur-fast) first:border-t-0 hover:bg-hover"
    >
      <.agent_mark mark={Ontic.Agents.Icon.mark_for(@pick || @agent)} />
      <span class="flex min-w-0 flex-1 flex-col gap-0.5">
        <b class="truncate text-body-sm leading-meta font-semibold">{@agent.name}</b>
        <.runs_on
          {runs(@version)}
          id={"agent-runs-" <> @agent.slug}
          class="truncate text-meta text-graphite"
        />
      </span>
      <span class="shrink-0 rounded-xs bg-well px-2 py-0.5 text-caption font-semibold text-graphite max-desk:hidden">
        {@tag}
      </span>
      <.icon
        name="hero-chevron-right-mini"
        class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5"
      />
    </.link>
    """
  end

  @doc "A card section with a title, an optional note under it and its body."
  attr :id, :string, default: nil
  attr :title, :string, required: true
  attr :class, :any, default: nil
  slot :inner_block, required: true
  slot :aside
  slot :note

  def card(assigns) do
    ~H"""
    <section
      id={@id}
      class={["rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline", @class]}
    >
      <div class="mb-3 flex min-h-(--o-control-sm) items-center justify-between gap-3 max-desk:flex-wrap">
        <h2 class="text-body font-semibold tracking-snug">{@title}</h2>
        {render_slot(@aside)}
      </div>
      {render_slot(@inner_block)}
      <p :if={@note != []} class="mt-4 flex gap-2 text-meta text-graphite">
        <.icon name="hero-shield-check-mini" class="mt-0.5 size-4 shrink-0 text-icon" />
        <span>{render_slot(@note)}</span>
      </p>
    </section>
    """
  end

  @doc "Whether the switch of `grant` is on: it is granted, or every agent has it and nobody switched it off."
  @spec tool_on?(String.t(), [String.t()], [String.t()]) :: boolean()
  def tool_on?(grant, tools, off),
    do: grant in tools or Ontic.Tools.starts_of(grant) -- off != []

  @doc "The grants and the switched off tools after a tap on the switch of `grant`."
  @spec flip(String.t(), [String.t()], [String.t()]) ::
          %{tools: [String.t()], tools_off: [String.t()]}
  def flip(grant, tools, off) do
    if tool_on?(grant, tools, off) do
      off = Enum.uniq(off ++ Ontic.Tools.starts([grant]))
      %{tools: List.delete(tools, grant), tools_off: off}
    else
      tools = tools ++ [grant]
      %{tools: tools, tools_off: off -- Ontic.Tools.starts(tools)}
    end
  end

  @doc """
  The tool switches: one per grant in the catalog, then one per other grant
  the definition holds, and the harness's built-in tools. Each switch sends
  toggle_tool (or toggle_builtin) with the grant. Only Claude can run with
  its own tools off (`Ontic.Runtime.Launch`), so on another harness the
  built-in switch stays on and disabled, and says why.
  """
  attr :tools, :list, required: true
  attr :tools_off, :list, default: []
  attr :builtin_tools, :boolean, required: true
  attr :harness, :atom, default: :claude

  attr :local_choices, :list, default: []
  attr :groups, :list, default: @tool_groups, doc: "those of a linked machine, else of this one"
  attr :target, :any, default: nil

  def tool_switches(assigns) do
    known =
      for({_title, rows} <- assigns.groups, {grant, _label, _about} <- rows, do: grant) ++
        Enum.map(assigns.local_choices, & &1.grant)

    extra =
      for grant <- assigns.tools, grant not in known do
        {label, about} = Map.get(@held, grant, {grant, nil})
        {grant, label, about}
      end

    locked? = assigns.harness != :claude and assigns.builtin_tools

    groups =
      assigns.groups ++
        if(extra != [], do: [{"Other granted tools", extra}], else: [])

    assigns = assign(assigns, groups: groups, builtin_locked?: locked?)

    ~H"""
    <div id="tool-switches" class="grid gap-5">
      <div :for={{group_title, rows} <- @groups}>
        <h3 class="mb-1 text-meta font-semibold text-graphite">{group_title}</h3>
        <ul class="divide-y divide-line">
          <li :for={{grant, label, about} <- rows} class="flex items-center gap-4 py-2">
            <span class="min-w-0 flex-1">
              <span class="block text-body-sm font-medium">{label}</span>
              <span :if={about} class="block text-meta text-graphite">{about}</span>
            </span>
            <.switch
              id={"tool-" <> tool_id(grant)}
              on={tool_on?(grant, @tools, @tools_off)}
              label={label}
              phx-click="toggle_tool"
              phx-target={@target}
              phx-value-grant={grant}
            />
          </li>
        </ul>
      </div>

      <div class="border-t border-line pt-3">
        <ul>
          <li class="flex items-center gap-4 py-1">
            <span class="min-w-0 flex-1">
              <span class="block text-body-sm font-medium">Built-in tools</span>
              <span class="block text-meta text-graphite">
                The harness's own tools, such as Bash, Read and Edit.
                <span :if={@builtin_locked?} id="tool-builtin-locked">
                  <.harness_name harness={@harness} /> cannot switch them off.
                </span>
              </span>
            </span>
            <.switch
              id="tool-builtin"
              on={@builtin_tools}
              label="Built-in tools"
              disabled={@builtin_locked?}
              phx-click="toggle_builtin"
              phx-target={@target}
            />
          </li>
        </ul>
      </div>
    </div>
    """
  end

  @doc """
  The approved reads of the owner's own MCP servers (`Ontic.Mcp.Mounts.choices/1`), each a
  switch that sends toggle_tool with its grant. A linked machine does not say how it reaches one.
  """
  attr :tools, :list, required: true
  attr :choices, :list, required: true
  attr :target, :any, default: nil

  def local_mounts(assigns) do
    assigns = assign(assigns, all?: "local.*" in assigns.tools)

    ~H"""
    <div id="local-mounts" class="mt-4 grid gap-2 border-t border-line pt-3">
      <h3 class="text-body-sm font-semibold">Local MCP servers</h3>
      <p class="text-meta text-graphite">
        <%= if @all? do %>
          All local reads are on. Remove local.* under Tools to choose individual reads.
        <% else %>
          Choose the reads this profile can use in new sessions.
        <% end %>
      </p>
      <div :for={item <- @choices} class="flex items-center justify-between gap-3">
        <div class="min-w-0 wrap-anywhere">
          <p class="text-body-sm font-medium">{item.server} · {item.tool}</p>
          <p :if={item[:transport]} class="text-meta text-graphite">
            {if item.transport == :http, do: "HTTP", else: "stdio"}
          </p>
        </div>
        <.switch
          id={("mount-" <> item.grant) |> String.replace(".", "-")}
          label={item.server <> " " <> item.tool}
          on={@all? or item.grant in @tools}
          disabled={@all?}
          phx-click="toggle_tool"
          phx-target={@target}
          phx-value-grant={item.grant}
        />
      </div>
    </div>
    """
  end

  @doc """
  The name and domain of a project that is made with a new agent, and whether the agent becomes
  its PM, under the pick of its project.
  """
  attr :id, :string, required: true
  attr :fields, :any, required: true, doc: "the names of its fields: name, domain, PM"
  attr :name, :string, required: true
  attr :domain, :atom, required: true
  attr :domains, :list, default: [:work, :personal]
  attr :lead?, :any, required: true, doc: "nil for one that is no chat agent"
  attr :error, :string, default: nil
  attr :class, :any, default: nil
  attr :stacked, :boolean, default: false, doc: "in a narrow sheet, also on the desk"
  slot :inner_block

  def new_project_fields(assigns) do
    ~H"""
    <fieldset id={@id} class={["rounded-lg border border-line px-4 pt-2 pb-2", @class]}>
      <legend class="px-1 text-meta font-semibold text-graphite">New project</legend>
      {render_slot(@inner_block)}
      <div class={["grid gap-x-3", !@stacked && "desk:grid-cols-3"]}>
        <div class={!@stacked && "desk:col-span-2"}>
          <.input
            id={@id <> "-name"}
            name={elem(@fields, 0)}
            label="Project name"
            value={@name}
            errors={List.wrap(@error)}
            autocomplete="off"
            phx-debounce="150"
          />
        </div>
        <div>
          <.picker
            id={@id <> "-domain"}
            name={elem(@fields, 1)}
            label="Domain"
            options={
              for d <- @domains, do: {OnticWeb.Components.Marks.domain_word(d), Atom.to_string(d)}
            }
            value={@domain}
          />
          <p id={@id <> "-domain-note"} class="-mt-1 mb-2 text-meta text-graphite">
            {domain_note(@domain)}
          </p>
        </div>
      </div>
      <.input
        :if={@lead? != nil}
        type="checkbox"
        id={@id <> "-lead"}
        name={elem(@fields, 2)}
        label="Make this agent the project's PM"
        checked={@lead?}
      />
    </fieldset>
    """
  end

  @doc "Which login an agent of a project in `domain` starts on."
  @spec domain_note(:work | :personal) :: String.t()
  def domain_note(domain),
    do: "Starts on a #{domain} profile by default. Any profile can run it."

  @doc """
  The role blueprints a new agent can start from. A pick sends pick_blueprint and prefills the
  draft's kind, instructions, tools, mounts and permission, and every field stays editable.
  """
  attr :selected, :string, default: nil
  attr :blueprints, :list, required: true, doc: "each with its key, label, summary and icon"
  attr :target, :any, default: nil
  attr :class, :any, default: "sm:grid-cols-2"

  def blueprint_grid(assigns) do
    ~H"""
    <div
      id="blueprint-grid"
      role="radiogroup"
      aria-label="Agent blueprint"
      class={["grid gap-2", @class]}
    >
      <button
        :for={bp <- @blueprints}
        id={"blueprint-" <> bp.key}
        type="button"
        role="radio"
        aria-checked={to_string(@selected == bp.key)}
        phx-click="pick_blueprint"
        phx-target={@target}
        phx-value-key={bp.key}
        class={[
          "flex cursor-pointer items-start gap-3 rounded-lg border px-3.5 py-3 text-left transition-colors duration-(--o-dur-fast)",
          if(@selected == bp.key,
            do: "border-ink bg-raised ring-1 ring-ink",
            else: "border-edge bg-raised hover:bg-hover"
          )
        ]}
      >
        <span class="grid size-8 shrink-0 place-items-center rounded-md bg-well" aria-hidden="true">
          <.icon name={blueprint_icon(bp)} class="size-4 text-ink" />
        </span>
        <span class="flex min-w-0 flex-1 flex-col gap-0.5">
          <b class="text-body-sm font-semibold text-ink">{bp.label}</b>
          <span class="text-meta text-graphite">{bp.summary}</span>
        </span>
      </button>
    </div>
    """
  end

  # One that only a newer Ontic on a linked machine has takes a plain mark.
  defp blueprint_icon(bp), do: Map.get(@blueprint_icons, bp.key, "hero-clipboard-document-check")

  @doc """
  Preferred host affinity picker persisted to `agent_versions.default_instance`.
  """
  attr :default_instance, :string, default: nil
  attr :hosts, :list, required: true

  def host_affinity_picker(assigns) do
    options =
      [{"Any host", ""}] ++
        Enum.map(assigns.hosts, fn
          {label, value} -> {label, value}
          name when is_binary(name) -> {name, name}
        end)

    assigns = assign(assigns, options: options, value: assigns.default_instance || "")

    ~H"""
    <form id="host-affinity-form" phx-change="pick_default_instance" class="mt-4">
      <.picker
        id="host-affinity-picker"
        name="default_instance"
        label="Host"
        options={@options}
        value={@value}
        label_class="w-16 shrink-0 text-meta font-semibold text-ink-2"
        class="flex items-center gap-3 *:last:flex-1 desk:*:last:max-w-72"
      />
    </form>
    """
  end

  @doc """
  Per-agent autonomy overrides card (`Inherit | Allow | Ask` per capability,
  plus optional Slack channel ID and Jira project key allowlists) persisted to
  `agent_versions.autonomy`.
  """
  attr :autonomy, :map, default: %{}
  attr :project, :map, default: nil
  attr :refusal, :any, default: nil
  attr :persisted, :boolean, default: true

  def autonomy_grants_card(assigns) do
    eff = Autonomy.effective(assigns.project, Autonomy.normalize(assigns.autonomy))

    assigns =
      assign(assigns,
        base: Autonomy.effective(assigns.project, nil),
        active_autonomy: Enum.count(@autonomy_boolean_keys, &(eff[&1] == true))
      )

    ~H"""
    <.card id="autonomy" title="Autonomy">
      <:aside>
        <div class="flex items-center gap-2">
          <%= if @active_autonomy > 0 do %>
            <.lamp id="agent-autonomy-active" kind="live" variant={:pill}>
              Autonomy active
            </.lamp>
            <.badge id="agent-autonomy-count" tone={:quiet}>{@active_autonomy}</.badge>
          <% else %>
            <.lamp id="agent-autonomy-quiet" kind="quiet" variant={:text}>Drafts only</.lamp>
          <% end %>
        </div>
      </:aside>

      <%= case @refusal do %>
        <% {"autonomy", {:stale, n}} -> %>
          <.refusal id="agent-refusal" class="mb-3">
            Your change did not save. This agent became v{n} while the page was open.
            <.button id="agent-reload" type="button" size="xs" phx-click="reload" class="ml-1">
              Reload
            </.button>
          </.refusal>
        <% {"autonomy", {:refused, text}} -> %>
          <.refusal id="autonomy-refusal" class="mb-3">{text}</.refusal>
        <% _other -> %>
      <% end %>

      <.autonomy_fields autonomy={@autonomy} base={@base} persisted={@persisted} />

      <:note>
        <%= if @persisted do %>
          Inherit follows the project setting. Changes take effect on running and new sessions.
        <% else %>
          Inherit follows the project setting. Allowlists save when you create the agent.
        <% end %>
      </:note>
    </.card>
    """
  end

  @doc """
  The autonomy switches of an agent, each Inherit, Allow or Ask, and its allowlists. `base` is what
  its project gives, for what it inherits. Their events change the map with `pick_autonomy/3`.
  """
  attr :autonomy, :map, required: true
  attr :base, :map, required: true

  attr :persisted, :boolean,
    default: false,
    doc: "whether the allowlists have a button of their own"

  attr :target, :any, default: nil

  def autonomy_fields(assigns) do
    overrides = Autonomy.normalize(assigns.autonomy)
    slack_override? = Map.has_key?(overrides, "slack_channels")
    jira_override? = Map.has_key?(overrides, "jira_projects")

    allowlist_form =
      to_form(
        %{
          "slack_channels" =>
            if(slack_override?, do: Enum.join(overrides["slack_channels"], ", "), else: ""),
          "jira_projects" =>
            if(jira_override?, do: Enum.join(overrides["jira_projects"], ", "), else: "")
        },
        as: :autonomy
      )

    assigns =
      assign(assigns,
        overrides: overrides,
        project_eff: assigns.base,
        groups: @autonomy_groups,
        slack_override?: slack_override?,
        jira_override?: jira_override?,
        allowlist_form: allowlist_form
      )

    ~H"""
    <div>
      <div class="grid gap-5">
        <div :for={{group_title, items} <- @groups}>
          <h3 class="mb-1.5 text-meta font-semibold text-graphite">{group_title}</h3>
          <ul class="divide-y divide-line">
            <li
              :for={{key, label} <- items}
              id={"autonomy-row-" <> key}
              class="flex flex-wrap items-center justify-between gap-3 py-2"
            >
              <span class="min-w-0 flex-1">
                <span class="block text-body-sm font-medium text-ink">{label}</span>
                <span
                  :if={not Map.has_key?(@overrides, key)}
                  class="block text-caption text-graphite"
                >
                  Inherits {if @project_eff[key], do: "Allow", else: "Ask"}
                </span>
              </span>
              <.segmented
                id={"agent-autonomy-" <> key}
                label={label}
                size="sm"
                name="mode"
                value={autonomy_mode(@overrides, key)}
                on_pick={JS.push("set_autonomy", [value: %{key: key}] ++ to(@target))}
                options={[
                  %{value: "inherit", label: "Inherit"},
                  %{value: "allow", label: "Allow"},
                  %{value: "ask", label: "Ask"}
                ]}
              />
            </li>
          </ul>
        </div>
      </div>

      <.form
        for={@allowlist_form}
        id="agent-autonomy-allowlists"
        phx-change={if(!@persisted, do: "save_autonomy_allowlists")}
        phx-submit="save_autonomy_allowlists"
        phx-target={@target}
        class="mt-4 grid gap-3 border-t border-line pt-4 sm:grid-cols-2"
      >
        <div>
          <.input
            id="agent-autonomy-slack-channels"
            field={@allowlist_form[:slack_channels]}
            label="Slack channel IDs"
            placeholder={allowlist_placeholder(@project_eff["slack_channels"], "any channel")}
            phx-debounce={if(!@persisted, do: "250")}
            autocomplete="off"
          />
          <.button
            :if={@slack_override?}
            id="agent-autonomy-reset-slack"
            type="button"
            intent={:tertiary}
            size="xs"
            phx-click="clear_autonomy_allowlist"
            phx-target={@target}
            phx-value-key="slack_channels"
          >
            Inherit project channels
          </.button>
        </div>
        <div>
          <.input
            id="agent-autonomy-jira-projects"
            field={@allowlist_form[:jira_projects]}
            label="Jira project keys"
            placeholder={allowlist_placeholder(@project_eff["jira_projects"], "any project")}
            phx-debounce={if(!@persisted, do: "250")}
            autocomplete="off"
          />
          <.button
            :if={@jira_override?}
            id="agent-autonomy-reset-jira"
            type="button"
            intent={:tertiary}
            size="xs"
            phx-click="clear_autonomy_allowlist"
            phx-target={@target}
            phx-value-key="jira_projects"
          >
            Inherit project keys
          </.button>
        </div>
        <div :if={@persisted} class="flex items-center justify-end sm:col-span-2">
          <.button
            id="agent-autonomy-save-allowlists"
            type="submit"
            intent={:secondary}
            size="sm"
            phx-disable-with="Saving"
          >
            Save allowlists
          </.button>
        </div>
      </.form>
    </div>
    """
  end

  defp to(nil), do: []
  defp to(target), do: [target: target]

  @doc "The autonomy of an agent after an event of `autonomy_fields/1`."
  @spec pick_autonomy(map() | nil, String.t(), map()) :: map()
  def pick_autonomy(autonomy, event, params) do
    current = Autonomy.normalize(autonomy)

    case {event, params} do
      {"set_autonomy", %{"key" => key, "mode" => mode}} when key in @autonomy_boolean_keys ->
        case mode do
          "allow" -> Map.put(current, key, true)
          "ask" -> Map.put(current, key, false)
          "inherit" -> Map.delete(current, key)
          _other -> current
        end

      {"save_autonomy_allowlists", %{"autonomy" => %{} = lists}} ->
        Enum.reduce(Autonomy.list_keys(), current, fn key, map ->
          case allowlist(lists[key]) do
            [] -> Map.delete(map, key)
            names -> Map.put(map, key, names)
          end
        end)

      {"clear_autonomy_allowlist", %{"key" => key}}
      when key in ["slack_channels", "jira_projects"] ->
        Map.delete(current, key)

      _other ->
        current
    end
  end

  defp allowlist(raw) when is_binary(raw),
    do: raw |> String.split(~r/[\s,]+/, trim: true) |> Enum.uniq()

  defp allowlist(_none), do: []

  defp autonomy_mode(overrides, key) do
    case Map.fetch(overrides, key) do
      {:ok, true} -> "allow"
      {:ok, false} -> "ask"
      :error -> "inherit"
    end
  end

  defp allowlist_placeholder([], fallback), do: "Inherits #{fallback}"
  defp allowlist_placeholder(list, _fallback), do: "Inherits #{Enum.join(list, ", ")}"

  @doc """
  Standing loops card on `/agents/:slug` listing active linked routines and
  watches for that agent, with an action to attach a new standing loop in a
  panel sheet.
  """
  attr :agent, :map, required: true
  attr :routines, :list, default: []
  attr :watches, :list, default: []

  def standing_loops_card(assigns) do
    total = length(assigns.routines) + length(assigns.watches)
    assigns = assign(assigns, total: total)

    ~H"""
    <.card id="standing-loops" title="Standing loops">
      <:aside>
        <div class="flex items-center gap-2">
          <.badge :if={@total > 0} tone={:quiet}>{@total}</.badge>
          <.button
            :if={@agent.kind == :chat}
            id="add-standing-loop"
            type="button"
            intent={:secondary}
            size="sm"
            phx-click="open_loop_sheet"
          >
            <.icon name="hero-plus-mini" class="size-4" /> Add standing loop
          </.button>
        </div>
      </:aside>

      <.empty_state :if={@total == 0} id="standing-loops-empty" icon="hero-arrow-path">
        <%= if @agent.kind == :chat do %>
          No standing routines or timers yet. Attach one to wake this agent on a schedule.
        <% else %>
          Standing routines attach to chat agents.
        <% end %>
      </.empty_state>

      <div :if={@total > 0} class="grid gap-4">
        <div :if={@routines != []}>
          <h3 class="mb-1 text-meta font-semibold text-graphite">Routines</h3>
          <ul id="agent-routines" class="divide-y divide-line">
            <li
              :for={routine <- @routines}
              id={"agent-routine-" <> routine.id}
              class="flex flex-wrap items-center justify-between gap-3 py-2.5"
            >
              <span class="min-w-0 flex-1">
                <span class="block text-body-sm font-semibold text-ink">{routine.name}</span>
                <span class="block text-meta text-graphite">
                  {Cadence.phrase(routine.cron)}
                  <span :if={routine.next_run_at}>
                    {" · Next " <> Stamp.stamp(routine.next_run_at)}
                  </span>
                </span>
              </span>
              <.lamp kind={if(routine.enabled, do: "live", else: "quiet")} variant={:text}>
                {if routine.enabled, do: "Active", else: "Paused"}
              </.lamp>
              <.switch
                id={"toggle-routine-" <> routine.id}
                on={routine.enabled}
                label={"Toggle " <> routine.name}
                phx-click="toggle_routine"
                phx-value-id={routine.id}
              />
            </li>
          </ul>
        </div>

        <div :if={@watches != []}>
          <h3 class="mb-1 text-meta font-semibold text-graphite">Timers</h3>
          <ul id="agent-watches" class="divide-y divide-line">
            <li
              :for={watch <- @watches}
              id={"agent-watch-" <> watch.id}
              class="flex flex-wrap items-center justify-between gap-3 py-2.5"
            >
              <span class="min-w-0 flex-1">
                <span class="block text-body-sm font-semibold text-ink">{watch.label}</span>
                <span class="block text-meta text-graphite">
                  {if watch.kind == :interval, do: "Repeating timer", else: "One-time timer"}
                  <span :if={watch.next_run_at}>
                    {" · Next " <> Stamp.stamp(watch.next_run_at)}
                  </span>
                </span>
              </span>
              <.lamp kind={if(watch.status == :active, do: "live", else: "quiet")} variant={:text}>
                {if watch.status == :active, do: "Active", else: "Paused"}
              </.lamp>
              <.button
                id={"stop-watch-" <> watch.id}
                type="button"
                intent={:tertiary}
                size="sm"
                phx-click="stop_watch"
                phx-value-id={watch.id}
              >
                Stop
              </.button>
            </li>
          </ul>
        </div>
      </div>
    </.card>
    """
  end

  @doc """
  Sheet for attaching a new standing routine to an agent from `/agents/:slug`.
  """
  attr :agent, :map, required: true
  attr :sheet, :map, required: true
  attr :suggested, :list, default: []

  def standing_loop_sheet(assigns) do
    ~H"""
    <.sheet
      id="standing-loop-sheet"
      width={:panel}
      desk={:drawer}
      close="close_loop_sheet"
      detents={[:large]}
      pad={false}
      role="dialog"
      aria-labelledby="standing-loop-title"
    >
      <header class="flex shrink-0 items-center justify-between gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5">
        <h2 id="standing-loop-title" class="text-lead font-semibold text-ink">
          Add standing loop
        </h2>
        <.icon_button
          id="standing-loop-close"
          icon="hero-x-mark-mini"
          label="Close"
          size="sm"
          phx-click="close_loop_sheet"
        />
      </header>

      <div class="min-h-0 flex-1 overflow-y-auto overscroll-contain px-4 pt-4 pb-6">
        <div :if={@suggested != []} id="standing-loop-presets" class="mb-4">
          <p class="mb-2 text-meta font-semibold text-graphite">Suggested for this blueprint</p>
          <div class="flex flex-wrap gap-2">
            <.button
              :for={{loop, idx} <- Enum.with_index(@suggested)}
              id={"loop-preset-" <> Integer.to_string(idx)}
              type="button"
              intent={:secondary}
              size="sm"
              phx-click="apply_loop_preset"
              phx-value-index={idx}
            >
              {loop.name}
            </.button>
          </div>
        </div>

        <.refusal :if={@sheet.error} id="standing-loop-error" class="mb-3">
          {@sheet.error}
        </.refusal>
        <.button
          :if={@sheet.secret?}
          id="standing-loop-save-anyway"
          type="button"
          size="sm"
          class="mb-3"
          phx-click="save_loop_anyway"
          phx-disable-with="Saving"
        >
          Save anyway
        </.button>

        <.form
          for={@sheet.form}
          id="standing-loop-form"
          phx-change="validate_loop"
          phx-submit="save_loop"
          class="grid gap-3"
        >
          <.input
            id="loop-name"
            field={@sheet.form[:name]}
            label="Name"
            placeholder="Weekday morning brief"
            autocomplete="off"
            required
          />

          <.picker
            id="loop-cadence"
            field={@sheet.form[:cadence]}
            label="Cadence"
            options={[
              {"Weekdays", "weekdays"},
              {"Daily", "daily"},
              {"Hourly", "hourly"},
              {"Weekly", "weekly"}
            ]}
            class={nil}
          />

          <.picker
            :if={@sheet.params["cadence"] == "weekly"}
            id="loop-weekday"
            field={@sheet.form[:weekday]}
            label="Day of week"
            options={[
              {"Monday", "1"},
              {"Tuesday", "2"},
              {"Wednesday", "3"},
              {"Thursday", "4"},
              {"Friday", "5"},
              {"Saturday", "6"},
              {"Sunday", "0"}
            ]}
            class={nil}
          />

          <.time_field
            :if={@sheet.params["cadence"] != "hourly"}
            id="loop-time"
            name="loop[time]"
            label="Time"
            value={@sheet.params["time"]}
          />

          <.picker
            id="loop-delivery"
            field={@sheet.form[:delivery]}
            label="Delivery"
            options={[
              {"In its own thread", "own_thread"},
              {"In the agent's main chat", "main_chat"}
            ]}
            class={nil}
          />

          <.input
            id="loop-prompt"
            field={@sheet.form[:prompt]}
            type="textarea"
            rows="4"
            label="Prompt"
            placeholder="What should this agent check and report?"
            required
          />
        </.form>
      </div>

      <footer class="flex shrink-0 items-center justify-end gap-2 border-t border-line bg-raised px-4 pt-3 pb-safe-sheet desk:rounded-b-xl desk:pb-3">
        <.button
          id="standing-loop-cancel"
          type="button"
          intent={:tertiary}
          phx-click="close_loop_sheet"
        >
          Cancel
        </.button>
        <.button
          id="standing-loop-submit"
          type="submit"
          form="standing-loop-form"
          intent={:primary}
          phx-disable-with="Saving"
          disabled={@sheet.saving?}
        >
          {if @sheet.saving?, do: "Saving", else: "Attach loop"}
        </.button>
      </footer>
    </.sheet>
    """
  end

  @doc "The DOM id part for a tool grant: ontology.* is ontology-all."
  @spec tool_id(String.t()) :: String.t()
  def tool_id(grant),
    do: grant |> String.replace(".*", "-all") |> String.replace(~r/[^a-z0-9-]+/, "-")

  @doc """
  Chips for a list field (skills or mcpd mounts), each with a remove
  button, and a picker that adds one: a field with a `<.combobox>` of what
  this machine offers (`options`, nil while the catalog is still looking),
  a button that opens the whole list, and Add. A pick adds at once; a name
  the list lacks adds with Enter or Add. Sends add_item and remove_item
  with the field. The box clears when the LiveView pushes chip-added for
  the field, after an add that landed, and the list takes new options from
  the catalog:<field> push. `notes` are quiet sentences under it.
  """
  attr :field, :string, required: true, values: ~w(skills mcpd_mounts)
  attr :items, :list, required: true
  attr :label, :string, required: true
  attr :placeholder, :string, required: true
  attr :empty, :string, required: true
  attr :options, :list, default: nil, doc: "combobox options, nil while loading"
  attr :list_label, :string, required: true, doc: "names the list"
  attr :none, :string, required: true, doc: "what the list says when nothing matches"
  attr :notes, :list, default: [], doc: "sentences, or notes `picker_note/1` draws"
  attr :rows, :list, default: [], doc: "the Runs on grid's rows, for profile domains"
  attr :target, :any, default: nil

  def chip_editor(assigns) do
    ~H"""
    <div id={"chips-" <> @field}>
      <p class="mb-2 text-meta font-semibold text-ink-2">{@label}</p>
      <div class="flex flex-wrap items-center gap-1.5">
        <span
          :for={item <- @items}
          id={chip_id(@field, item)}
          class="inline-flex h-7.5 items-center gap-1 rounded-sm bg-well pr-1 pl-2.5 font-mono text-caption text-ink"
        >
          {item}
          <.icon_button
            icon="hero-x-mark-micro"
            label={"Remove " <> item}
            size="xs"
            phx-click="remove_item"
            phx-target={@target}
            phx-value-field={@field}
            phx-value-item={item}
          />
        </span>
        <span :if={@items == []} class="text-meta text-graphite">{@empty}</span>
      </div>
      <form
        id={"add-" <> @field}
        phx-submit="add_item"
        phx-target={@target}
        phx-hook=".ChipInput"
        data-field={@field}
        class="relative mt-2.5 flex items-center gap-1.5 desk:max-w-96"
      >
        <input type="hidden" name="field" value={@field} />
        <.input
          bare
          size="sm"
          id={"add-" <> @field <> "-item"}
          name="item"
          value=""
          placeholder={@placeholder}
          autocomplete="off"
          aria-label={@placeholder}
          class="min-w-0 flex-1"
        />
        <.icon_button
          id={"show-" <> @field}
          icon="hero-chevron-up-down-mini"
          label={@list_label}
          size="sm"
          expanded={false}
          aria-controls={@field <> "-picker-list"}
          phx-click={JS.dispatch("combobox:open", to: "#" <> @field <> "-picker")}
        />
        <.button type="submit" intent={:tertiary} size="xs">
          <.icon name="hero-plus-micro" class="size-3.5" /> Add
        </.button>
        <.combobox
          id={@field <> "-picker"}
          label={@list_label}
          for={"#add-" <> @field <> "-item"}
          anchor={"#add-" <> @field}
          options={@options}
          event={"catalog:" <> @field}
          empty={@none}
          loading="Looking on this machine"
          class="pointer-events-none absolute inset-0"
        />
      </form>
      <ul :if={@notes != []} id={"notes-" <> @field} class="mt-2.5 grid gap-1">
        <li :for={note <- @notes} class="flex gap-1.5 text-meta text-graphite">
          <.icon name="hero-information-circle-mini" class="mt-0.5 size-4 shrink-0 text-icon" />
          <span><.picker_note note={note} rows={@rows} /></span>
        </li>
      </ul>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ChipInput">
      // A pick from the list adds the chip at once. The box clears once the
      // server says the chip landed, and keeps focus there for the next one.
      export default {
        mounted() {
          this.el.addEventListener("combobox:pick", () => this.el.requestSubmit())
          this.handleEvent("chip-added", ({field}) => {
            if (field !== this.el.dataset.field) return
            const input = this.el.querySelector("input[name=item]")
            input.value = ""
            input.focus()
          })
        }
      }
    </script>
    """
  end

  @doc """
  The Skills and mcpd mounts card's body: both pickers, with options and
  notes from `host` (an `Ontic.HostCatalog` snapshot) for an agent on
  `harness` and `profile`. The host of a linked machine has its name as `on`.
  """
  attr :skills, :list, required: true
  attr :mounts, :list, required: true
  attr :host, :map, required: true
  attr :harness, :atom, required: true
  attr :profile, :string, default: nil
  attr :rows, :list, default: [], doc: "the Runs on grid's rows, for profile domains"
  attr :target, :any, default: nil

  def skills_and_mounts(assigns) do
    ~H"""
    <div class="grid gap-5">
      <.chip_editor
        field="skills"
        items={@skills}
        label="Skills"
        placeholder="Add a skill"
        empty="No skills"
        list_label="Shared skills"
        none="No shared skill matches. Add keeps the name as you typed it."
        options={skill_options(@host)}
        notes={skill_notes(@skills, @host)}
        target={@target}
      />
      <.chip_editor
        field="mcpd_mounts"
        items={@mounts}
        label="mcpd mounts"
        placeholder="Add a mount"
        empty="No mounts"
        list_label={"mcpd mounts on " <> on(@host)}
        none="No mount matches. Add keeps the name as you typed it."
        options={mount_options(@host)}
        notes={mount_notes(@mounts, @host, @harness, @profile)}
        rows={@rows}
        target={@target}
      />
    </div>
    """
  end

  defp on(host), do: host[:on] || "this machine"

  @doc """
  The skills list's options from a catalog snapshot (`Ontic.HostCatalog`),
  or nil before its first answer. A skill whose folder link points at
  nothing reads "Missing", and one linked from a worktree reads "Worktree".
  """
  @spec skill_options(Ontic.HostCatalog.snapshot()) :: [map()] | nil
  def skill_options(%{checked_at: nil}), do: nil

  def skill_options(%{skills: skills} = host) do
    for skill <- skills do
      %{
        value: skill.name,
        label: skill.name,
        description: skill_line(skill, on(host)),
        tag: link_word(skill.link)
      }
    end
  end

  defp skill_line(%{link: :broken}, on), do: "Its folder is gone from #{on}."
  defp skill_line(%{description: description}, _on), do: description

  defp link_word(nil), do: nil
  defp link_word(:broken), do: "Missing"
  defp link_word(:worktree), do: "Worktree"

  @doc """
  The mcpd mounts list's options from a catalog snapshot, or nil before its
  first answer. A fenced mount names the profiles it serves.
  """
  @spec mount_options(Ontic.HostCatalog.snapshot()) :: [map()] | nil
  def mount_options(%{checked_at: nil}), do: nil

  def mount_options(%{mounts: mounts}) do
    for mount <- mounts do
      %{value: mount.name, label: mount.name, description: fence_line(mount.profiles)}
    end
  end

  defp fence_line(nil), do: nil
  defp fence_line([]), do: "Serves no profile."
  defp fence_line(profiles), do: "Only for " <> or_list(Enum.map(profiles, &fence_name/1)) <> "."

  @doc """
  Quiet notes under the skills: what a pin does, and the pinned skills this
  machine lacks or has only as a broken link.
  """
  @spec skill_notes([String.t()], Ontic.HostCatalog.snapshot()) :: [String.t()]
  def skill_notes(items, host) do
    pins =
      "Pinned skills come first in this agent's slash menu. Its sessions can use every skill installed for their harness either way."

    [pins | catalog_notes(host, fn -> skill_gaps(items, host) end)]
  end

  defp skill_gaps(items, host) do
    by_name = Map.new(host.skills, &{&1.name, &1})
    missing = for item <- items, not Map.has_key?(by_name, item), do: item
    broken = for item <- items, match?(%{link: :broken}, by_name[item]), do: item

    Enum.reject(
      [
        missing != [] &&
          "#{host[:on] || "This machine"} has no shared skill named #{or_list(missing)}.",
        broken != [] &&
          "The folder for #{and_list(broken)} is gone from #{on(host)}."
      ],
      &(&1 == false)
    )
  end

  @doc """
  Quiet notes under the mcpd mounts for an agent on `harness` and
  `profile`: mcpd switched off, mounts this machine lacks, mounts whose
  fence leaves the agent's profile out, and on Codex the command that wires
  a mount still on a local command to mcpd. A note that names a harness or
  a profile is a tuple `picker_note/1` draws with their marks.
  """
  @spec mount_notes([String.t()], Ontic.HostCatalog.snapshot(), atom(), String.t() | nil) ::
          [String.t() | tuple()]
  def mount_notes(items, host, harness, profile) do
    catalog_notes(host, fn ->
      by_name = Map.new(host.mounts, &{&1.name, &1})
      missing = for item <- items, not Map.has_key?(by_name, item), do: item

      off =
        host.mcpd_off? &&
          "mcpd is switched off on #{on(host)}, so no mount reaches an agent until it is back on."

      gone = missing != [] && "mcpd on #{on(host)} has no mount named #{or_list(missing)}."

      fenced =
        for item <- items,
            is_binary(profile),
            %{profiles: profiles} when is_list(profiles) <- [by_name[item]],
            "#{harness}-#{profile}" not in profiles do
          {:fence, item, Enum.map(profiles, &fence_entry/1), {harness, profile}}
        end

      codex = (harness == :codex and items != []) && {:codex, host.profileless?}
      Enum.reject([off, gone | fenced] ++ [codex], &(&1 in [false, nil]))
    end)
  end

  @doc """
  One picker note: a sentence as it is, or a note that names harnesses and
  profiles, each with its mark (`harness_name/1`, `profile_tag/1` tinted by
  its domain in `rows`).
  """
  attr :note, :any, required: true
  attr :rows, :list, default: []

  def picker_note(%{note: note} = assigns) when is_binary(note), do: ~H"{@note}"

  def picker_note(%{note: {:fence, item, who, {harness, profile}}} = assigns) do
    assigns =
      assign(assigns,
        item: item,
        who: Enum.with_index(who),
        last: length(who) - 1,
        harness: harness,
        profile: profile
      )

    ~H"""
    <span phx-no-format>mcpd serves {@item} only to <%= for {{h, p}, i} <- @who do %><.fence_who harness={h} profile={p} rows={@rows} />{list_sep(i, @last)}<% end %>, so this agent on <.harness_name harness={@harness} /> <.profile_tag profile={@profile} domain={domain_in(@rows, @harness, @profile)} /> will not get it.</span>
    """
  end

  def picker_note(%{note: {:codex, true}} = assigns) do
    ~H"""
    <span phx-no-format>On <.harness_name harness={:codex} /> a mount reaches the agent once it goes through mcpd. For one that still runs a local command, run mcp-cutover with its name.</span>
    """
  end

  def picker_note(%{note: {:codex, false}} = assigns) do
    ~H"""
    <span phx-no-format>On <.harness_name harness={:codex} /> a mount reaches the agent once it goes through mcpd. If one still runs a local command, run codex-profile sync.</span>
    """
  end

  attr :harness, :any, required: true, doc: "a harness, a word such as Ontic, or nil"
  attr :profile, :string, required: true
  attr :rows, :list, required: true

  defp fence_who(%{harness: harness} = assigns) when is_atom(harness) and harness != nil do
    ~H"""
    <span phx-no-format><.harness_name harness={@harness} /> <.profile_tag profile={@profile} domain={domain_in(@rows, @harness, @profile)} /></span>
    """
  end

  defp fence_who(%{harness: word} = assigns) when is_binary(word) do
    ~H"""
    <span phx-no-format>{@harness} <.profile_tag profile={@profile} /></span>
    """
  end

  defp fence_who(assigns), do: ~H"{@profile}"

  defp list_sep(i, last) when i == last, do: ""
  defp list_sep(i, last) when i == last - 1, do: " or "
  defp list_sep(_i, _last), do: ", "

  # A profile's domain from the grid's rows, nil when they lack it.
  defp domain_in(rows, harness, profile) do
    Enum.find_value(rows, fn row ->
      row.key == harness &&
        Enum.find_value(row.profiles, &(profile in &1.names && &1.domain_key))
    end)
  end

  # A fence entry <harness>-<profile> as {harness, profile}: claude-work
  # is {:claude, "work"}, ontic-work {"Ontic", "work"}.
  defp fence_entry(entry) do
    case String.split(entry, "-", parts: 2) do
      [harness, profile] -> {Grid.harness(harness) || String.capitalize(harness), profile}
      [_one] -> {nil, entry}
    end
  end

  # Notes that need the catalog wait for its first answer.
  defp catalog_notes(%{checked_at: nil}, _notes), do: []
  defp catalog_notes(_host, notes), do: notes.()

  # A fence names profiles as <harness>-<profile>: claude-work reads
  # "Claude work", and ontic-work "Ontic work".
  defp fence_name(entry) do
    case String.split(entry, "-", parts: 2) do
      [harness, profile] ->
        if Grid.harness(harness),
          do: Ontic.Domains.label_profile({harness, profile}),
          else: String.capitalize(harness) <> " " <> profile

      [_one] ->
        entry
    end
  end

  defp or_list([one]), do: one
  defp or_list(many), do: Enum.join(Enum.drop(many, -1), ", ") <> " or " <> List.last(many)

  defp and_list([one]), do: one
  defp and_list(many), do: Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)

  @doc """
  The DOM id of a chip: chip-<field>-<item>. An item that is not already a
  safe id part (letters, digits, dash, underscore) gets its runs of other
  characters as one dash and a short hash, so two such items never share an
  id: chip-mcpd_mounts-jira stays as it is.
  """
  @spec chip_id(String.t(), String.t()) :: String.t()
  def chip_id(field, item) do
    if item =~ ~r/\A[A-Za-z0-9_-]+\z/,
      do: "chip-#{field}-#{item}",
      else: "chip-#{field}-#{slug(item)}-#{hash(item)}"
  end

  defp slug(item), do: item |> String.replace(~r/[^A-Za-z0-9_-]+/, "-") |> String.trim("-")
  defp hash(item), do: item |> :erlang.phash2() |> Integer.to_string(36) |> String.downcase()

  @doc """
  The Runs on grid: the four harnesses, the model select and one radio per
  profile of the harness on show (`browse`). A harness that can start nowhere
  is disabled and reads "Not signed in", or "Not installed on this machine"
  when none of its profiles is here. A profile with no login stays listed,
  dashed and disabled, with the way out under it, and one this machine lacks
  reads "Not installed on this machine" in place of its domain. Sends browse,
  pick_model and pick_profile.
  """
  attr :rows, :list, required: true, doc: "OnticWeb.AgentLive.Grid.rows/2"
  attr :browse, :atom, required: true
  attr :harness, :atom, required: true, doc: "the harness the definition runs on"
  attr :profile, :string, default: nil
  attr :model, :string, required: true, doc: "the model the select shows"
  attr :name, :string, default: "this agent"

  attr :current_label, :string,
    default: "Runs here now",
    doc: "what the definition's harness reads"

  attr :saves, :boolean,
    default: true,
    doc: "whether a pick saves at once (an agent page) or edits a draft (/agents/new)"

  def runs_on_grid(assigns) do
    assigns = assign(assigns, shown: Grid.find(assigns.rows, assigns.browse))

    ~H"""
    <div
      id="harness-grid"
      role="radiogroup"
      aria-label="Harness"
      class="grid grid-cols-2 gap-2 desk:grid-cols-4"
    >
      <button
        :for={h <- @rows}
        id={"harness-#{h.key}"}
        type="button"
        role="radio"
        aria-checked={to_string(h.key == @browse)}
        disabled={not h.allowed?}
        phx-click="browse"
        phx-value-harness={h.key}
        class={[
          "relative flex min-h-(--o-row-lg) cursor-pointer flex-col items-start justify-center gap-0.5 rounded-lg border px-3.5 py-2.5 text-left",
          "transition-colors duration-(--o-dur-fast) disabled:cursor-default",
          cond do
            not h.allowed? -> "border-dashed border-line-strong bg-well"
            h.key == @browse -> "border-ink bg-raised ring-1 ring-ink"
            true -> "border-line-strong bg-raised hover:border-graphite"
          end
        ]}
      >
        <span class={["text-body-sm font-semibold", not h.allowed? && "text-graphite"]}>
          {h.name}
        </span>
        <span class="text-caption text-graphite">
          <%= cond do %>
            <% h.off? -> %>
              Off in Settings
            <% not h.installed? -> %>
              {Grid.absent()}
            <% not h.allowed? -> %>
              {Grid.signed_out()}
            <% h.key == @harness -> %>
              {@current_label}
            <% true -> %>
              {length(h.profiles)} {if length(h.profiles) == 1, do: "profile", else: "profiles"}
          <% end %>
        </span>
      </button>
    </div>

    <form id="model-form" phx-change="pick_model" class="mt-4">
      <.picker
        id="model-select"
        name="model"
        label="Model"
        options={Grid.models(@browse, @model)}
        value={@model}
        label_class="w-16 shrink-0 text-meta font-semibold text-ink-2"
        class="flex items-center gap-3 *:last:flex-1 desk:*:last:max-w-72"
      />
    </form>

    <p class="mt-4 mb-2 text-meta font-semibold text-ink-2">Profile</p>
    <p
      :if={@browse != @harness}
      id="browse-hint"
      class="mb-2 text-meta text-graphite"
    >
      <%= if @saves do %>
        Pick a profile to move {@name} to {@shown.name}. The move saves at once.
      <% else %>
        Pick a profile to run it on {@shown.name}.
      <% end %>
    </p>
    <div id="profile-picker" role="radiogroup" aria-label="Profile" class="grid gap-2">
      <div
        :for={p <- @shown.profiles}
        id={"profile-#{@browse}-#{p.name}"}
        class={[
          "rounded-lg border",
          cond do
            not p.allowed? -> "border-dashed border-line-strong bg-well"
            @browse == @harness and @profile in p.names -> "border-ink bg-raised ring-1 ring-ink"
            true -> "border-line-strong bg-raised"
          end
        ]}
      >
        <button
          id={"pick-#{@browse}-#{p.name}"}
          type="button"
          role="radio"
          aria-checked={to_string(@browse == @harness and @profile in p.names)}
          disabled={not p.allowed?}
          phx-click="pick_profile"
          phx-value-harness={@browse}
          phx-value-profile={p.name}
          class="flex w-full cursor-pointer items-center gap-3 rounded-lg px-3.5 py-2.5 text-left transition-colors duration-(--o-dur-fast) hover:enabled:bg-hover disabled:cursor-default"
        >
          <.radio_dot on={@browse == @harness and @profile in p.names} off={not p.allowed?} />
          <span class="flex min-w-0 flex-1 flex-col">
            <b class={[
              "text-body-sm font-semibold",
              not p.allowed? && "text-graphite",
              "wrap-anywhere"
            ]}>
              {p.account || p.name}
            </b>
            <span class="text-meta text-graphite">
              {if p.installed?, do: p.domain, else: Grid.absent()}
            </span>
          </span>
        </button>
        <div
          :if={p.reason && p.installed?}
          class="flex flex-wrap items-center gap-x-3 gap-y-2 border-t border-dashed border-line-strong px-3.5 py-2"
        >
          <p
            id={"reason-#{@browse}-#{p.name}"}
            class="flex min-w-0 flex-1 gap-1.5 text-meta text-ink-2"
          >
            <.icon name="hero-shield-exclamation-mini" class="mt-0.5 size-4 shrink-0 text-stuck-ink" />
            <span>{p.reason}</span>
          </p>
        </div>
      </div>
    </div>
    """
  end

  attr :on, :boolean, required: true
  attr :off, :boolean, default: false

  defp radio_dot(assigns) do
    ~H"""
    <span
      aria-hidden="true"
      class={[
        "grid size-4.5 shrink-0 place-items-center rounded-full border-2",
        cond do
          @on -> "border-ink"
          @off -> "border-dashed border-line-strong"
          true -> "border-line-strong"
        end
      ]}
    >
      <span :if={@on} class="size-2 rounded-full bg-ink"></span>
    </span>
    """
  end

  @doc """
  The permission picker: exactly two choices, Run free and Ask me
  (ontic.agents.permission_picker). Sends pick_permission.
  """
  attr :permission, :atom, required: true

  def permission_picker(assigns) do
    assigns =
      assign(assigns, :choices, [
        {:run_free, "Run free", "Tool requests run without asking."},
        {:ask, "Ask me",
         "Each tool request waits for your answer, in Ontic while you are here and in mcpd while you are away."}
      ])

    ~H"""
    <div
      id="permission-picker"
      role="radiogroup"
      aria-label="Permission"
      class="grid gap-2 desk:grid-cols-2"
    >
      <button
        :for={{value, label, about} <- @choices}
        id={"permission-#{value}"}
        type="button"
        role="radio"
        aria-checked={to_string(value == @permission)}
        phx-click="pick_permission"
        phx-value-permission={value}
        class={[
          "flex cursor-pointer items-start gap-3 rounded-lg border px-3.5 py-3 text-left transition-colors duration-(--o-dur-fast)",
          if(value == @permission,
            do: "border-ink bg-raised ring-1 ring-ink",
            else: "border-line-strong bg-raised hover:border-graphite"
          )
        ]}
      >
        <span class="mt-0.5"><.radio_dot on={value == @permission} /></span>
        <span class="flex flex-col gap-0.5">
          <b class="text-body-sm font-semibold">{label}</b>
          <span class="text-meta text-graphite">{about}</span>
        </span>
      </button>
    </div>
    """
  end

  @doc """
  The versions, newest first: each with its number, who made it and when,
  what changed, its diff (removed lines, then added) and Restore on every
  version but the current one.
  """
  attr :versions, :list, required: true, doc: "maps with n, who, at, what, diff and current?"

  def version_list(assigns) do
    ~H"""
    <ol id="versions">
      <.version_item :for={v <- @versions} v={v} />
    </ol>
    """
  end

  attr :v, :map, required: true

  defp version_item(assigns) do
    {shown, folded} = Enum.split(assigns.v.diff, @diff_shown)
    assigns = assign(assigns, shown: shown, folded: folded)

    ~H"""
    <li
      id={"version-#{@v.n}"}
      class="flex gap-3 border-t border-line py-3.5 first:border-t-0 first:pt-0.5"
    >
      <span class="w-9 shrink-0 text-body font-bold tabular-nums">v{@v.n}</span>
      <div class="min-w-0 flex-1">
        <p :if={@v.what} class="text-body-sm font-semibold">{@v.what}</p>
        <p class="mt-0.5 flex flex-wrap items-center gap-x-1.5 text-meta text-graphite">
          <span id={"version-#{@v.n}-who"}>{@v.who}</span>
          <span aria-hidden="true">·</span>
          <time id={"version-#{@v.n}-at"} datetime={DateTime.to_iso8601(@v.at)} class="tabular-nums">
            {Stamp.stamp(@v.at)}
          </time>
          <span
            :if={@v.current?}
            id="version-current"
            class="ml-1 rounded-xs bg-well px-1.5 text-caption font-semibold text-ink-2"
          >
            Current
          </span>
        </p>
        <ul
          :if={@v.diff != []}
          id={"version-#{@v.n}-diff"}
          class="mt-2 grid gap-0.5 overflow-x-auto rounded-sm bg-well px-3 py-2 font-mono text-caption leading-caption"
        >
          <.diff_line :for={line <- @shown} line={line} />
          <li :if={@folded != []}>
            <details class="group/more">
              <summary class="cursor-pointer list-none font-sans font-semibold text-graphite hover:text-ink [&::-webkit-details-marker]:hidden">
                <span class="group-open/more:hidden">Show {length(@folded)} more lines</span>
                <span class="hidden group-open/more:inline">Fewer lines</span>
              </summary>
              <ul class="mt-0.5 grid gap-0.5">
                <.diff_line :for={line <- @folded} line={line} />
              </ul>
            </details>
          </li>
        </ul>
        <.button
          :if={not @v.current?}
          id={"restore-#{@v.n}"}
          intent={:recovery}
          size="xs"
          class="mt-2.5"
          phx-click="restore"
          phx-value-n={@v.n}
        >
          <.icon name="hero-arrow-uturn-left-micro" class="size-3.5" /> Restore v{@v.n}
        </.button>
      </div>
    </li>
    """
  end

  attr :line, :any, required: true

  defp diff_line(%{line: {kind, text}} = assigns) do
    assigns = assign(assigns, kind: kind, text: text)

    ~H"""
    <li
      data-diff={@kind}
      class={[
        "flex gap-2 whitespace-pre-wrap",
        if(@kind == :removed, do: "text-stuck-ink", else: "text-live-ink")
      ]}
    >
      <span aria-hidden="true" class="shrink-0">{if @kind == :removed, do: "−", else: "+"}</span>
      <span class="sr-only">{if @kind == :removed, do: "Removed: ", else: "Added: "}</span>
      <span class="min-w-0">{@text}</span>
    </li>
    """
  end
end
