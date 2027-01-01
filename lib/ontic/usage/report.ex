defmodule Ontic.Usage.Report do
  @moduledoc """
  What a conversation used in a period, told apart by who used it, by session and by model
  (ontic.usage.report). Logs, Usage reads it.

  A report is a list of `members`, the conversation itself first and then each helper and worker
  it started, and the `lines` that count: one for each session and model. Every figure on the page
  adds up lines, so the parts and the whole are always the same numbers. A linked machine answers
  with the same report (`from_json/2`), and its members and lines simply join (`join/2`). A member
  on a machine that gave no answer stays in the list as `known?: false`.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [one_of: 2]

  alias Ontic.{Helpers, Repo}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Lineage
  alias Ontic.Usage.{Entries, Entry}
  alias Ontic.Workers.Worker

  @periods ~w(1h 24h 7d month ytd all)
  @harnesses ~w(claude codex antigravity grok)
  @tokens ~w(input cache_read cache_write cache_write_5m cache_write_1h output thinking)a
  # A conversation older than this many days opens on its month, not on all it ever used.
  @long 30

  @own "own"

  @type member :: %{
          id: String.t(),
          kind: :own | :helper | :worker,
          name: String.t() | nil,
          harness: atom() | nil,
          machine: String.t() | nil,
          known?: boolean()
        }
  @type line :: %{
          member: String.t(),
          session: String.t(),
          harness: atom(),
          model: String.t() | nil,
          assumed: boolean(),
          usd: float() | nil,
          tokens: %{atom() => non_neg_integer()}
        }
  @type session :: %{
          id: String.t(),
          member: String.t(),
          harness: atom(),
          model: String.t() | nil,
          effort: String.t() | nil,
          started_at: DateTime.t() | nil,
          ended_at: DateTime.t() | nil,
          machine: String.t() | nil
        }
  @type t :: %{
          period: String.t(),
          members: [member()],
          lines: [line()],
          sessions: [session()],
          away: [%{machine: String.t(), kind: :helper | :worker, id: String.t()}],
          exact_from: DateTime.t() | nil
        }

  @doc "The periods a report can have."
  @spec periods() :: [String.t()]
  def periods, do: @periods

  @doc "The period a conversation that began at `began` opens on."
  @spec default_period(DateTime.t() | nil) :: String.t()
  def default_period(nil), do: "all"

  def default_period(began),
    do: if(DateTime.diff(DateTime.utc_now(), began, :day) > @long, do: "month", else: "all")

  @doc """
  When `period` starts, or nil for all time. Use is kept by the quarter of an hour, so a period
  starts with one. A month and a year start in UTC on every machine, as a month that was paid does.
  """
  @spec since(String.t()) :: DateTime.t() | nil
  def since("1h"), do: ago(1)
  def since("24h"), do: ago(24)
  def since("7d"), do: ago(7 * 24)
  def since("month"), do: DateTime.new!(Date.beginning_of_month(Date.utc_today()), ~T[00:00:00])
  def since("ytd"), do: DateTime.new!(%{Date.utc_today() | month: 1, day: 1}, ~T[00:00:00])
  def since("all"), do: nil

  defp ago(hours), do: DateTime.utc_now() |> DateTime.add(-hours, :hour) |> Entries.bucket()

  @doc """
  The report of the conversation `key` from what this machine holds. `opts` are those of
  `Ontic.Threads.Lineage.family/2`. `away` names what other machines hold. Nil for one that has
  no session the reader may know of.
  """
  @spec read(String.t(), String.t(), keyword()) :: t() | nil
  def read(key, period, opts \\ []) when period in @periods do
    case Lineage.family(key, opts) do
      %{own: []} -> nil
      family -> report(family, period)
    end
  end

  defp report(family, period) do
    ids = family.own ++ family.helpers ++ family.workers
    entries = Entries.sums(ids, since(period))
    used = entries |> Enum.map(& &1.session_id) |> Enum.uniq()
    sessions = Repo.all(from s in Session, where: one_of(s.id, ^used))
    own = MapSet.new(family.own)
    member = Map.new(sessions, &{&1.id, member_id(&1, &1.id in own)})

    %{
      period: period,
      members: [blank(@own, :own) | members(sessions, member)],
      lines: lines(entries, member),
      sessions: Enum.map(sessions, &session(&1, member)),
      away: family.away,
      exact_from: if(Enum.any?(entries, & &1.filled), do: exact_from())
    }
  end

  # The first quarter that was counted as its turns ended.
  defp exact_from do
    Repo.one(
      from e in Entry,
        where: not e.filled and is_nil(e.machine),
        order_by: e.bucket_at,
        limit: 1,
        select: e.bucket_at
    ) || DateTime.utc_now()
  end

  defp member_id(_session, true), do: @own
  defp member_id(%{kind: :worker, ticket_ref: ref}, _own), do: "worker:" <> ref
  defp member_id(%{id: id}, _own), do: "helper:" <> id

  defp blank(id, kind),
    do: %{id: id, kind: kind, name: nil, harness: nil, machine: nil, known?: true}

  defp members(sessions, member) do
    refs = for %{kind: :worker, ticket_ref: "" <> _ = ref} <- sessions, uniq: true, do: ref

    titles =
      from(w in Worker, where: one_of(w.ticket_ref, ^refs), select: {w.ticket_ref, w.title})
      |> Repo.all()
      |> Map.new()

    for s <- Enum.sort_by(sessions, & &1.inserted_at, {:desc, DateTime}),
        id = member[s.id],
        id != @own,
        uniq: true do
      {id, s.harness}
    end
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(fn {id, harness} -> %{named(id, sessions, titles) | harness: harness} end)
  end

  defp named("worker:" <> ref = id, _sessions, titles),
    do: %{blank(id, :worker) | name: titles[ref] || ref}

  defp named("helper:" <> session = id, sessions, _titles) do
    helper = Enum.find(sessions, &(&1.id == session))
    %{blank(id, :helper) | name: Helpers.title(helper) || Helpers.label(helper)}
  end

  defp lines(entries, member) do
    entries
    |> Enum.map(&{&1, usd(&1)})
    |> Enum.group_by(fn {e, usd} -> {e.session_id, e.model, assumed?(e, usd), usd == nil} end)
    |> Enum.map(fn {{session, model, assumed, unpriced?}, rows} ->
      {first, _usd} = hd(rows)

      %{
        member: member[session],
        session: session,
        harness: String.to_existing_atom(first.harness),
        model: model,
        assumed: assumed,
        usd: if(!unpriced?, do: rows |> Enum.map(&elem(&1, 1)) |> Enum.sum()),
        tokens:
          Map.new(@tokens, fn t ->
            {t, rows |> Enum.map(&Map.fetch!(elem(&1, 0), t)) |> Enum.sum()}
          end)
      }
    end)
  end

  # Only a price from the list stands on the name of a model that the program did not say itself.
  defp assumed?(entry, usd), do: entry.assumed and usd != nil and entry.reported_usd == nil

  defp usd(entry) do
    case Entries.price(entry) do
      {:ok, usd} -> usd
      :unknown -> nil
    end
  end

  defp session(s, member) do
    %{
      id: s.id,
      member: member[s.id],
      harness: s.harness,
      model: s.model,
      effort: s.effort && to_string(s.effort),
      started_at: s.started_at || s.inserted_at,
      ended_at: s.ended_at,
      machine: nil
    }
  end

  ## What the lines add up to

  @doc "The lines of one member, or all with nil."
  @spec of(t(), String.t() | nil) :: [line()]
  def of(report, nil), do: report.lines
  def of(report, member), do: Enum.filter(report.lines, &(&1.member == member))

  @doc """
  The price and the tokens of `lines`. `usd` is nil when none has a price, and `unpriced` counts
  the tokens that have none.
  """
  @spec total([line()]) :: %{
          usd: float() | nil,
          tokens: %{atom() => non_neg_integer()},
          all: non_neg_integer(),
          unpriced: non_neg_integer()
        }
  def total(lines) do
    priced = for %{usd: usd} when usd != nil <- lines, do: usd
    tokens = Map.new(@tokens, fn t -> {t, lines |> Enum.map(& &1.tokens[t]) |> Enum.sum()} end)

    %{
      usd: if(priced != [], do: Enum.sum(priced)),
      tokens: tokens,
      all: all(tokens),
      unpriced: lines |> Enum.filter(&is_nil(&1.usd)) |> Enum.map(&all(&1.tokens)) |> Enum.sum()
    }
  end

  defp all(tokens), do: tokens.input + tokens.cache_read + tokens.cache_write + tokens.output

  @doc "What each model used, the dearest first."
  @spec by_model([line()]) :: [map()]
  def by_model(lines) do
    lines
    |> Enum.group_by(&{&1.harness, &1.model})
    |> Enum.map(fn {{harness, model}, lines} ->
      assumed = Enum.any?(lines, & &1.assumed)
      Map.merge(total(lines), %{harness: harness, model: model, assumed: assumed})
    end)
    |> Enum.sort_by(&{&1.usd || 0, &1.all}, :desc)
  end

  @doc "The helpers and workers with what each used, the dearest first and the unknown last."
  @spec started(t()) :: [map()]
  def started(report) do
    lines = Enum.group_by(report.lines, & &1.member)

    for(
      %{kind: kind} = m when kind != :own <- report.members,
      do: Map.merge(m, total(lines[m.id] || []))
    )
    |> Enum.sort_by(&{&1.known?, &1.usd || 0, &1.all}, :desc)
  end

  @doc "The sessions of one member, or all with nil, with what each used, the newest first."
  @spec sessions(t(), String.t() | nil) :: [map()]
  def sessions(report, member) do
    lines = Enum.group_by(report.lines, & &1.session)

    for(
      s <- report.sessions,
      member in [nil, s.member],
      do: Map.merge(s, total(lines[s.id] || []))
    )
    |> Enum.sort_by(
      &DateTime.to_unix(&1.started_at || ~U[1970-01-01 00:00:00Z], :microsecond),
      :desc
    )
  end

  ## Over a link

  @doc """
  `report` with what `machine` answered for its members `asked`, by their keys there. One that is
  not in `answers` stays as not known.
  """
  @spec join(t(), String.t(), [%{kind: atom(), id: String.t()}], %{String.t() => t()}) :: t()
  def join(report, machine, asked, answers) do
    Enum.reduce(asked, report, fn %{kind: kind, id: id}, report ->
      key = "#{kind}:#{id}"

      case answers[key] do
        nil ->
          name = if kind == :worker, do: id

          unknown = %{
            blank(machine <> "/" <> key, kind)
            | name: name,
              machine: machine,
              known?: false
          }

          %{report | members: report.members ++ [unknown]}

        there ->
          put(report, there, machine, key, kind)
      end
    end)
  end

  defp put(report, there, machine, key, kind) do
    rename = fn
      @own -> machine <> "/" <> key
      id -> machine <> "/" <> id
    end

    [own | rest] = there.members
    own = %{own | kind: kind}

    # What it started on a third machine was not asked for, so it is not known here.
    third =
      for %{machine: third, kind: kind, id: id} <- there.away do
        %{blank("#{third}/#{kind}:#{id}", kind) | machine: third, known?: false}
      end

    here = for m <- [own | rest], do: %{m | id: rename.(m.id), machine: machine}
    # One with no use in the period is none of the others here either.
    here = Enum.filter(here, fn m -> Enum.any?(there.lines, &(rename.(&1.member) == m.id)) end)
    known = MapSet.new(report.members, & &1.id)

    if Enum.any?(here, &(&1.id in known)) do
      report
    else
      %{
        report
        | members: report.members ++ here ++ third,
          lines: report.lines ++ for(l <- there.lines, do: %{l | member: rename.(l.member)}),
          sessions:
            report.sessions ++
              for(s <- there.sessions, do: %{s | member: rename.(s.member), machine: machine}),
          exact_from: latest(report.exact_from, there.exact_from)
      }
    end
  end

  defp latest(a, b), do: [a, b] |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)

  @doc "A report as another machine sent it, or nil when it is none."
  @spec from_json(term()) :: t() | nil
  def from_json(%{"period" => period, "members" => [_ | _] = members, "lines" => lines} = json)
      when period in @periods and is_list(lines) do
    members = for %{} = m <- members, m = member_json(m), do: m
    ids = MapSet.new(members, & &1.id)

    if match?([%{id: @own} | _], members) do
      %{
        period: period,
        members: members,
        lines: for(%{} = l <- lines, l = line_json(l), l.member in ids, do: l),
        sessions:
          for(%{} = s <- list(json["sessions"]), s = session_json(s), s.member in ids, do: s),
        away: for(%{} = a <- list(json["away"]), a = away_json(a), do: a),
        exact_from: time(json["exact_from"])
      }
    end
  end

  def from_json(_none), do: nil

  defp member_json(%{"id" => "" <> _ = id, "kind" => kind} = m)
       when kind in ["own", "helper", "worker"] do
    %{
      blank(id, String.to_existing_atom(kind))
      | name: text(m["name"]),
        harness: harness(m["harness"])
    }
  end

  defp member_json(_none), do: nil

  defp line_json(%{"member" => "" <> _ = member, "session" => "" <> _ = session} = l) do
    with harness when harness != nil <- harness(l["harness"]) do
      tokens = if is_map(l["tokens"]), do: l["tokens"], else: %{}

      %{
        member: member,
        session: session,
        harness: harness,
        model: text(l["model"]),
        assumed: l["assumed"] == true,
        usd: if(is_number(l["usd"]) and l["usd"] >= 0, do: l["usd"] / 1),
        tokens: Map.new(@tokens, &{&1, count(tokens[to_string(&1)])})
      }
    end
  end

  defp line_json(_none), do: nil

  defp session_json(%{"id" => "" <> _ = id, "member" => "" <> _ = member} = s) do
    with harness when harness != nil <- harness(s["harness"]) do
      %{
        id: id,
        member: member,
        harness: harness,
        model: text(s["model"]),
        effort: text(s["effort"]),
        started_at: time(s["started_at"]),
        ended_at: time(s["ended_at"]),
        machine: nil
      }
    end
  end

  defp session_json(_none), do: nil

  defp away_json(%{"machine" => "" <> _ = machine, "kind" => kind, "id" => "" <> _ = id})
       when kind in ["helper", "worker"],
       do: %{machine: machine, kind: String.to_existing_atom(kind), id: id}

  defp away_json(_none), do: nil

  defp harness(name), do: if(name in @harnesses, do: String.to_existing_atom(name))
  defp list(value), do: if(is_list(value), do: value, else: [])
  defp text(value), do: if(is_binary(value) and value != "", do: value)
  defp count(n), do: if(is_integer(n) and n > 0, do: n, else: 0)

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _none -> nil
    end
  end

  defp time(_none), do: nil
end
