defmodule OnticWeb.DomainFocus do
  @moduledoc """
  The owner's domain focus (ontic.web.shell.req.domain_focus): All, Work or
  Personal. Work hides personal rows from the lists and feeds, Personal
  hides work rows, and All shows everything. Focus only hides. It never
  refuses: a personal thread, project, agent or session still opens from a
  direct link under Work, and switching back is one tap.

  The focus lives in an ETS table `Ontic.Application` makes at boot, one
  entry per async test owner in `:test`, and starts at
  `config :ontic, :default_domain_focus` (`:all` unless a host sets
  `:work`). `set/1` broadcasts `{:domain_focus_changed, focus}` on
  `topic/0`, and the Shell hook moves every open page and tab with it.

  An item's domain comes from `lookup/1` and `domain_of/2`: an agent's
  project, else none for Ontic's own agents with no project (the chief of
  staff and Diagnose, `Ontic.Agents.Seeds`), else personal when its
  current profile is personal; a worker's
  or session's stored domain; a hold or pending item's project, session or
  agent; a bw ticket's board. An item with no domain (the chief of staff,
  Diagnose and their holds, items and sessions, a cross-domain hold, an
  mcpd card, a Slack mention) shows under every focus.
  The pages read the lookup only while the focus is not All, so the default
  focus costs no query.

  A space (`Ontic.Spaces`) narrows further, inside its domain: under
  `{:space, slug}` the projects outside the space, and every row that
  belongs to one of them, hide too, while rows of the space's domain that
  belong to no project still show. A space is never a domain, so the
  domain rule never reads it.

  As a live component it draws the choice, the focus strip
  (`Controls.tile_switch/1`): All, Work and its spaces, Personal and its
  spaces, each tile with a diamond while something there waits on the owner,
  and the focus's name. The rail's head holds it as #domain-switch at
  32 px, and the phone's More sheet as #more-domain-focus at 44 px. A pick
  sends `set_domain_focus` with `focus` to the page, which the Shell hook
  handles; `g d`, `g D` and `g 1` to `g 7` move it from the keyboard.
  """
  use OnticWeb, :live_component

  import Ecto.Query, only: [from: 2, union_all: 2]
  import Ontic.Repo.Dialect, only: [boolean: 1]

  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Attention.Row
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Spaces
  alias Ontic.Workers.Worker

  @table :ontic_domain_focus
  @focuses [:all, :work, :personal]

  # Ontic's own agents outside any project belong to no domain.
  @own_agents ~w(chief-of-staff diagnose)

  # The marks `OnticWeb.Marks.domain_tag/1` draws.
  @marks %{work: "hero-briefcase-micro", personal: "hero-home-micro"}

  @type focus :: :all | :work | :personal | {:space, String.t()}
  @type domain :: :work | :personal | nil | {:outside, :work | :personal}

  @type lookup :: %{
          profiles: %{Ontic.Domains.profile() => domain()},
          agents: %{String.t() => domain()},
          slugs: %{String.t() => domain()},
          projects: %{String.t() => domain()},
          sessions: %{String.t() => domain()},
          boards: %{String.t() => domain()},
          own: MapSet.t(String.t()),
          places: %{atom() => %{String.t() => String.t() | nil}}
        }

  ## The preference

  @doc "Makes the focus table. `Ontic.Application` calls it once at boot."
  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  end

  @doc """
  The focus now, else the configured default. A focus on a space deleted
  since reads as All, so nothing hides behind a space that is gone.
  """
  @spec get() :: focus()
  def get do
    case :ets.whereis(@table) do
      :undefined ->
        default()

      table ->
        case :ets.lookup(table, key()) do
          [{_key, {:space, slug} = focus}] -> if Spaces.by_slug(slug), do: focus, else: :all
          [{_key, focus}] -> focus
          [] -> default()
        end
    end
  end

  @doc "Sets the focus and tells every open page."
  @spec set(focus()) :: :ok
  def set(focus) when focus in @focuses or (is_tuple(focus) and elem(focus, 0) == :space) do
    init()
    :ets.insert(@table, {key(), focus})
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:domain_focus_changed, focus})
  end

  @doc "The topic focus changes are announced on."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("domain_focus")

  @doc """
  Reads a picked value: \"all\", \"work\", \"personal\" or
  \"space:<slug>\" for a live space. A slug no live space has is an error,
  so a value from the browser never makes an atom or a focus on nothing.
  """
  @spec parse(term()) :: {:ok, focus()} | :error
  def parse("space:" <> slug) do
    case Spaces.by_slug(slug) do
      nil -> :error
      space -> {:ok, {:space, space.slug}}
    end
  end

  def parse(value) do
    case Enum.find(@focuses, &(Atom.to_string(&1) == value)) do
      nil -> :error
      focus -> {:ok, focus}
    end
  end

  @doc "A focus as the value a control sends: \"work\" or \"space:homelab\"."
  @spec value(focus()) :: String.t()
  def value({:space, slug}), do: "space:" <> slug
  def value(focus), do: Atom.to_string(focus)

  @doc """
  The domain a focus keeps: Work or Personal, a space's own domain, or All.
  Code that knows only an item's domain reads a space focus through it.
  """
  @spec wall(focus()) :: :all | :work | :personal
  def wall({:space, slug}) do
    case Spaces.by_slug(slug) do
      nil -> :all
      space -> space.domain
    end
  end

  def wall(focus), do: focus

  @doc """
  Whether an item of `domain` shows under `focus`. Everything shows under
  All, and an item with no domain shows under every focus. Under a space,
  an item shows when it sits on the space's side of the wall; a lookup made
  for that space (`lookup/1` with `focus:`) reads a project outside it, and
  everything of that project, as `{:outside, domain}`, which shows only
  under All and its own domain.
  """
  @spec matches?(domain(), focus()) :: boolean()
  def matches?(_domain, :all), do: true
  def matches?(nil, _focus), do: true
  def matches?({:outside, _domain}, {:space, _slug}), do: false
  def matches?({:outside, domain}, focus), do: domain == focus
  def matches?(domain, {:space, _slug} = focus), do: domain == wall(focus)
  def matches?(domain, focus), do: domain == focus

  @doc """
  The domain a focus hides: personal under Work, work under Personal, and
  the other domain under a space.
  """
  @spec other(focus()) :: :work | :personal | nil
  def other(:work), do: :personal
  def other(:personal), do: :work
  def other(:all), do: nil
  def other({:space, _slug} = focus), do: other(wall(focus))

  @doc """
  How a focus reads in a sentence and beside the strip: \"All domains\",
  \"Work\", \"Personal\" or the space's name.
  """
  @spec label(focus()) :: String.t()
  def label(:all), do: "All domains"
  def label(:work), do: "Work"
  def label(:personal), do: "Personal"

  def label({:space, slug}) do
    case Spaces.by_slug(slug) do
      nil -> "All domains"
      space -> space.label
    end
  end

  @doc """
  Every focus in the strip's order: All, Work, Work's spaces, Personal,
  Personal's spaces. `g d` and `g D` step through it and `g 1` to `g 7`
  jump into it.
  """
  @spec order() :: [focus()]
  def order do
    spaces = Spaces.list()

    [:all, :work] ++
      for(s <- spaces, s.domain == :work, do: {:space, s.slug}) ++
      [:personal] ++ for(s <- spaces, s.domain == :personal, do: {:space, s.slug})
  end

  @doc """
  The focus `step` away from `focus` in `order/0`: `:next` and `:prev`
  wrap around, and a number picks that tile, or nil past the last.
  """
  @spec step(focus(), :next | :prev | pos_integer()) :: focus() | nil
  def step(_focus, n) when is_integer(n), do: Enum.at(order(), n - 1)

  def step(focus, direction) do
    order = order()
    at = Enum.find_index(order, &(&1 == focus)) || 0
    move = if direction == :next, do: 1, else: -1
    Enum.at(order, rem(at + move + length(order), length(order)))
  end

  @doc """
  The strip's tiles, with `waiting` (a count per focus, and under
  `:everywhere` the rows every focus shows, from
  `OnticWeb.Live.Shell.waiting_by/1`): All, Work and its spaces, then
  Personal and its spaces, each with its mark, tint and how many things
  wait on the owner there. A tile wears the diamond only when something waits
  there that another focus would hide, so the chief's own rows, which show
  everywhere, light no tile.
  """
  @spec tiles(map()) :: [map()]
  def tiles(waiting \\ %{}) do
    spaces = Spaces.list()
    everywhere = Map.get(waiting, :everywhere, 0)

    for focus <- order() do
      count = Map.get(waiting, focus, 0)

      base = %{
        value: value(focus),
        label: label(focus),
        waiting: count,
        diamond: count > everywhere,
        aria_label: aria_label(label(focus), count)
      }

      case focus do
        :all ->
          Map.merge(base, %{icon: "hero-squares-2x2-micro", tint: "text-ink-2", group: :all})

        :work ->
          Map.merge(base, %{icon: @marks.work, tint: "text-domain-work", group: :work})

        :personal ->
          Map.merge(base, %{icon: @marks.personal, tint: "text-domain-personal", group: :personal})

        {:space, slug} ->
          space = Enum.find(spaces, &(&1.slug == slug))

          Map.merge(base, %{
            mark: space.mark,
            tint: OnticWeb.Components.Marks.space_text(space.tint),
            group: space.domain
          })
      end
    end
  end

  defp aria_label(label, 0), do: label
  defp aria_label(label, n), do: "#{label}, #{n} waiting on you"

  @doc "The focus a host starts at."
  @spec default() :: focus()
  def default do
    case Ontic.Env.get(:default_domain_focus, :all) do
      focus when focus in @focuses -> focus
      _other -> :all
    end
  end

  defp key, do: {:focus, Ontic.Env.async_owner()}

  ## Item domains

  @doc """
  What `domain_of/2` reads, in one query per table: each agent's domain by
  id and slug, the ids of Ontic's own agents with no project, each
  project's, the sessions in `opts[:sessions]` and, with `boards: true`,
  each bw board's.

  With `focus: {:space, slug}`, a project outside that space, and an agent
  or session of one, reads `{:outside, domain}`, so the space hides them in
  the same pass at no extra query.
  """
  @spec lookup(keyword()) :: lookup()
  def lookup(opts \\ []) do
    session_ids = opts |> Keyword.get(:sessions, []) |> Enum.filter(&is_binary/1)

    read_agents = fn ->
      # A standalone thread can use a profile that no agent currently uses.
      rows =
        Repo.all(
          from a in Agent,
            left_join: p in Project,
            on: p.id == a.project_id,
            left_join: l in Project,
            on: l.lead_agent_id == a.id,
            left_join: v in Version,
            on: v.agent_id == a.id and v.n == a.version,
            full_join: d in ProfileDomain,
            on: d.harness == v.harness and d.profile == v.profile,
            select:
              {a.id, a.slug, {p.domain, p.space_id}, {l.domain, l.space_id},
               {d.harness, d.profile}, d.domain}
        )

      profiles = for {_, _, _, _, pair, domain} <- rows, domain, into: %{}, do: {pair, domain}

      agents =
        for {id, slug, project, lead, _, profile} <- rows, id do
          case Enum.find([project, lead], &match?({domain, _space} when not is_nil(domain), &1)) do
            {domain, space} -> {id, slug, domain, {:project, space}}
            nil -> {id, slug, profile_domain(slug, profile), nil}
          end
        end

      {agents, profiles}
    end

    read_projects = fn -> Repo.all(from p in Project, select: {p.id, p.domain, p.space_id}) end
    read_sessions = fn -> sessions(session_ids) end

    {{agents, profiles}, projects, sessions} =
      Repo.read_many([read_agents, read_projects, read_sessions])

    own = for {id, slug, nil, _place} <- agents, slug in @own_agents, into: MapSet.new(), do: id

    %{
      profiles: profiles,
      agents: Map.new(agents, fn {id, _slug, domain, _place} -> {id, domain} end),
      slugs: Map.new(agents, fn {_id, slug, domain, _place} -> {slug, domain} end),
      projects: Map.new(projects, fn {id, domain, _space} -> {id, domain} end),
      sessions: Map.new(sessions, fn {id, domain, _space} -> {id, domain} end),
      boards:
        if(opts[:boards],
          do: Map.new(Ontic.Bw.Boards.entries(), &{&1.path, &1.domain}),
          else: %{}
        ),
      own: own,
      places: %{
        agents:
          for({id, _slug, _domain, {:project, space}} <- agents, into: %{}, do: {id, space}),
        slugs:
          for({_id, slug, _domain, {:project, space}} <- agents, into: %{}, do: {slug, space}),
        projects: Map.new(projects, fn {id, _domain, space} -> {id, space} end),
        sessions: for({id, _domain, {:project, space}} <- sessions, into: %{}, do: {id, space})
      }
    }
    |> relocate(opts[:focus])
  end

  @doc """
  The lookup as `focus` reads it, in memory: under a space, each project
  outside it, and each agent or session of one, reads
  `{:outside, domain}`; under any other focus, the lookup as it is. One
  `lookup/1` serves every focus this way, as the strip's waiting counts do.
  """
  @spec relocate(lookup(), focus() | nil) :: lookup()
  def relocate(lookup, focus) do
    case inside(focus) do
      nil ->
        lookup

      inside ->
        place = fn map, spaces ->
          Map.new(map, fn {key, domain} ->
            case Map.fetch(spaces, key) do
              {:ok, space} -> {key, placed({domain, space}, inside)}
              :error -> {key, domain}
            end
          end)
        end

        %{
          lookup
          | agents: place.(lookup.agents, lookup.places.agents),
            slugs: place.(lookup.slugs, lookup.places.slugs),
            projects: place.(lookup.projects, lookup.places.projects),
            sessions: place.(lookup.sessions, lookup.places.sessions)
        }
    end
  end

  @doc """
  How many of `rows` (Waiting on you rows) wait under each focus in
  `order/0`, from a single scoped lookup over the entities referenced by
  `rows`: every row under All, and under each domain and space the rows it
  shows. Under `:everywhere`, the rows with no domain, which every focus
  shows. Reads nothing when `rows` is empty or references no database rows.

  Options:
    * `:lookup` — reuse an already-built `lookup/1` map with zero SQL queries.
  """
  @spec waiting_by([Row.t()], keyword()) :: %{(focus() | :everywhere) => non_neg_integer()}
  def waiting_by(rows, opts \\ [])
  def waiting_by([], _opts), do: %{}

  def waiting_by(rows, opts) do
    base =
      Keyword.get_lazy(opts, :lookup, fn ->
        waiting_lookup(rows)
      end)

    spaces = Spaces.list()
    spaces_by_slug = Map.new(spaces, &{&1.slug, &1})

    focuses =
      [:all, :work] ++
        for(s <- spaces, s.domain == :work, do: {:space, s.slug}) ++
        [:personal] ++ for(s <- spaces, s.domain == :personal, do: {:space, s.slug})

    # Classify each row once against the base lookup, preserving its space
    # placement so space focuses filter in memory without rebuilding lookup maps.
    classified = Enum.map(rows, &classify_row(&1, base))

    counts =
      Map.new(focuses, fn focus ->
        {focus, Enum.count(classified, &classified_matches?(&1, focus, spaces_by_slug))}
      end)

    Map.put(counts, :everywhere, Enum.count(classified, &match?({nil, _}, &1)))
  end

  # Single-pass scoped lookup for Waiting on you rows: at most 1 UNION ALL query
  # for referenced projects/sessions/agents (0 when none are referenced), plus
  # 1 boards query only when `:bw` rows are present.
  defp waiting_lookup(rows) do
    session_ids = rows |> row_sessions() |> Enum.filter(&is_binary/1) |> Enum.uniq()
    project_ids = rows |> row_projects() |> Enum.uniq()
    agent_ids = rows |> row_agents() |> Enum.uniq()
    needs_boards? = Enum.any?(rows, &(&1.kind == :bw))

    branches =
      []
      |> maybe_append_branch(project_ids != [], fn ->
        from p in Project,
          where: p.id in ^project_ids,
          select: %{
            kind: type(^"project", :string),
            id: p.id,
            slug: type(^nil, :string),
            domain: type(p.domain, :string),
            space_id: p.space_id,
            has_project: boolean(true)
          }
      end)
      |> maybe_append_branch(session_ids != [], fn ->
        from s in Session,
          left_join: p in Project,
          on: p.id == s.project_id,
          where: s.id in ^session_ids,
          select: %{
            kind: type(^"session", :string),
            id: s.id,
            slug: type(^nil, :string),
            domain: type(s.domain, :string),
            space_id: p.space_id,
            has_project: boolean(not is_nil(p.id))
          }
      end)
      |> maybe_append_branch(agent_ids != [], fn ->
        from a in Agent,
          left_join: p in Project,
          on: p.id == a.project_id,
          left_join: l in Project,
          on: l.lead_agent_id == a.id,
          left_join: v in Version,
          on: v.agent_id == a.id and v.n == a.version,
          left_join: d in ProfileDomain,
          on: d.harness == v.harness and d.profile == v.profile,
          where: a.id in ^agent_ids,
          select: %{
            kind: type(^"agent", :string),
            id: a.id,
            slug: a.slug,
            domain:
              type(
                fragment(
                  "COALESCE(?, ?, CASE WHEN ? THEN 'personal' END)",
                  p.domain,
                  l.domain,
                  a.slug not in ^@own_agents and d.domain == :personal
                ),
                :string
              ),
            space_id:
              type(
                fragment(
                  "CASE WHEN ? IS NOT NULL THEN ? WHEN ? IS NOT NULL THEN ? ELSE NULL END",
                  p.domain,
                  p.space_id,
                  l.domain,
                  l.space_id
                ),
                :binary_id
              ),
            has_project: boolean(not is_nil(p.domain) or not is_nil(l.domain))
          }
      end)

    {combined_rows, boards} =
      case {branches, needs_boards?} do
        {[], false} ->
          {[], %{}}

        {[], true} ->
          {[], Map.new(Ontic.Bw.Boards.entries(), &{&1.path, &1.domain})}

        {[first | rest], false} ->
          query = Enum.reduce(rest, first, &union_all(&2, ^&1))
          {Repo.all(query), %{}}

        {[first | rest], true} ->
          query = Enum.reduce(rest, first, &union_all(&2, ^&1))

          Repo.read_many([
            fn -> Repo.all(query) end,
            fn -> Map.new(Ontic.Bw.Boards.entries(), &{&1.path, &1.domain}) end
          ])
      end

    empty = %{
      profiles: %{},
      agents: %{},
      slugs: %{},
      projects: %{},
      sessions: %{},
      boards: boards,
      own: MapSet.new(),
      places: %{agents: %{}, slugs: %{}, projects: %{}, sessions: %{}}
    }

    Enum.reduce(combined_rows, empty, fn row, acc ->
      domain = parse_domain_str(row.domain)

      case row.kind do
        "project" ->
          %{
            acc
            | projects: Map.put(acc.projects, row.id, domain),
              places: %{acc.places | projects: Map.put(acc.places.projects, row.id, row.space_id)}
          }

        "session" ->
          places =
            if row.has_project,
              do: %{acc.places | sessions: Map.put(acc.places.sessions, row.id, row.space_id)},
              else: acc.places

          %{acc | sessions: Map.put(acc.sessions, row.id, domain), places: places}

        "agent" ->
          own =
            if is_nil(domain) and row.slug in @own_agents,
              do: MapSet.put(acc.own, row.id),
              else: acc.own

          places =
            if row.has_project do
              %{
                acc.places
                | agents: Map.put(acc.places.agents, row.id, row.space_id),
                  slugs: Map.put(acc.places.slugs, row.slug, row.space_id)
              }
            else
              acc.places
            end

          %{
            acc
            | agents: Map.put(acc.agents, row.id, domain),
              slugs: Map.put(acc.slugs, row.slug, domain),
              own: own,
              places: places
          }
      end
    end)
  end

  defp maybe_append_branch(branches, false, _fun), do: branches
  defp maybe_append_branch(branches, true, fun), do: branches ++ [fun.()]

  defp parse_domain_str("work"), do: :work
  defp parse_domain_str("personal"), do: :personal
  defp parse_domain_str(_), do: nil

  defp row_projects(rows) do
    for row <- rows,
        pid <- [
          case row do
            %Row{data: %{hold: hold}} when is_map(hold) -> Map.get(hold, :project_id)
            %Row{data: %{item: item}} when is_map(item) -> Map.get(item, :project_id)
            %Row{data: %{session: session}} when is_map(session) -> Map.get(session, :project_id)
            %Row{data: %{routine: %{project_id: id}}} -> id
            _ -> nil
          end
        ],
        is_binary(pid),
        do: pid
  end

  defp row_agents(rows) do
    for row <- rows,
        aid <- [
          case row do
            %Row{data: %{hold: hold}} when is_map(hold) -> Map.get(hold, :agent_id)
            %Row{data: %{item: item}} when is_map(item) -> Map.get(item, :agent_id)
            %Row{data: %{agent: agent}} when is_map(agent) -> Map.get(agent, :id)
            _ -> nil
          end
        ],
        is_binary(aid),
        do: aid
  end

  # Returns `{domain, {:project, space_id} | :none}` for a Waiting on you row so
  # space placement can be checked across all focuses without copying lookup maps.
  defp classify_row(%Row{data: %{hold: %{kind: :cross_domain}}}, _lookup), do: {nil, :none}

  defp classify_row(%Row{data: %{hold: hold}}, lookup) do
    if own?(hold, lookup) do
      {nil, :none}
    else
      first_placed(lookup, [
        {:projects, Map.get(hold, :project_id)},
        {:sessions, Map.get(hold, :session_id)},
        {:agents, Map.get(hold, :agent_id)}
      ])
    end
  end

  defp classify_row(%Row{data: %{item: item}}, lookup) do
    if own?(item, lookup) do
      {nil, :none}
    else
      refs = Map.get(item, :refs) || %{}

      first_placed(lookup, [
        {:projects, Map.get(item, :project_id)},
        {:sessions, refs["session_id"]},
        {:agents, Map.get(item, :agent_id)}
      ])
    end
  end

  defp classify_row(%Row{data: %{ticket: %{board: board}}}, lookup) when is_binary(board),
    do: {lookup.boards[Path.expand(board)], :none}

  defp classify_row(%Row{data: %{agent: %{slug: slug}}}, _lookup) when slug in @own_agents,
    do: {nil, :none}

  defp classify_row(%Row{data: %{session: session, agent: agent}}, lookup) do
    case first_placed(lookup, [{:agents, agent.id}]) do
      {domain, _place} = found when not is_nil(domain) ->
        found

      _ ->
        case Map.get(session, :project_id) do
          id when is_binary(id) ->
            case Map.get(lookup.projects, id) do
              nil -> {stored(session), :none}
              domain -> {domain, {:project, Map.get(lookup.places.projects, id)}}
            end

          _ ->
            {stored(session), :none}
        end
    end
  end

  defp classify_row(%Row{data: %{routine: %{project_id: id, domain: domain}}}, lookup) do
    case first_placed(lookup, [{:projects, id}]) do
      {nil, _place} -> {domain, :none}
      placed -> placed
    end
  end

  defp classify_row(%Row{}, _lookup), do: {nil, :none}

  defp first_placed(lookup, pairs) do
    Enum.find_value(pairs, {nil, :none}, fn {bucket, key} ->
      case key && Map.get(Map.fetch!(lookup, bucket), key) do
        nil ->
          nil

        domain ->
          spaces = Map.fetch!(lookup.places, bucket)

          case Map.fetch(spaces, key) do
            {:ok, space_id} -> {domain, {:project, space_id}}
            :error -> {domain, :none}
          end
      end
    end)
  end

  defp classified_matches?(_classified, :all, _spaces_by_slug), do: true
  defp classified_matches?({nil, _place}, _focus, _spaces_by_slug), do: true

  defp classified_matches?({domain, {:project, space_id}}, {:space, slug}, spaces_by_slug) do
    case Map.get(spaces_by_slug, slug) do
      nil -> true
      %{id: ^space_id, domain: ^domain} -> true
      _other -> false
    end
  end

  defp classified_matches?({domain, :none}, {:space, slug}, spaces_by_slug) do
    case Map.get(spaces_by_slug, slug) do
      nil -> true
      %{domain: ^domain} -> true
      _other -> false
    end
  end

  defp classified_matches?({domain, _place}, focus, _spaces_by_slug), do: domain == focus

  # The space id a space focus keeps, or nil for any other focus.
  defp inside({:space, slug}) do
    case Spaces.by_slug(slug) do
      nil -> nil
      space -> space.id
    end
  end

  defp inside(_focus), do: nil

  # A project's domain, or {:outside, domain} under a space it is not in.
  defp placed({nil, _space_id}, _inside), do: nil
  defp placed({domain, _space_id}, nil), do: domain
  defp placed({domain, inside}, inside), do: domain
  defp placed({domain, _space_id}, _inside), do: {:outside, domain}

  @doc """
  A pinned project's domain under `focus`, from its domain and space: its
  domain, or `{:outside, domain}` under a space it is not in.
  """
  @spec project_domain(:work | :personal | nil, String.t() | nil, focus()) :: domain()
  def project_domain(domain, space_id, focus), do: placed({domain, space_id}, inside(focus))

  defp profile_domain(slug, _profile) when slug in @own_agents, do: nil
  defp profile_domain(_slug, :personal), do: :personal
  defp profile_domain(_slug, _profile), do: nil

  # Each session's domain, and the space of its project when it has one.
  defp sessions([]), do: []

  defp sessions(ids) do
    Repo.all(
      from s in Session,
        left_join: p in Project,
        on: p.id == s.project_id,
        where: s.id in ^ids,
        select: {s.id, s.domain, p.id, p.space_id}
    )
    |> Enum.map(fn
      {id, domain, nil, _space} -> {id, domain, nil}
      {id, domain, _project, space} -> {id, domain, {:project, space}}
    end)
  end

  @doc """
  An item's domain from a `lookup/1`: a thread from
  `Ontic.Agents.Presence.threads/1`, a Waiting on you row
  (`Ontic.Attention.Row`), a Your agents row
  (`Ontic.Attention.presence_rows/1`), or an `Ontic.Search` match (an
  agent, worker, project, repo, fact, session or ticket). Nil when nothing
  says.
  """
  @spec domain_of(map() | tuple(), lookup()) :: domain()
  def domain_of(%Agent{id: id}, lookup), do: lookup.agents[id]

  def domain_of(%Worker{} = worker, lookup),
    do: lookup.projects[worker.project_id] || worker.domain

  def domain_of(%Project{} = project, lookup), do: project_of(project, lookup)
  def domain_of(%{repo_key: _key, domain: domain}, _lookup), do: domain
  def domain_of({_fact, %Project{} = project}, lookup), do: project_of(project, lookup)

  def domain_of(%{session: %Session{} = session, agent: _agent, worker: _worker}, lookup),
    do: if(own?(session, lookup), do: nil, else: session_of(session, lookup))

  # A board nobody filed reads personal, as Ontic.Bw.Boards.domain/1 does.
  def domain_of({%{path: path}, %{} = _ticket}, lookup),
    do: Map.get(lookup.boards, Path.expand(path), :personal)

  def domain_of(%{standalone_profile: pair} = row, lookup) do
    stored(row[:session]) || lookup.sessions[row[:session_id]] ||
      Map.get(lookup.profiles, pair, :work)
  end

  def domain_of(%{kind: :chat, agent: %{id: id}}, lookup), do: lookup.agents[id]

  # A search's thread match: its project's domain, else the domain its own
  # harness and profile run in, as a plain or standalone thread has no
  # project.
  def domain_of(%{thread: %Ontic.Threads.Thread{} = thread, project: project}, lookup),
    do:
      (project && project_of(project, lookup)) ||
        Ontic.Domains.domain_of({thread.harness, thread.profile})

  def domain_of(%{kind: :worker, session: session}, lookup), do: session_of(session, lookup)

  # A cross-domain hold involves both domains, so it shows under each.
  def domain_of(%Row{data: %{hold: %{kind: :cross_domain}}}, _lookup), do: nil

  def domain_of(%Row{data: %{hold: hold}}, lookup) do
    if own?(hold, lookup),
      do: nil,
      else:
        first([lookup.projects, lookup.sessions, lookup.agents], [
          hold.project_id,
          hold.session_id,
          hold.agent_id
        ])
  end

  def domain_of(%Row{data: %{item: item}}, lookup) do
    if own?(item, lookup),
      do: nil,
      else:
        first(
          [lookup.projects, lookup.sessions, lookup.agents],
          [item.project_id, item.refs["session_id"], item.agent_id]
        )
  end

  def domain_of(%Row{data: %{ticket: %{board: board}}}, lookup) when is_binary(board),
    do: lookup.boards[Path.expand(board)]

  def domain_of(%Row{data: %{agent: %{slug: slug}}}, _lookup) when slug in @own_agents, do: nil

  def domain_of(%Row{data: %{session: session, agent: agent}}, lookup),
    do: lookup.agents[agent.id] || session_of(session, lookup)

  # A command routine without an agent has no project, so its own domain counts.
  def domain_of(%Row{data: %{routine: %{project_id: id, domain: domain}}}, lookup),
    do: lookup.projects[id] || domain

  def domain_of(%Row{}, _lookup), do: nil

  def domain_of(%{slug: slug, session_id: _id}, _lookup) when slug in @own_agents, do: nil

  def domain_of(%{agent_id: agent_id, session_id: _id}, lookup) when is_binary(agent_id),
    do: lookup.agents[agent_id]

  def domain_of(%{slug: slug, session_id: id}, lookup),
    do: lookup.slugs[slug] || lookup.sessions[id]

  def domain_of(_item, _lookup), do: nil

  # A hold, item or session of an own agent with no project, whose
  # session carries its profile's domain, not the agent's.
  defp own?(%{project_id: nil, agent_id: id}, lookup) when is_binary(id),
    do: MapSet.member?(lookup.own, id)

  defp own?(_thing, _lookup), do: false

  @doc "The slugs of Ontic's own agents with no project, which have no domain."
  @spec own_agents() :: [String.t()]
  def own_agents, do: @own_agents

  # A project's domain as the lookup places it, so a space hides a project
  # outside it.
  defp project_of(%Project{id: id, domain: domain}, lookup),
    do: Map.get(lookup.projects, id) || domain

  # A session's project's domain as the lookup places it, else the
  # session's stored domain.
  defp session_of(%{project_id: id} = session, lookup) when is_binary(id),
    do: Map.get(lookup.projects, id) || stored(session)

  defp session_of(session, _lookup), do: stored(session)

  defp stored(%{domain: domain}), do: domain
  defp stored(_session), do: nil

  defp first(maps, keys) do
    maps |> Enum.zip(keys) |> Enum.find_value(fn {map, key} -> key && map[key] end)
  end

  @doc """
  Splits `items` into the ones `focus` shows and how many it hides. `keep`
  says which item stays whatever its domain, such as the page the owner is on.
  """
  @spec split([map()], focus(), (map() -> domain()), (map() -> boolean())) ::
          {[map()], non_neg_integer()}
  def split(items, focus, domain_fun, keep \\ fn _item -> false end)
  def split(items, :all, _domain_fun, _keep), do: {items, 0}

  def split(items, focus, domain_fun, keep) do
    {shown, hidden} = Enum.split_with(items, &(keep.(&1) or matches?(domain_fun.(&1), focus)))
    {shown, length(hidden)}
  end

  @doc """
  The ids of the Waiting on you rows (`Ontic.Attention.Row`) `focus`
  hides, from one `lookup/1`. Empty under All, which reads nothing.
  """
  @spec hidden_rows([Row.t()], focus()) :: MapSet.t(term())
  def hidden_rows(_rows, :all), do: MapSet.new()
  def hidden_rows([], _focus), do: MapSet.new()

  def hidden_rows(rows, focus) do
    lookup = waiting_lookup(rows) |> relocate(focus)

    for row <- rows, not matches?(domain_of(row, lookup), focus), into: MapSet.new(), do: row.id
  end

  @doc "The session ids Waiting on you rows point at, for `lookup/1`."
  @spec row_sessions([Row.t()]) :: [String.t()]
  def row_sessions(rows) do
    for(%Row{data: %{hold: hold}} <- rows, do: hold.session_id) ++
      for %Row{data: %{item: item}} <- rows, do: item.refs["session_id"]
  end

  @doc """
  The three choices with Work's and Personal's marks, for this control
  and any page filter by domain (/projects). Pair it with `mark_tints/0`
  on the `<.segmented>`.
  """
  @spec options() :: [map()]
  def options do
    [
      %{value: "all", label: "All"},
      %{value: "work", label: "Work", icon: @marks.work},
      %{value: "personal", label: "Personal", icon: @marks.personal}
    ]
  end

  @doc """
  Classes that tint an unlit Work or Personal mark in its domain's color
  (domain-work and domain-personal hold 4.5:1 on well). A lit segment's
  mark stays canvas on ink.
  """
  @spec mark_tints() :: [String.t()]
  def mark_tints do
    [
      "[&_[data-state=unlit]_.hero-briefcase-micro]:text-domain-work",
      "[&_[data-state=unlit]_.hero-home-micro]:text-domain-personal"
    ]
  end

  ## The control

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(Map.take(assigns, [:id, :class]))
     |> assign_new(:class, fn -> nil end)
     |> assign_new(:size, fn -> assigns[:size] || "desk" end)
     |> assign(
       :waiting,
       assigns[:waiting] || socket.assigns[:waiting] || OnticWeb.Live.Shell.waiting_by()
     )
     |> assign(:focus, assigns[:focus] || socket.assigns[:focus] || get())
     |> then(&assign(&1, :tiles, tiles(&1.assigns.waiting)))}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div class={@class}>
      <.tile_switch
        id={@id}
        label="Focus"
        value={value(@focus)}
        name="focus"
        on_pick="set_domain_focus"
        size={@size}
        caption={label(@focus)}
        options={@tiles}
      />
    </div>
    """
  end
end
