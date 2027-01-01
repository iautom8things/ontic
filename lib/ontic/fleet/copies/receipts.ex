defmodule Ontic.Fleet.Copies.Receipts do
  @moduledoc """
  The side of a temporary machine (ontic.platform.copy_receipts): which records the machine
  that keeps its copies has not confirmed, and the receipts of those it has.

  A record waits while no receipt names its version, so a change makes it wait again. No
  position is kept that could pass over one.
  """
  import Ecto.Query, only: [from: 2, subquery: 1]

  alias Ontic.Fleet.Copies.Receipt
  alias Ontic.Fleet.Served
  alias Ontic.Repo

  @most 200
  @most_bytes 4_000_000
  # A program can write a little more after its turn ended.
  @late_s 60

  @typedoc "A record on its way. `sha256` is of `body`, its JSON text."
  @type row :: %{
          kind: String.t(),
          key: String.t(),
          version: String.t(),
          domain: Served.domain(),
          sha256: String.t(),
          body: String.t()
        }

  @doc "The kinds of record that are copied, by name."
  @spec kinds() :: %{String.t() => module()}
  def kinds do
    for kind <- Keyword.get(Ontic.Env.get(Ontic.Fleet.Copies, []), :kinds, []),
        into: %{},
        do: {kind.name(), kind}
  end

  @doc """
  The next records of `domains` and of the kinds named `names` that wait for a receipt of
  `keeper`: at most #{@most} of one kind and 4 MB, and a larger one alone.
  """
  @spec waiting(String.t(), [Served.domain()], [String.t()]) :: [row()]
  def waiting(keeper, domains, names) do
    for({name, kind} <- kinds(), name in names, domain <- domains, do: {name, kind, domain})
    |> Enum.find_value([], fn {name, kind, domain} ->
      case kind |> unconfirmed(domain, keeper) |> Repo.all() do
        [] -> nil
        rows -> rows |> filled(name, kind, domain) |> first_bytes() |> some()
      end
    end)
  end

  @doc "How many records of `domains` wait for a receipt of `keeper`."
  @spec count(String.t(), [Served.domain()]) :: non_neg_integer()
  def count(keeper, domains) do
    Enum.sum(
      for {_name, kind} <- kinds(), domain <- domains do
        query = kind |> unconfirmed(domain, keeper) |> Ecto.Query.exclude(:limit)
        Repo.aggregate(subquery(query), :count)
      end
    )
  end

  @doc "How many records of `domain` there are, with a receipt or without."
  @spec all(Served.domain()) :: non_neg_integer()
  def all(domain) do
    Enum.sum(
      for {_name, kind} <- kinds(), do: Repo.aggregate(subquery(kind.rows(domain)), :count)
    )
  end

  @doc """
  Keeps the receipts of `keeper`, each with `kind`, `key`, `version` and `sha256`. One for a
  record that is not here in `domains` counts for nothing. Answers how many it kept.
  """
  @spec confirm(String.t(), [Served.domain()], [map()]) :: non_neg_integer()
  def confirm(keeper, domains, receipts) do
    now = DateTime.utc_now()

    entries =
      for {name, mine} <- Enum.group_by(receipts, & &1.kind),
          kind = kinds()[name],
          known = known(kind, domains, Enum.map(mine, & &1.key)),
          receipt <- mine,
          receipt.key in known,
          do: Map.merge(receipt, %{keeper: keeper, at: now})

    {count, _rows} =
      Repo.insert_all(Receipt, Enum.uniq_by(entries, &{&1.kind, &1.key}),
        on_conflict: {:replace, [:version, :sha256, :at]},
        conflict_target: [:keeper, :kind, :key]
      )

    count
  end

  @doc "The time for a look at a file that is made now."
  @spec looked_at() :: DateTime.t()
  def looked_at, do: DateTime.add(DateTime.utc_now(), -@late_s)

  @doc "Keeps the receipt of `keeper` for the file `key` in `version`, as it was at `at`."
  @spec keep(String.t(), String.t(), String.t(), String.t(), String.t(), DateTime.t()) :: :ok
  def keep(keeper, kind, key, version, sha, at),
    do: put(%Receipt{keeper: keeper, kind: kind, key: key, version: version, sha256: sha, at: at})

  @doc """
  Notes a look at the file `key` that found nothing to copy, so that it is not looked at again
  before something changed. The receipt of a copy keeps what it says.
  """
  @spec looked(String.t(), String.t(), String.t(), String.t(), DateTime.t()) :: :ok
  def looked(keeper, kind, key, version, at) do
    copied = from r in Receipt, where: r.keeper == ^keeper and r.kind == ^kind and r.key == ^key

    case Repo.update_all(from(r in copied, where: r.sha256 != ""), set: [at: at]) do
      {0, _none} -> keep(keeper, kind, key, version, "", at)
      {_one, _none} -> :ok
    end
  end

  @doc """
  Forgets the receipts of `keeper` for records that it does not have as they say, by what it
  read now (`has`, a sha256 by kind and key). They wait again then.
  """
  @spec forget_missing(String.t(), %{{String.t(), String.t()} => String.t()}) :: :ok
  def forget_missing(keeper, has) do
    kinds = Map.keys(kinds())

    gone =
      from(r in Receipt,
        where: r.keeper == ^keeper and r.kind in ^kinds,
        select: {r.kind, r.key, r.sha256}
      )
      |> Repo.all()
      |> Enum.reject(fn {kind, key, sha} -> has[{kind, key}] == sha end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    for {kind, keys} <- gone, some <- Enum.chunk_every(keys, 500) do
      Repo.delete_all(
        from r in Receipt, where: r.keeper == ^keeper and r.kind == ^kind and r.key in ^some
      )
    end

    :ok
  end

  @doc "Notes a look at the files `keys`, which have receipts and did not change."
  @spec looked_all(String.t(), String.t(), [String.t()], DateTime.t()) :: :ok
  def looked_all(keeper, kind, keys, at) do
    for some <- Enum.chunk_every(keys, 500) do
      Repo.update_all(
        from(r in Receipt, where: r.keeper == ^keeper and r.kind == ^kind and r.key in ^some),
        set: [at: at]
      )
    end

    :ok
  end

  @doc "Whether `keeper` has the file `key`."
  @spec kept?(String.t(), String.t(), String.t()) :: boolean()
  def kept?(keeper, kind, key) do
    Repo.exists?(
      from r in Receipt,
        where: r.keeper == ^keeper and r.kind == ^kind and r.key == ^key and r.sha256 != ""
    )
  end

  defp put(receipt) do
    Repo.insert!(receipt,
      on_conflict: {:replace, [:version, :sha256, :at]},
      conflict_target: [:keeper, :kind, :key]
    )

    :ok
  end

  @doc "The sha256 of `text`, as both machines write it."
  @spec sha(String.t()) :: String.t()
  def sha(text), do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)

  @spec unconfirmed(module(), Served.domain(), String.t()) :: Ecto.Query.t()
  defp unconfirmed(kind, domain, keeper) do
    from row in subquery(kind.rows(domain)),
      left_join: receipt in Receipt,
      on:
        receipt.keeper == ^keeper and receipt.kind == ^kind.name() and receipt.key == row.key and
          receipt.version == row.version,
      where: is_nil(receipt.key),
      order_by: row.key,
      limit: @most,
      select: %{key: row.key, version: row.version}
  end

  defp known(kind, domains, keys) do
    for domain <- domains,
        key <-
          Repo.all(
            from row in subquery(kind.rows(domain)), where: row.key in ^keys, select: row.key
          ),
        into: MapSet.new(),
        do: key
  end

  # The text is read after the version. When the record changes in between, the receipt names the
  # older version, and it goes again.
  defp filled(rows, name, kind, domain) do
    bodies = kind.bodies(Enum.map(rows, & &1.key))

    for %{key: key, version: version} <- rows, body = bodies[key] do
      text = Jason.encode!(body)
      %{kind: name, key: key, version: version, domain: domain, sha256: sha(text), body: text}
    end
  end

  defp first_bytes(rows) do
    rows
    |> Enum.reduce_while({[], 0}, fn row, {taken, bytes} ->
      bytes = bytes + byte_size(row.body)

      if taken != [] and bytes > @most_bytes,
        do: {:halt, {taken, bytes}},
        else: {:cont, {[row | taken], bytes}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp some([]), do: nil
  defp some(rows), do: rows
end
