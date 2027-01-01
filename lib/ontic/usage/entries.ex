defmodule Ontic.Usage.Entries do
  @moduledoc """
  The usage of every session in quarters of an hour (ontic.usage.entries), so that a page
  adds up months without reading each turn.

  A turn counts when it ends, in the quarter it ended in, one row for each model, tier and
  prompt length it used. `turns.usage_counted` says that a turn is in here, and is written
  in the same transaction as its rows, so none counts twice and none is left out. Turns
  from before this table have no such mark. `Ontic.Usage.Filler` counts them once in the
  background through `fill/1`, and their rows say `filled`.

  The table can always be made again from the turns, so it leaves no history.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [one_of: 2]

  alias Ontic.HostCatalog
  alias Ontic.Repo
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Usage.{Entry, Prices}

  @tokens ~w(input output cache_read cache_write cache_write_5m cache_write_1h thinking)a
  @quarter 15 * 60

  @doc """
  Counts a turn of `session` that ended at `ended_at` with `usage`. Runs inside the
  transaction that marks the turn as counted.
  """
  @spec add!(Session.t(), map(), DateTime.t(), keyword()) :: :ok
  def add!(%Session{} = session, usage, ended_at, opts \\ []) do
    filled? = Keyword.get(opts, :filled, false)
    now = DateTime.utc_now()

    base = %{
      bucket_at: bucket(ended_at),
      session_id: session.id,
      harness: to_string(session.harness),
      source_session_id: session.harness_session_id,
      profile: session.profile,
      domain: session.domain && to_string(session.domain),
      # Who was signed in then is not known for an old turn.
      account_key: if(filled?, do: nil, else: account_key(session)),
      filled: filled?,
      inserted_at: now,
      updated_at: now
    }

    usage
    |> parts()
    |> Enum.with_index(fn part, n -> Map.put(part, :turns, if(n == 0, do: 1, else: 0)) end)
    |> Enum.each(fn part -> base |> Map.merge(part) |> upsert!() end)
  end

  defp upsert!(row) do
    row = Map.put(row, :id, id(row))

    Repo.insert_all(Entry, [row],
      conflict_target: :id,
      on_conflict: [
        inc: [
          {:turns, row.turns},
          {:reported_usd, row.reported_usd || 0.0} | Enum.map(@tokens, &{&1, row[&1]})
        ],
        set: [updated_at: row.updated_at]
      ]
    )
  end

  # The same use always gives the same id, whoever counts it. A row with the program's own
  # dollars never mixes with one that has none, or a sum would leave tokens out.
  defp id(row) do
    [
      row.harness,
      row.session_id,
      row.source_session_id,
      DateTime.to_unix(row.bucket_at),
      row.account_key,
      row.model,
      row.tier,
      row.band,
      row.assumed,
      row.filled,
      is_nil(row.reported_usd)
    ]
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 32)
  end

  @doc "The start of the quarter of an hour that `at` is in."
  @spec bucket(DateTime.t()) :: DateTime.t()
  def bucket(at) do
    seconds = DateTime.to_unix(at)
    %{DateTime.from_unix!(seconds - Integer.mod(seconds, @quarter)) | microsecond: {0, 6}}
  end

  # A turn that names its parts is counted by them. Another one is one part, whose model is
  # only said when one alone answered, or when the program gave the price itself.
  defp parts(%{"parts" => [_ | _] = parts}), do: Enum.map(parts, &part/1)

  defp parts(usage) do
    case part(usage) do
      %{reported_usd: nil} = part when is_map_key(usage, "models") -> [%{part | model: nil}]
      part -> if Enum.any?(@tokens, &(part[&1] > 0)) or part.reported_usd, do: [part], else: []
    end
  end

  defp part(usage) do
    counts = Map.new(@tokens, &{&1, count(usage[to_string(&1)])})
    cost = usage["cost_usd"]

    Map.merge(counts, %{
      model: text(usage["model"]),
      tier: text(usage["service_tier"]),
      band: text(usage["band"]),
      assumed: usage["model_confirmed"] != true,
      reported_usd: if(is_number(cost), do: cost / 1)
    })
  end

  defp count(n) when is_number(n) and n > 0, do: round(n)
  defp count(_none), do: 0

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_none), do: nil

  defp account_key(session) do
    case HostCatalog.account(HostCatalog.snapshot(), session.harness, session.profile) do
      %{key: key} -> key
      _unknown -> nil
    end
  end

  @doc """
  The API price of an entry: what the program reported, else the list price of its tokens,
  or `:unknown`.
  """
  @spec price(Entry.t()) :: {:ok, float()} | :unknown
  def price(%Entry{reported_usd: usd}) when is_number(usd), do: {:ok, usd}

  def price(%Entry{} = entry),
    do: Prices.price(entry.model, Map.from_struct(entry), DateTime.to_date(entry.bucket_at))

  @doc "Every entry of `sessions`, for a sum by time."
  @spec of([Ecto.UUID.t()]) :: [Entry.t()]
  def of(sessions), do: Repo.all(from e in Entry, where: one_of(e.session_id, ^sessions))

  @doc "The tokens of an entry."
  @spec tokens(Entry.t()) :: non_neg_integer()
  def tokens(entry), do: entry.input + entry.cache_read + entry.cache_write + entry.output

  @doc """
  What `sessions` used since `since`, or ever with nil, added up by the database: an entry for
  each session with all that changes its price. `price/1` of these is what the single ones cost
  together, and `bucket_at` is the first of them.
  """
  @spec sums([Ecto.UUID.t()], DateTime.t() | nil) :: [Entry.t()]
  def sums(sessions, since \\ nil) do
    from(e in Entry, where: one_of(e.session_id, ^sessions)) |> between(since, nil) |> add_up()
  end

  @doc """
  The entries of every machine from `from` up to `to`, each nil for no end, as a query. `only` is
  one domain, or :all.
  """
  @spec during(DateTime.t() | nil, DateTime.t() | nil, :all | :work | :personal) :: Ecto.Query.t()
  def during(from, to, :all), do: between(Entry, from, to)

  def during(from, to, only),
    do: Entry |> between(from, to) |> where([e], e.domain == ^Atom.to_string(only))

  @doc """
  What `sums/2` does, for the entries of a query. With `:day` each day (UTC) has its own, and
  `bucket_at` says which.
  """
  @spec add_up(Ecto.Queryable.t(), :day | nil) :: [Entry.t()]
  def add_up(used, by \\ nil) do
    days = for day <- Prices.changes(), do: DateTime.new!(day, ~T[00:00:00])

    for {from, to} <- Enum.zip([nil | days], days ++ [nil]),
        entry <- used |> between(from, to) |> added_up() |> each(by) |> Repo.all(),
        do: entry
  end

  defp each(sums, nil), do: sums
  defp each(sums, :day), do: from(e in sums, group_by: fragment("date(?)", e.bucket_at))

  defp between(query, from, to) do
    query = if from, do: where(query, [e], e.bucket_at >= ^from), else: query
    if to, do: where(query, [e], e.bucket_at < ^to), else: query
  end

  # A cache write can be the one thing of an entry that has no price, so those stand apart.
  defp added_up(query) do
    from e in query,
      group_by: [
        e.session_id,
        e.machine,
        e.linked_session_id,
        e.profile,
        e.domain,
        e.account_key,
        e.harness,
        e.model,
        e.tier,
        e.band,
        e.assumed,
        e.filled,
        is_nil(e.reported_usd),
        e.cache_write > 0,
        e.cache_write > e.cache_write_5m + e.cache_write_1h
      ],
      select: %Entry{
        session_id: e.session_id,
        machine: e.machine,
        linked_session_id: e.linked_session_id,
        profile: e.profile,
        domain: e.domain,
        account_key: e.account_key,
        harness: e.harness,
        model: e.model,
        tier: e.tier,
        band: e.band,
        assumed: e.assumed,
        filled: e.filled,
        bucket_at: min(e.bucket_at),
        reported_usd: sum(e.reported_usd),
        turns: type(sum(e.turns), :integer),
        input: type(sum(e.input), :integer),
        output: type(sum(e.output), :integer),
        cache_read: type(sum(e.cache_read), :integer),
        cache_write: type(sum(e.cache_write), :integer),
        cache_write_5m: type(sum(e.cache_write_5m), :integer),
        cache_write_1h: type(sum(e.cache_write_1h), :integer),
        thinking: type(sum(e.thinking), :integer)
      }
  end

  @doc """
  Counts up to `limit` of the turns that ended before this table was there, and answers how
  many it took. It goes on from wherever it stopped, also beside turns that end meanwhile.
  """
  @spec fill(pos_integer()) :: non_neg_integer()
  def fill(limit \\ 200) do
    {:ok, n} =
      Repo.transaction(fn ->
        next =
          from t in Turn,
            where: is_nil(t.usage_counted) and not is_nil(t.ended_at),
            order_by: t.ended_at,
            limit: ^limit,
            select: t.id

        # The turns are read after they are marked, so two that fill at once share none.
        {n, turns} =
          Repo.update_all(
            from(t in Turn,
              where: t.id in subquery(next) and is_nil(t.usage_counted),
              select: map(t, [:session_id, :usage, :ended_at])
            ),
            set: [usage_counted: "filled"]
          )

        ids = turns |> Enum.map(& &1.session_id) |> Enum.uniq()
        sessions = Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})

        for %{usage: %{} = usage} = turn <- turns,
            session = sessions[turn.session_id],
            do: add!(session, usage, turn.ended_at, filled: true)

        n
      end)

    n
  end

  @doc "Takes out what `fill/1` counted, so that it counts those turns again."
  @spec unfill!() :: :ok
  def unfill! do
    {:ok, _} =
      Repo.transaction(fn ->
        Repo.delete_all(from e in Entry, where: e.filled and is_nil(e.machine))

        Repo.update_all(from(t in Turn, where: t.usage_counted == "filled"),
          set: [usage_counted: nil]
        )
      end)

    :ok
  end
end
