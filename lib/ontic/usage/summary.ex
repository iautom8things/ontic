defmodule Ontic.Usage.Summary do
  @moduledoc """
  What Ontic's sessions on this Mac spent over a range, from its own turns
  (ontic.web.shell.req.usage_summary): totals, a row per harness and
  profile, the projects that used the most tokens and the recent quota
  pauses. Peers keep their sessions in their own databases, so nothing here
  counts another machine: `OnticWeb.LinkedUsage` asks each for its own.

  It sums only the turn usage keys `Ontic.Runtime.Session.Core` adds up:
  `input` (uncached input), `cache_read`, `cache_write`, `output` and
  `cost_usd`. It never sums `context_used`, a change that can be negative.
  A harness that reports no usage, as Antigravity does, reads
  `reported?: false`, so a page shows Not reported instead of zero.
  """

  import Ecto.Query
  import Ontic.Repo.Dialect, only: [json_number: 2, one_of: 2]

  alias Ontic.Activity
  alias Ontic.Agents.{Agent, Icon}
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.{Session, Turn}

  @ranges %{day: 1, week: 7, month: 30}
  @top_projects 15
  @pauses 10

  @type range :: :day | :week | :month
  @type focus :: :all | :work | :personal

  @typedoc """
  What the tools did: the `rows` with those that stopped for the owner most first and then
  the most called, how often and how long they stopped in all, and `from`, the first turn
  that counts them, when the range starts before it.
  """
  @type tools :: %{
          rows: [
            %{
              tool: String.t(),
              calls: non_neg_integer(),
              failed: non_neg_integer(),
              denied: non_neg_integer(),
              ms: non_neg_integer(),
              asked: non_neg_integer(),
              waited_ms: non_neg_integer()
            }
          ],
          asked: non_neg_integer(),
          waited_ms: non_neg_integer(),
          from: DateTime.t() | nil
        }

  @type tokens :: %{
          turns: non_neg_integer(),
          sessions: non_neg_integer(),
          input: non_neg_integer(),
          cache_read: non_neg_integer(),
          cache_write: non_neg_integer(),
          output: non_neg_integer(),
          cost_usd: float() | nil,
          reported?: boolean()
        }

  @doc "The ranges a page offers, shortest first."
  @spec ranges() :: [range()]
  def ranges, do: [:day, :week, :month]

  @doc """
  The summary for `range` under the domain focus: `%{totals, by_profile,
  by_project, pauses, tools, ran_ms, since}`, `ran_ms` being how
  long the turns that ended ran. `now:` sets the end of the range and
  `sessions:` counts only the sessions with these ids. A pause carries its
  agent's mark and `cleared?`, true once its reset time has passed.
  """
  @spec load(range(), focus(), keyword()) :: map()
  def load(range, focus, opts \\ []) when is_map_key(@ranges, range) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    since = since(range, now)
    focus = {focus, opts[:sessions]}

    {by_profile, by_project, pauses, tools, ran_ms} =
      Repo.read_many([
        fn -> by_profile(since, focus) end,
        fn -> by_project(since, focus) end,
        fn -> pauses(since, now, focus) end,
        fn -> tools(since, nil, focus) end,
        fn -> ran_ms(since, focus) end
      ])

    %{
      since: since,
      totals: totals(by_profile),
      by_profile: by_profile,
      by_project: by_project,
      pauses: pauses,
      tools: tools,
      ran_ms: ran_ms
    }
  end

  @doc """
  What the tools did in the turns that started from `from` up to `to`, each nil for no end.
  `sessions:` is that of `load/3`.
  """
  @spec tools_in({DateTime.t() | nil, DateTime.t() | nil}, focus(), keyword()) :: tools()
  def tools_in({from, to}, focus, opts \\ []),
    do: tools(from || ~U[2000-01-01 00:00:00.000000Z], to, {focus, opts[:sessions]})

  @doc "The quota pauses of the last 30 days."
  @spec recent_pauses(focus()) :: [map()]
  def recent_pauses(focus) do
    now = DateTime.utc_now()
    pauses(since(:month, now), now, {focus, nil})
  end

  @doc "When `range` starts, if it ends at `now`."
  @spec since(range(), DateTime.t()) :: DateTime.t()
  def since(range, now) when is_map_key(@ranges, range),
    do: DateTime.add(now, -@ranges[range], :day)

  defmacrop usage(turn, key), do: quote(do: json_number(unquote(turn).usage, unquote(key)))

  # Whether the harness wrote any token count, whatever its value.
  defmacrop reported(turn) do
    quote do
      fragment("(?->'input' IS NOT NULL)", unquote(turn).usage) or
        fragment("(?->'output' IS NOT NULL)", unquote(turn).usage) or
        fragment("(?->'cache_read' IS NOT NULL)", unquote(turn).usage) or
        fragment("(?->'cache_write' IS NOT NULL)", unquote(turn).usage)
    end
  end

  defmacrop tokens(turn) do
    quote do
      coalesce(usage(unquote(turn), "input"), 0) +
        coalesce(usage(unquote(turn), "cache_read"), 0) +
        coalesce(usage(unquote(turn), "cache_write"), 0) +
        coalesce(usage(unquote(turn), "output"), 0)
    end
  end

  defp turns(since, focus) do
    from t in Turn,
      join: s in Session,
      on: s.id == t.session_id,
      as: :session,
      where: t.started_at >= ^since,
      where: ^domain(focus)
  end

  defp by_profile(since, focus) do
    from([t, s] in turns(since, focus),
      group_by: [s.harness, s.profile, s.domain],
      order_by: [desc: sum(tokens(t)), asc: s.harness, asc: s.profile],
      select: %{
        harness: s.harness,
        profile: s.profile,
        domain: s.domain,
        turns: count(t.id),
        sessions: count(s.id, :distinct),
        input: sum(usage(t, "input")),
        cache_read: sum(usage(t, "cache_read")),
        cache_write: sum(usage(t, "cache_write")),
        output: sum(usage(t, "output")),
        cost_usd: sum(usage(t, "cost_usd")),
        reported: filter(count(t.id), reported(t))
      }
    )
    |> Repo.all()
    |> Enum.map(&numbers/1)
  end

  defp by_project(since, focus) do
    from([t, s] in turns(since, focus),
      left_join: p in Project,
      on: p.id == s.project_id,
      group_by: [s.project_id, p.slug, p.name, p.domain],
      order_by: [desc: sum(tokens(t)), asc_nulls_last: p.name],
      limit: @top_projects,
      select: %{
        slug: p.slug,
        name: p.name,
        domain: p.domain,
        turns: count(t.id),
        sessions: count(s.id, :distinct),
        input: sum(usage(t, "input")),
        cache_read: sum(usage(t, "cache_read")),
        cache_write: sum(usage(t, "cache_write")),
        output: sum(usage(t, "output")),
        cost_usd: sum(usage(t, "cost_usd")),
        reported: filter(count(t.id), reported(t))
      }
    )
    |> Repo.all()
    |> Enum.map(&numbers/1)
  end

  # The two databases tell times apart in their own ways, so this adds them up here.
  defp ran_ms(since, focus) do
    from([t] in turns(since, focus),
      where: not is_nil(t.ended_at),
      select: {t.started_at, t.ended_at}
    )
    |> Repo.all()
    |> Enum.map(fn {from, to} -> max(DateTime.diff(to, from, :millisecond), 0) end)
    |> Enum.sum()
  end

  # One small map a turn, so a month of them is added up here. Two programs can call one tool
  # by two names.
  defp tools(since, to, focus) do
    turns = turns(since, focus)
    turns = if to, do: where(turns, [t], t.started_at < ^to), else: turns

    counted =
      Repo.all(
        from [t] in turns,
          where: not is_nil(t.tools),
          order_by: t.started_at,
          select: {t.started_at, t.tools}
      )

    rows =
      counted
      |> Enum.flat_map(fn {_at, tools} -> Map.to_list(tools) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.group_by(fn {name, _} -> Activity.call(name, %{}).tool end, &elem(&1, 1))
      |> Enum.map(fn {tool, counts} -> counts |> List.flatten() |> tool(tool) end)
      |> Enum.sort_by(&{-&1.asked, -&1.calls, &1.tool})

    from =
      with [{at, _tools} | _] <- counted,
           true <- uncounted?(since, at, focus),
           do: at,
           else: (_all_counted -> nil)

    tools_of(rows, from)
  end

  @doc "The `rows` of tools with how often and how long they stopped for the owner in all."
  @spec tools_of([map()], DateTime.t() | nil) :: tools()
  def tools_of(rows, from) do
    sum = fn key -> rows |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum() end
    %{rows: rows, asked: sum.(:asked), waited_ms: sum.(:waited_ms), from: from}
  end

  defp tool(counts, name) do
    ~w(calls failed denied ms asked waited_ms)a
    |> Map.new(fn key ->
      {key, counts |> Enum.map(&Map.get(&1, Atom.to_string(key), 0)) |> Enum.sum()}
    end)
    |> Map.put(:tool, name)
  end

  defp uncounted?(since, at, focus) do
    Repo.exists?(from [t] in turns(since, focus), where: is_nil(t.tools) and t.started_at < ^at)
  end

  defp pauses(since, now, focus) do
    from(s in Session,
      as: :session,
      left_join: a in Agent,
      on: a.id == s.agent_id,
      left_join: p in Project,
      on: p.id == s.project_id,
      where: s.end_reason == :quota and s.ended_at >= ^since,
      where: ^domain(focus),
      order_by: [desc: s.ended_at],
      limit: @pauses,
      select: %{
        id: s.id,
        harness: s.harness,
        profile: s.profile,
        domain: s.domain,
        ended_at: s.ended_at,
        reset_at: s.reset_at,
        agent: a,
        project: p.name
      }
    )
    |> Repo.all()
    |> Enum.map(fn %{agent: agent, reset_at: reset_at} = pause ->
      Map.merge(pause, %{
        agent: agent && agent.name,
        mark: Icon.mark_for(agent),
        cleared?: match?(%DateTime{}, reset_at) and DateTime.after?(now, reset_at)
      })
    end)
  end

  defp domain({focus, nil}), do: domain(focus)
  defp domain({focus, ids}), do: dynamic([session: s], one_of(s.id, ^ids) and ^domain(focus))

  defp domain(focus) when focus in [:work, :personal],
    do: dynamic([session: s], s.domain == ^focus)

  defp domain(_all), do: dynamic(true)

  defp numbers(row) do
    row
    |> Map.merge(%{
      input: whole(row.input),
      cache_read: whole(row.cache_read),
      cache_write: whole(row.cache_write),
      output: whole(row.output),
      cost_usd: float(row.cost_usd),
      reported?: row.reported > 0
    })
    |> Map.delete(:reported)
  end

  @doc "The sum of `rows`. A cost nobody reported stays nil, never zero."
  @spec totals([map()]) :: tokens()
  def totals(rows) do
    keys = [:turns, :sessions, :input, :cache_read, :cache_write, :output]
    base = Map.new(keys, &{&1, rows |> Enum.map(fn row -> Map.fetch!(row, &1) end) |> Enum.sum()})
    costs = for %{cost_usd: cost} when is_number(cost) <- rows, do: cost

    Map.merge(base, %{
      cost_usd: if(costs != [], do: Enum.sum(costs)),
      reported?: Enum.any?(rows, & &1.reported?)
    })
  end

  defp whole(nil), do: 0
  defp whole(%Decimal{} = n), do: n |> Decimal.round(0) |> Decimal.to_integer()
  defp whole(n), do: round(n)

  defp float(nil), do: nil
  defp float(%Decimal{} = n), do: Decimal.to_float(n)
  defp float(n), do: n / 1
end
