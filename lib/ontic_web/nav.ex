defmodule OnticWeb.Nav do
  @moduledoc """
  The one registry of places (ontic.web.shell.req.nav_registry). The rail,
  the phone tab bar and the More sheet render from `places/0` and from no
  other list; stage P's palette and chords will read it too.

  The rule: every live route has a place or a parent with a via link.
  A place is a route the nav reaches directly. A parent entry covers a child
  route the nav does not list, such as /agents/new, by naming the parent
  place and the DOM id of the link on the parent's page that reaches it.
  test/ontic_web/nav_test.exs walks the router, fails on a live route in
  `live_session :ontic` with neither, and mounts each parent to find its via
  link (ontic.web.shell.req.route_coverage). /login lives outside the shell.

  Each place is a map:

    * `key` - the atom `active/3` returns while the place is open
    * `label`, `icon` (a hero icon name) and `path`
    * `count` - nil, the name of the shell assign the rail shows beside
      the label, such as `:look_version`, or a 0-arity function that
      returns the text when the rail renders (Workers' "2 running")
    * `children` - rows the rail lists under the place, each with a key, a
      label, a path and optionally a `tag` and an `icon` (an agent pick), or
      a 0-arity function that returns them when the rail renders (Projects
      lists its projects); read them with `children/1`
    * `add` (optional) - the row the rail lists after the children, with a
      label, a path and the DOM id of its rail link, such as New project at
      #nav-new-project. The id stays clear of the children's
      nav-<place>-<key> ids, so no project slug can take it
    * `phone` - `:tab` for the tab bar, `:more` for the More sheet,
      `:hidden` for neither. The pages Settings gathers (`settings/0`) are
      hidden: /settings links to each
    * `chord` - the key after `g` that stage P's chords bind
    * `via` - the DOM id of the place's rail link, or nil for a place the
      rail skips: the phone lists it, and Cmd K finds it on the desk. The dock holds nine places (`dock/0`).
      Sessions, Instances, Usage, Look and Domains link from /settings
      (#settings-nav-<key>), which the rail's Settings popover opens
    * `remember` (optional) - a path prefix: the phone tab links to the last
      child page under it that was opened (Projects keeps the last project)

  Stages register their own places: A3b registers Home and Look, B3a
  registers Projects, B3b registers Agents, C4a registers Threads and Home's
  thread rows, C4b registers Sessions, F registers Workers.
  """

  import Ecto.Query
  import Ontic.Repo.Dialect, only: [query_error: 0]

  alias Ontic.Agents
  alias Ontic.Agents.Agent
  alias Ontic.CommandRoutines
  alias Ontic.Holds.Hold
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  alias OnticWeb.{
    AgentLive,
    ArchiveLive,
    ArtifactsLive,
    CommandRoutineLive,
    DevicesLive,
    DomainsLive,
    InstancesLive,
    LinkedSettingsLive,
    LookLive,
    MemoryLive,
    NewProjectLive,
    ServicesLive,
    SettingsLive,
    ProjectLive,
    SafetyLive,
    SessionComponents,
    SessionLive,
    SetupPageLive,
    ShortcutsLive,
    UpdatesLive,
    UsageLive
  }

  alias OnticWeb.{
    LinkedAgentLive,
    PrsLive,
    SchedulesLive,
    SessionsLive,
    StudioLive,
    SweepLive,
    TerminalsLive,
    WatchesLive
  }

  alias OnticWeb.{ThreadLive, ThreadsLive, TicketsLive, WorkersLive}
  alias OnticWeb.Live.Shell

  # Where the threads chord goes before any PM thread has a visit.
  @no_pm_thread "/threads"

  # What the place Schedules becomes once a service can be connected (Ontic.Events.shown?/0).
  # The one place that names it.
  @watches %{label: "Watches", icon: "hero-eye", path: "/watches"}

  @places [
    %{
      key: :home,
      label: "Home",
      icon: "hero-home",
      path: "/",
      count: nil,
      children: &__MODULE__.thread_children/0,
      phone: :hidden,
      chord: "h",
      via: "nav-home"
    },
    %{
      key: :threads,
      label: "Threads",
      icon: "hero-chat-bubble-left-right",
      path: "/threads",
      count: nil,
      children: [],
      phone: :tab,
      chord: "t",
      via: nil
    },
    %{
      key: :projects,
      label: "Projects",
      icon: "hero-folder",
      path: "/projects",
      count: nil,
      children: &__MODULE__.project_children/0,
      add: %{label: "New project", path: "/projects/new", via: "nav-new-project"},
      phone: :tab,
      chord: "p",
      via: "nav-projects",
      remember: "/projects/"
    },
    %{
      key: :workers,
      label: "Workers",
      icon: "hero-wrench",
      path: "/workers",
      count: &__MODULE__.workers_count/0,
      children: [],
      phone: :tab,
      chord: "w",
      via: "nav-workers"
    },
    %{
      key: :prs,
      label: "Pull requests",
      icon: "hero-code-bracket-square",
      path: "/prs",
      count: nil,
      children: [],
      phone: :more,
      chord: "r",
      via: "nav-prs"
    },
    %{
      key: :artifacts,
      label: "Artifacts",
      icon: "hero-window",
      path: "/artifacts",
      count: nil,
      children: [],
      phone: :more,
      chord: "f",
      via: "nav-artifacts"
    },
    %{
      key: :schedules,
      label: "Schedules",
      icon: "hero-calendar-days",
      path: "/schedules",
      count: nil,
      children: [],
      phone: :more,
      chord: "c",
      via: "nav-schedules",
      tabs: ["/watches", "/schedules"]
    },
    %{
      key: :tickets,
      label: "Tickets",
      icon: "hero-ticket",
      path: "/tickets",
      count: nil,
      children: [],
      phone: :more,
      chord: "b",
      via: "nav-tickets"
    },
    %{
      key: :agents,
      label: "Agents",
      icon: "hero-cpu-chip",
      path: "/agents",
      count: nil,
      children: [],
      phone: :more,
      chord: "a",
      via: "nav-agents"
    },
    %{
      key: :evals,
      label: "Evals",
      icon: "hero-beaker",
      path: "/evals",
      count: nil,
      children: [],
      phone: :more,
      chord: nil,
      via: "nav-evals"
    },
    %{
      key: :memory,
      label: "Memory",
      icon: "hero-book-open",
      path: "/memory",
      count: nil,
      children: [],
      phone: :more,
      chord: "m",
      via: "nav-memory"
    },
    %{
      key: :terminals,
      label: "Terminals",
      icon: "hero-command-line",
      path: "/terminals",
      count: nil,
      children: [],
      phone: :more,
      chord: nil,
      via: nil
    },
    %{
      key: :sessions,
      label: "Sessions",
      icon: "hero-queue-list",
      path: "/sessions",
      count: nil,
      children: [],
      phone: :hidden,
      chord: "s",
      via: "settings-nav-sessions"
    },
    %{
      key: :instances,
      label: "Instances",
      icon: "hero-computer-desktop",
      path: "/instances",
      count: nil,
      children: [],
      phone: :hidden,
      chord: "i",
      via: "settings-nav-instances"
    },
    %{
      key: :usage,
      label: "Usage",
      icon: "hero-chart-bar",
      path: "/usage",
      count: nil,
      children: [],
      phone: :hidden,
      chord: "u",
      via: "settings-nav-usage"
    },
    %{
      key: :look,
      label: "Look",
      icon: "hero-swatch",
      path: "/look",
      count: nil,
      children: [],
      phone: :hidden,
      chord: "l",
      via: "settings-nav-look"
    },
    %{
      key: :domains,
      label: "Domains",
      icon: "hero-squares-2x2",
      path: "/domains",
      count: nil,
      children: [],
      phone: :hidden,
      chord: nil,
      via: "settings-nav-domains"
    },
    %{
      key: :updates,
      label: "Updates",
      icon: "hero-arrow-down-tray",
      path: "/updates",
      count: nil,
      children: [],
      phone: :hidden,
      chord: nil,
      via: "settings-nav-updates"
    },
    %{
      key: :settings,
      label: "Settings",
      icon: "hero-cog-6-tooth",
      path: "/settings",
      count: nil,
      children: [],
      phone: :more,
      chord: nil,
      via: "rail-settings-all"
    }
  ]

  # The dock's places, in the tab bar's order, then the More sheet's.
  @dock [:projects, :workers, :prs, :artifacts, :schedules, :tickets, :agents, :evals, :memory]

  # The pages /settings gathers, in its side nav's order. `place` is the
  # place that lights while the page is open; `tab` is an /instances tab.
  @settings [
    %{
      key: :preferences,
      place: :settings,
      label: "Preferences",
      path: "/settings",
      icon: "hero-adjustments-horizontal",
      icon_mini: "hero-adjustments-horizontal-mini"
    },
    %{
      key: :safety,
      place: :settings,
      tab: "safety",
      label: "Safety",
      path: "/settings/safety",
      icon: "hero-shield-check",
      icon_mini: "hero-shield-check-mini"
    },
    %{
      key: :shortcuts,
      place: :settings,
      tab: "shortcuts",
      label: "Keyboard shortcuts",
      path: "/settings/shortcuts",
      icon: "hero-command-line",
      icon_mini: "hero-command-line-mini"
    },
    %{
      key: :devices,
      place: :settings,
      tab: "devices",
      label: "Devices",
      path: "/settings/devices",
      icon: "hero-device-phone-mobile",
      icon_mini: "hero-device-phone-mobile-mini"
    },
    %{
      key: :services,
      place: :settings,
      tab: "services",
      label: "Services",
      path: "/settings/services",
      icon: "hero-signal",
      icon_mini: "hero-signal-mini"
    },
    %{
      key: :profiles,
      place: :instances,
      tab: "profiles",
      label: "Profiles and models",
      path: "/instances?tab=profiles",
      icon: "hero-user-circle",
      icon_mini: "hero-user-circle-mini"
    },
    %{
      key: :mcp,
      place: :instances,
      tab: "mcp",
      label: "Harnesses and MCP",
      path: "/instances?tab=mcp",
      icon: "hero-server-stack",
      icon_mini: "hero-server-stack-mini"
    },
    %{
      key: :skills,
      place: :instances,
      tab: "skills",
      label: "Skills",
      path: "/instances?tab=skills",
      icon: "hero-puzzle-piece",
      icon_mini: "hero-puzzle-piece-mini"
    },
    %{
      key: :domains,
      place: :domains,
      label: "Domains and spaces",
      path: "/domains",
      icon: "hero-squares-2x2",
      icon_mini: "hero-squares-2x2-mini"
    },
    %{
      key: :look,
      place: :look,
      label: "Look and themes",
      path: "/look",
      icon: "hero-swatch",
      icon_mini: "hero-swatch-mini"
    },
    %{
      key: :instances,
      place: :instances,
      label: "Instances",
      path: "/instances",
      icon: "hero-computer-desktop",
      icon_mini: "hero-computer-desktop-mini"
    },
    %{
      key: :usage,
      place: :usage,
      label: "Usage",
      path: "/usage",
      icon: "hero-chart-bar",
      icon_mini: "hero-chart-bar-mini"
    },
    %{
      key: :sessions,
      place: :sessions,
      label: "Sessions",
      path: "/sessions",
      icon: "hero-queue-list",
      icon_mini: "hero-queue-list-mini"
    },
    %{
      key: :updates,
      place: :updates,
      label: "Updates",
      path: "/updates",
      icon: "hero-arrow-down-tray",
      icon_mini: "hero-arrow-down-tray-mini"
    }
  ]

  # Child path => the parent place and the DOM id of the link that reaches
  # it, on the place's page or on the page `from` names. The nav test finds
  # the seeded triage project's links and the seeded Triage PM's row on /agents.
  # A via with a :param, such as session-row-:id, names a link per record:
  # any element whose id starts with the part before the param.
  @parents %{
    "/agents/new" => %{place: :agents, via: "new-agent"},
    "/agents/:slug" => %{place: :agents, via: "agent-row-triage-pm"},
    # Trying an agent's text starts on the agent's page.
    "/evals/new" => %{place: :evals, from: "/agents/triage-pm", via: "try-change"},
    "/evals/sweeps/:agent" => %{place: :evals, from: "/agents/triage-pm", via: "sweep-link"},
    "/evals/:id" => %{place: :evals, via: "experiment-:id"},
    "/evals/:id/:task/:n" => %{place: :evals, from: "/evals/:id", via: "matrix-first-:n"},
    "/chat/:slug" => %{place: :home, via: "thread-row-triage-pm"},
    "/projects/new" => %{place: :projects, via: "new-project"},
    "/projects/:slug" => %{place: :projects, via: "project-row-triage"},
    "/projects/:slug/edit" => %{place: :projects, from: "/projects/triage", via: "edit-project"},
    "/projects/:slug/archive" => %{
      place: :projects,
      from: "/projects/triage?tab=handover",
      via: "open-archive"
    },
    "/sessions/:id" => %{place: :sessions, via: "session-row-:id"},
    # Read-only pages of the owner's other machines (ontic.web.shell.req.federated_views):
    # a peer's project from the rail and /projects, a peer's session from its
    # worker's card on /workers. The nav test seeds a peer's snapshot.
    "/instances/:instance/agents/:slug" => %{place: :agents, via: "linked-agent-:key"},
    "/instances/:instance/projects/:slug" => %{place: :projects, via: "peer-project-:key"},
    "/instances/:instance/projects/:slug/archive" => %{
      place: :projects,
      from: "/instances/:instance/projects/:slug",
      via: "source-open-:source_id"
    },
    # A peer's live thread (ontic.web.threads.req.remote_thread), from its
    # agent's row on /threads and in the rail.
    "/instances/:instance/chat/:slug" => %{place: :threads, via: "peer-thread-:key"},
    "/instances/:instance/sessions/:id" => %{
      place: :sessions,
      from: "/workers",
      via: "peer-session-row-:key"
    },
    # The settings of another machine (ontic.web.shell.req.linked_settings).
    "/instances/:instance/settings" => %{place: :settings, via: "settings-machine-:instance"},
    # The same pick, where that machine hands its own page over (ontic.web.shell.req.setup_page_frame).
    "/instances/:instance/setup/*page" => %{place: :settings, via: "settings-machine-:instance"},
    # The experiments of another machine, to read (ontic.studio.linked).
    "/instances/:instance/evals" => %{
      place: :evals,
      from: "/evals",
      via: "studio-machine-:instance"
    },
    # Trying the text of an agent there starts on its page (ontic.studio.linked_change).
    "/instances/:instance/evals/new" => %{
      place: :evals,
      from: "/instances/:instance/agents/:slug",
      via: "linked-agent-try"
    },
    "/instances/:instance/evals/sweeps/:agent" => %{
      place: :evals,
      from: "/instances/:instance/agents/:slug",
      via: "linked-agent-sweep"
    },
    "/instances/:instance/evals/:id" => %{
      place: :evals,
      from: "/instances/:instance/evals",
      via: "experiment-:id"
    },
    "/instances/:instance/evals/:id/:task/:n" => %{
      place: :evals,
      from: "/instances/:instance/evals/:id",
      via: "matrix-first-:n"
    },
    "/settings/safety" => %{place: :settings, via: "settings-nav-safety"},
    "/settings/services" => %{place: :settings, via: "settings-nav-services"},
    "/settings/shortcuts" => %{place: :settings, via: "settings-nav-shortcuts"},
    "/settings/devices" => %{place: :settings, via: "settings-nav-devices"},
    "/schedules/commands/:id" => %{place: :schedules, via: "command-open-:id"},
    # A linked machine's command, from its row on /schedules.
    "/instances/:instance/schedules/commands/:id" => %{
      place: :schedules,
      via: "command-open-:key"
    },
    "/tickets/new" => %{place: :tickets, via: "new-ticket"},
    "/tickets/:board/:id" => %{place: :tickets, via: "ticket-show-:id"}
  }

  # Routes outside the live session that a page links to: /files opens from
  # a source's Open link in the fact panel (#source-open-<source id>).
  @linked %{
    "/instances/:instance/projects/:slug/files/:source_id" => %{
      place: :projects,
      from: "/instances/:instance/projects/:slug",
      via: "source-open-:source_id"
    },
    "/files/:source_id" => %{
      place: :projects,
      from: "/projects/:slug?fact=:ref",
      via: "source-open-:source_id"
    }
  }

  @type place :: %{
          optional(:add) => %{label: String.t(), path: String.t(), via: String.t()},
          optional(:tag) => String.t(),
          optional(:remember) => String.t(),
          optional(:tabs) => [String.t()],
          key: atom(),
          label: String.t(),
          icon: String.t() | nil,
          path: String.t(),
          count: atom() | (-> String.t() | nil) | nil,
          children: [child()] | (-> [child()]),
          phone: :tab | :more | :hidden,
          chord: String.t() | nil,
          via: String.t() | nil
        }

  @type child :: %{
          required(:key) => String.t(),
          required(:label) => String.t(),
          required(:path) => String.t(),
          optional(:tag) => String.t(),
          optional(:domain) => :work | :personal,
          optional(:space_id) => String.t() | nil
        }

  @doc "Every place, in rail order."
  @spec places() :: [place()]
  def places do
    if Ontic.Events.shown?(),
      do: Enum.map(@places, &if(&1.key == :schedules, do: Map.merge(&1, @watches), else: &1)),
      else: @places
  end

  @doc "The name of the page that holds Subscriptions and Schedules, also before the place has it."
  @spec watches() :: String.t()
  def watches, do: @watches.label

  @doc """
  The places the rail docks above Settings
  (ontic.web.shell.req.places_dock): the tab bar's Projects and Workers,
  then the More sheet's, in the order the phone shows them.
  """
  @spec dock() :: [place()]
  def dock, do: Enum.map(@dock, &place/1)

  @typedoc "A page of /settings: its entry in the side nav, and the place it lights."
  @type setting :: %{
          optional(:tab) => String.t(),
          key: atom(),
          place: atom(),
          label: String.t(),
          path: String.t(),
          icon: String.t(),
          icon_mini: String.t()
        }

  @doc """
  The pages Settings gathers, in the order its side nav lists them
  (ontic.web.shell.req.settings_page), Preferences first. A starter install reads no other
  service, so it has no Services.
  """
  @spec settings() :: [setting()]
  def settings do
    if Ontic.Runtime.Profiles.native?(),
      do: Enum.reject(@settings, &(&1.key == :services)),
      else: @settings
  end

  @doc """
  The settings page that is open on `active`, with the /instances `tab` when
  there is one, or nil.
  """
  @spec setting(atom() | tuple() | nil, String.t() | nil) :: setting() | nil
  def setting(active, tab \\ nil) do
    here = Enum.filter(@settings, &(&1.place == active))
    Enum.find(here, &(tab != nil and &1[:tab] == tab)) || Enum.find(here, &(&1[:tab] == nil))
  end

  @doc "The shortcuts drawn from the same places the palette lists."
  def chords, do: chords(chord_path(place(:threads)))

  @doc "Chords for the first paint, before the last PM thread is read."
  def static_chords, do: chords(@no_pm_thread)

  @doc "Chords with the given last PM thread."
  def chords(last_pm_path) do
    for place <- places(), place.chord do
      %{
        key: place.key,
        chord: place.chord,
        path: if(place.key == :threads, do: last_pm_path, else: place.path),
        label: if(place.key == :threads, do: "Last PM thread", else: place.label)
      }
    end
  end

  # The PM chat visited last, a project thread's or a PM's canonical chat,
  # read from sessions alone so the chords cost no thread read.
  defp chord_path(%{key: :threads}) do
    query =
      from s in Session,
        join: p in Project,
        on: p.id == s.project_id and p.lead_agent_id == s.agent_id,
        join: a in Agent,
        on: a.id == s.agent_id,
        where: s.kind == :chat,
        order_by: [desc_nulls_last: s.last_visit_at, desc: s.inserted_at],
        select: {a.slug, s.thread_id},
        limit: 1

    result =
      if Ontic.Repo.parallel_reads?() do
        {:ok, Ontic.Repo.one(query)}
      else
        Ontic.Repo.transaction(fn -> Ontic.Repo.one(query, mode: :savepoint) end)
      end

    case result do
      {:ok, {_slug, thread_id}} when is_binary(thread_id) -> "/chat/" <> thread_id
      {:ok, {slug, nil}} -> "/chat/" <> slug
      _ -> @no_pm_thread
    end
  rescue
    _error in [query_error(), DBConnection.ConnectionError] -> "/chat/triage-pm"
  end

  @doc "The place with `key`, or nil."
  @spec place(atom()) :: place() | nil
  def place(key), do: Enum.find(places(), &(&1.key == key))

  @doc """
  The parent entries of live routes, each with the child path, the parent
  place, the via id and, when the via link is not on the place's own page,
  `from`, the page it is on.
  """
  @spec parents() :: [%{path: String.t(), place: atom(), via: String.t()}]
  def parents, do: Enum.map(@parents, fn {path, entry} -> Map.put(entry, :path, path) end)

  @doc """
  The parent entry for a child route path, naming the place and the via id,
  or nil. Covers the live routes and the routes pages link to, such as
  /files/:source_id, and a thread's own path, such as /chat/bw-9k1, whose
  parent is Home.
  """
  @spec parent(String.t()) :: %{place: atom(), via: String.t()} | nil
  def parent("/chat/" <> slug) when slug != ":slug", do: parent("/chat/:slug")
  def parent(path), do: Map.get(@parents, path) || Map.get(@linked, path)

  @doc "A place's children: its list, or what its children function returns."
  @spec children(place()) :: [child()]
  def children(%{children: fun}) when is_function(fun, 0), do: fun.()
  def children(%{children: children}), do: children

  # The most projects the rail pins under Projects. They scroll in a pane of their own, so
  # this only bounds the page.
  @pinned_projects 100

  @doc """
  The Projects place's children: the projects pinned to the rail, at most
  #{@pinned_projects}, in the order they were made, with their domain, which
  the rail draws as a domain tag beside the project glyph (a project never
  wears an agent's mark). A repo project starts unpinned, so the rail stays
  short however many repos the owner tracks. A failed read lists none, so the
  rail never takes a page down.
  """
  @spec project_children() :: [child()]
  def project_children do
    query =
      from p in Project,
        where: p.rail_pinned,
        order_by: [asc: p.inserted_at],
        limit: @pinned_projects

    # Only wrap in a savepoint inside an enclosing transaction; outside one,
    # a bare read avoids two extra BEGIN/COMMIT round trips.
    result =
      if Ontic.Repo.parallel_reads?() do
        {:ok, Ontic.Repo.all(query)}
      else
        Ontic.Repo.transaction(fn -> Ontic.Repo.all(query) end)
      end

    case result do
      {:ok, projects} ->
        for p <- projects do
          %{
            key: p.slug,
            label: p.name,
            path: "/projects/" <> p.slug,
            tag: OnticWeb.ProjectComponents.domain_label(p.domain),
            domain: p.domain,
            space_id: p.space_id
          }
        end

      {:error, _reason} ->
        []
    end
  rescue
    _error -> []
  end

  @doc """
  The Workers place's count: "2 running" for running and starting workers, nil
  with none. A failed read shows none, so the rail never takes a page down.
  """
  @spec workers_count() :: String.t() | nil
  def workers_count do
    %{total: total} = Ontic.Repo.one(worker_count_query())
    worker_label(total)
  rescue
    _error -> nil
  end

  # Load the small profile map in the same round trip as the toolbar count.
  # The aggregate always yields one row, even on a new host without profiles.
  def toolbar_data do
    rows =
      Ontic.Repo.all(
        from c in subquery(worker_count_query()),
          left_join: p in Ontic.Domains.ProfileDomain,
          on: true,
          select: {c.total, p.harness, p.profile, p.domain, p.disabled}
      )

    [{total, _, _, _, _} | _] = rows
    profiles = for {_, h, p, d, _} <- rows, d, into: %{}, do: {{h, p}, d}
    settings = for {_, h, p, _, true} <- rows, into: %{}, do: {{h, p}, %{disabled: true}}
    {worker_label(total), %{profiles: profiles, settings: settings}}
  rescue
    _error -> {nil, nil}
  end

  defp worker_label(0), do: nil
  defp worker_label(n), do: "#{n} running"

  defp worker_count_query do
    # Only starting workers or started workers with a live running/starting
    # session can count as running. Starting from live worker sessions keeps
    # the query O(active workers) instead of scanning every historical worker.
    starting_workers = from(w in Worker, where: w.status == :starting, select: w.id)

    running_started =
      from s in Session,
        as: :session,
        join: w in Worker,
        on: w.ticket_ref == s.ticket_ref and w.status == :started,
        where:
          s.kind == :worker and s.status in [:running, :starting] and not is_nil(s.ticket_ref),
        where:
          not exists(
            from newer in Session,
              where:
                newer.kind == :worker and newer.ticket_ref == parent_as(:session).ticket_ref and
                  (newer.inserted_at > parent_as(:session).inserted_at or
                     (newer.inserted_at == parent_as(:session).inserted_at and
                        newer.id > parent_as(:session).id))
          ),
        where:
          not exists(
            from h in Hold,
              where:
                h.session_id == parent_as(:session).id and h.status == :pending and
                  h.kind in [:ask, :tool]
          ),
        select: w.id

    from w in Worker,
      join: active in subquery(union(starting_workers, ^running_started)),
      on: active.id == w.id,
      select: %{total: count(w.id)}
  end

  @doc """
  Home's children: the thread rows the rail lists under it,
  Needs you first, then Working and Quiet (`OnticWeb.Live.Shell.threads/0`),
  a project thread that is off left out. A failed
  read lists none, so the rail never takes a page down.
  """
  @spec thread_children() :: [child()]
  def thread_children do
    groups = Shell.threads()

    for {key, _label} <- Shell.groups(),
        row <- Map.get(groups, key, []),
        row[:thread_id] == nil or row.presence != :off,
        do: %{key: row.slug, label: row.label, path: row.path}
  rescue
    _error -> []
  end

  @doc """
  The place to light for a LiveView, its live_action and its params: a place
  key, `{:thread, slug}` in a thread, `{:thread, "peer:<instance>--<slug>"}`
  in another machine's, so it lights that machine's row and never this
  machine's thread of the same slug, or nil.
  """
  @spec active(module(), atom(), map()) :: atom() | tuple() | nil
  def active(ThreadLive, :home, _params), do: :home
  def active(ThreadLive, :show, %{"slug" => slug}), do: {:thread, slug}

  def active(ThreadLive, :remote_show, %{"instance" => instance, "slug" => slug}),
    do: {:thread, "peer:" <> Ontic.Fleet.Remote.key(instance, slug)}

  def active(ThreadsLive, _action, _params), do: :threads
  def active(LookLive, _action, _params), do: :look
  def active(UpdatesLive, _action, _params), do: :updates
  def active(SettingsLive, _action, _params), do: :settings
  def active(SafetyLive, _action, _params), do: :settings
  def active(ServicesLive, _action, _params), do: :settings
  def active(ShortcutsLive, _action, _params), do: :settings
  def active(DevicesLive, _action, _params), do: :settings
  def active(LinkedSettingsLive, _action, _params), do: :settings
  def active(SetupPageLive, _action, %{"page" => ["evals" | _rest]}), do: :evals

  def active(SetupPageLive, _action, %{"instance" => instance, "page" => ["projects", slug, _tab]}),
      do: active(ProjectLive, :remote, %{"instance" => instance, "slug" => slug})

  def active(SetupPageLive, _action, _params), do: :settings
  def active(DomainsLive, _action, _params), do: :domains
  def active(AgentLive, _action, _params), do: :agents
  def active(LinkedAgentLive, _action, _params), do: :agents
  def active(StudioLive, _action, _params), do: :evals
  def active(SweepLive, _action, _params), do: :evals
  def active(MemoryLive, _action, _params), do: :memory
  def active(SessionsLive, _action, _params), do: :sessions
  def active(SessionLive, _action, _params), do: :sessions
  def active(InstancesLive, _action, _params), do: :instances
  def active(UsageLive, _action, _params), do: :usage
  def active(TicketsLive, _action, _params), do: :tickets
  def active(WorkersLive, _action, _params), do: :workers
  def active(PrsLive, _action, _params), do: :prs
  def active(TerminalsLive, _action, _params), do: :terminals
  def active(ArtifactsLive, _action, _params), do: :artifacts
  def active(WatchesLive, _action, _params), do: :schedules
  def active(SchedulesLive, _action, _params), do: :schedules
  def active(CommandRoutineLive, _action, _params), do: :schedules

  def active(ProjectLive, :remote, %{"instance" => instance, "slug" => slug}),
    do: {:projects, "peer:" <> Ontic.Fleet.Remote.key(instance, slug)}

  def active(ProjectLive, action, %{"slug" => slug}) when action in [:show, :edit],
    do: {:projects, slug}

  def active(ProjectLive, _action, _params), do: :projects
  def active(NewProjectLive, _action, _params), do: :projects
  def active(ArchiveLive, _action, %{"slug" => slug}), do: {:projects, slug}
  def active(_view, _action, _params), do: nil

  @doc """
  The crumbs page_head renders, each with a label and a path. A thread has
  none; a place's own page has its label alone; a child page adds its own
  crumb, such as "Agents / Triage PM", "Agents / New agent",
  "Projects / Support triage / Edit" or "Sessions / The Claude session
  started 06:41".
  """
  @spec crumbs(module(), atom(), map()) :: [%{label: String.t(), path: String.t()}]
  def crumbs(AgentLive, :new, _params),
    do: [place_crumb(:agents), %{label: "New agent", path: "/agents/new"}]

  def crumbs(AgentLive, :show, %{"slug" => slug}) do
    label =
      case Agents.get(slug) do
        %{name: name} -> name
        nil -> slug
      end

    [place_crumb(:agents), %{label: label, path: "/agents/" <> slug}]
  end

  def crumbs(TicketsLive, :new, _params),
    do: [place_crumb(:tickets), %{label: "New ticket", path: "/tickets/new"}]

  def crumbs(TicketsLive, :show, %{"board" => slug, "id" => id}) do
    ticket =
      with board when not is_nil(board) <- TicketsLive.board_for_slug(slug) do
        Ontic.Bw.Store.get_summary(board.path, id)
      end

    label = (ticket && ticket["title"]) || "Ticket"
    [place_crumb(:tickets), %{label: label, path: "/tickets/#{slug}/#{id}"}]
  end

  def crumbs(SessionLive, :show, %{"id" => id}) do
    label =
      case SessionLive.get(id) do
        nil -> "Session not found"
        session -> SessionComponents.title(session)
      end

    [place_crumb(:sessions), %{label: label, path: "/sessions/" <> id}]
  end

  def crumbs(LinkedAgentLive, :show, %{"instance" => instance, "slug" => slug}),
    do: [
      place_crumb(:agents),
      %{label: slug, path: Ontic.Fleet.Remote.agent_path(instance, slug)}
    ]

  def crumbs(SessionLive, :remote, %{"instance" => instance, "id" => id}),
    do: [
      place_crumb(:sessions),
      %{
        label: "A session on #{instance}",
        path: Ontic.Fleet.Remote.session_path(instance, id)
      }
    ]

  def crumbs(ProjectLive, :remote, %{"instance" => instance, "slug" => slug}),
    do: [
      place_crumb(:projects),
      %{label: slug, path: Ontic.Fleet.Remote.project_path(instance, slug)}
    ]

  def crumbs(CommandRoutineLive, :show, %{"id" => id}) do
    label =
      case CommandRoutines.get(id) do
        nil -> "Command routine"
        routine -> routine.name
      end

    [
      %{place_crumb(:schedules) | path: "/schedules"},
      %{label: label, path: "/schedules/commands/" <> id}
    ]
  end

  def crumbs(CommandRoutineLive, :remote, %{"instance" => instance, "id" => id}),
    do: [
      %{place_crumb(:schedules) | path: "/schedules"},
      %{
        label: "A command on #{instance}",
        path: Ontic.Fleet.Remote.command_path(instance, id)
      }
    ]

  def crumbs(NewProjectLive, _action, _params),
    do: [place_crumb(:projects), %{label: "New project", path: "/projects/new"}]

  def crumbs(ProjectLive, :show, %{"slug" => slug}),
    do: [place_crumb(:projects), project_crumb(slug)]

  def crumbs(ProjectLive, :edit, %{"slug" => slug}),
    do: [
      place_crumb(:projects),
      project_crumb(slug),
      %{label: "Edit", path: "/projects/#{slug}/edit"}
    ]

  def crumbs(ArchiveLive, :show, %{"slug" => slug}),
    do: [
      place_crumb(:projects),
      project_crumb(slug),
      %{label: "Archive", path: "/projects/#{slug}/archive"}
    ]

  def crumbs(ArchiveLive, :remote, %{"instance" => instance, "slug" => slug} = params) do
    page = Ontic.Fleet.Remote.project_path(instance, slug)
    crumbs(ProjectLive, :remote, params) ++ [%{label: "Archive", path: page <> "/archive"}]
  end

  # Evals of a linked machine in the frame. The names of its things are that machine's to say.
  def crumbs(
        SetupPageLive,
        _action,
        %{"instance" => instance, "page" => ["evals" | rest]} = params
      ) do
    evals = "/instances/#{instance}/setup/evals"
    here = Enum.join([evals | rest], "/")
    agent = &%{label: &1, path: "/instances/#{instance}/agents/#{&1}"}
    list = %{label: "Evals", path: evals}

    case rest do
      [] ->
        [list]

      ["new"] ->
        from = if slug = params["agent"], do: agent.(slug), else: list
        [from, %{label: "Try a change", path: here}]

      ["sweeps", slug] ->
        [agent.(slug), %{label: "Sweep", path: here}]

      [id | pair] ->
        experiment = %{label: "Experiment", path: "#{evals}/#{id}"}

        [list, experiment] ++
          for(n <- Enum.take(pair, -1), do: %{label: "Pair #{n}", path: here})
    end
  end

  # The Board or the Backfill of a project of a linked machine in the frame.
  def crumbs(
        SetupPageLive,
        _action,
        %{"instance" => instance, "page" => ["projects", slug, tab]}
      )
      when tab in ~w(board backfill) do
    crumbs(ProjectLive, :remote, %{"instance" => instance, "slug" => slug}) ++
      [
        %{
          label: "#{String.capitalize(tab)} on #{instance}",
          path: "/instances/#{instance}/setup/projects/#{slug}/#{tab}"
        }
      ]
  end

  # The setup page of a linked machine that is open in the frame, under the settings there.
  def crumbs(SetupPageLive, _action, %{"instance" => instance, "page" => page} = params) do
    path = "/" <> Enum.join(page, "/")
    path = if tab = params["tab"], do: path <> "?tab=" <> tab, else: path
    there = "/instances/#{instance}/setup"

    case Enum.find(@settings, &(&1.path == path and &1.key != :preferences)) do
      nil ->
        [place_crumb(:settings)]

      %{key: key, label: label} ->
        [
          %{place_crumb(:settings) | path: there <> "/settings"},
          # The first tab of Instances is the card of that machine there.
          %{label: if(key == :instances, do: instance, else: label), path: there <> path}
        ]
    end
  end

  def crumbs(SafetyLive, _action, _params),
    do: setting_crumbs(setting(:settings, "safety"))

  def crumbs(ServicesLive, _action, _params),
    do: setting_crumbs(setting(:settings, "services"))

  def crumbs(ShortcutsLive, _action, _params),
    do: setting_crumbs(setting(:settings, "shortcuts"))

  def crumbs(DevicesLive, _action, _params),
    do: setting_crumbs(setting(:settings, "devices"))

  def crumbs(view, action, params) do
    case active(view, action, params) do
      key when is_atom(key) and key not in [nil, :home] ->
        setting_crumbs(setting(key, params["tab"])) || [place_crumb(key)]

      _thread_or_none ->
        []
    end
  end

  # A settings page sits under Settings, which is how the phone gets back.
  defp setting_crumbs(%{key: key} = page) when key != :preferences,
    do: [place_crumb(:settings), Map.take(page, [:label, :path])]

  defp setting_crumbs(_preferences_or_none), do: nil

  defp place_crumb(key) do
    place = place(key)
    %{label: place.label, path: place.path}
  end

  defp project_crumb(slug) do
    label =
      case Ontic.Projects.get_by_slug(slug, as: :owner) do
        %{name: name} -> name
        nil -> slug
      end

    %{label: label, path: "/projects/" <> slug}
  end

  @doc """
  The page name in the document title: the agent's name in a thread, the
  crumb after the place on a page with crumbs, and the place label elsewhere.
  """
  @spec title(module(), atom(), map()) :: String.t()
  def title(view, action, params), do: resolve(view, action, params).title

  @doc """
  Resolves the current place, crumbs and page name together. An archived
  project thread lights its own row, which the thread page draws under its
  PM's row while it is open.
  """
  def resolve(view, action, params) do
    active = active(view, action, params)
    crumbs = crumbs(view, action, params)

    case active do
      {:thread, "peer:" <> _key} ->
        %{active: active, crumbs: crumbs, title: remote_title(params)}

      {:thread, slug} ->
        {title, row} = thread_title(slug)
        %{active: {:thread, row}, crumbs: crumbs, title: title}

      _other ->
        %{active: active, crumbs: crumbs, title: page_name(active, crumbs)}
    end
  end

  defp page_name(active, crumbs) do
    case {active, crumbs} do
      {:home, _crumbs} -> place(:home).label
      {_active, [_place, %{label: label} | _rest]} -> label
      {_active, [%{label: label}]} -> label
      {_active, []} -> "Ontic"
    end
  end

  # Another machine's thread reads its agent's name from that machine's
  # snapshot, else New chat, or the slug when it is a name.
  defp remote_title(%{"instance" => instance, "slug" => slug}) do
    Ontic.Fleet.Remote.agents()
    |> Enum.find_value(&(&1.instance == instance and &1.slug == slug and &1.name))
    |> remote_name(slug)
  end

  @doc """
  What this machine calls another machine's thread, from the name that machine
  sent: New chat until it has one, never the id of a chat.
  """
  @spec remote_name(String.t() | nil, String.t()) :: String.t()
  def remote_name(name, slug) when name in [nil, "New thread"] do
    case Ontic.UUID.cast_text(slug) do
      {:ok, _id} -> "New chat"
      _named -> slug
    end
  end

  def remote_name(name, _slug), do: name

  # A thread's title and the slug of the rail row it lights: its agent's
  # name, a helper's label, a project thread's title (its PM's name while it
  # has none), or the worker's ticket.
  defp thread_title(slug) do
    case Ontic.Agents.get(slug) do
      %{name: name} -> {name, slug}
      nil -> helper_title(slug) || project_thread_title(slug) || {slug, slug}
    end
  end

  defp project_thread_title(slug) do
    with %Ontic.Threads.Thread{} = thread <- Ontic.Threads.get(slug),
         %{} = agent <- Agents.get(thread.agent_id) do
      {Ontic.Threads.label(thread, agent.name), slug}
    end
  end

  defp helper_title(slug) do
    with {:ok, id} <- Ontic.UUID.cast_text(slug),
         %Ontic.Sessions.Session{kind: :helper} = session <-
           Ontic.Repo.get(Ontic.Sessions.Session, id) do
      {Ontic.Helpers.label(session), slug}
    else
      _ -> nil
    end
  end

  @doc """
  The document title before the " · Ontic" suffix: "(N) page" while N items
  wait on the owner, and the page alone at N = 0 (ontic.web.shell.req.document_title).
  """
  @spec document_title(String.t(), non_neg_integer()) :: String.t()
  def document_title(page, 0), do: page
  def document_title(page, n) when n > 0, do: "(#{n}) #{page}"

  @doc "The live routes in `live_session :ontic`, each with its path, view and action."
  @spec live_routes(module()) :: [%{path: String.t(), view: module(), action: atom()}]
  def live_routes(router \\ OnticWeb.Router) do
    for %{path: path, metadata: %{phoenix_live_view: {view, action, _opts, %{name: :ontic}}}} <-
          router.__routes__(),
        do: %{path: path, view: view, action: action}
  end

  @doc "The paths of `routes` that have neither a place in `places` nor a parent entry."
  @spec uncovered([%{path: String.t()}], [place()]) :: [String.t()]
  def uncovered(routes \\ live_routes(), places \\ places()) do
    paths = MapSet.new(Enum.flat_map(places, &[&1.path | &1[:tabs] || []]))
    for %{path: path} <- routes, path not in paths, parent(path) == nil, do: path
  end
end
