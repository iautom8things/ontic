defmodule Ontic.Fleet.Copies.KeptCheck do
  @moduledoc """
  What this machine has of a temporary one, for the check there (ontic.platform.copy_check).
  It reads each copy again, from the disk, and says by key and sha256 which ones are whole. One
  that is damaged or missing is not named, and comes once more.

  The other machine says after which key to go on, so nothing is kept here, and a run ends when
  its time is over.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Files, Kept, KeptFile, Own, Pull, Receipts}
  alias Ontic.Repo

  @rows 200

  @doc """
  Goes on with the check of `machine`, if there is one, until the time `until`. First it says which
  projects, agents and eval suites this machine has (`Ontic.Fleet.Copies.Own`), and how far its use
  is here (`Ontic.Usage.Linked.read_to/1`), unless that could not be read.
  """
  @spec run(String.t(), integer(), map() | nil) ::
          {:ok, :done | :more} | {:error, :skipped | String.t()}
  def run(machine, until, used \\ nil) do
    said = %{has: machine |> Pull.domains() |> Own.here()}
    say(machine, if(used, do: Map.put(said, :usage, used), else: said), until)
  end

  defp say(machine, said, until) do
    case Pull.ask(machine, "check", said) do
      {:ok, %{"check" => nil}} ->
        {:ok, :done}

      {:ok, %{"check" => id, "after" => last}} when is_binary(id) ->
        if now() < until,
          do: say(machine, Map.put(part(machine, last, until), :check, id), until),
          else: {:ok, :more}

      {:ok, _other} ->
        {:error, "#{machine} sent an answer Ontic could not read."}

      {:error, why} ->
        {:error, why}
    end
  end

  # The copies after the key `last`, as many as there is time for, and at least one.
  defp part(machine, last, until) do
    rows = rows(machine, last)

    {whole, last} =
      Enum.reduce_while(rows, {[], last}, fn row, {whole, _last} ->
        whole = if whole?(row), do: [named(row) | whole], else: whole
        {if(now() < until, do: :cont, else: :halt), {whole, [row.kind, row.key]}}
      end)

    done? =
      length(rows) < @rows and (rows == [] or last == [List.last(rows).kind, List.last(rows).key])

    # In the order read, so that of several copies of one file the newest counts.
    %{rows: Enum.reverse(whole), after: last, done: done?}
  end

  defp rows(machine, last) do
    query =
      from k in Kept, where: k.machine == ^machine, order_by: [k.kind, k.key], limit: @rows

    case last do
      [kind, key] ->
        Repo.all(from k in query, where: k.kind > ^kind or (k.kind == ^kind and k.key > ^key))

      nil ->
        Repo.all(query)
    end
  end

  defp named(row),
    do: %{kind: row.kind, key: row.key |> String.split("#") |> hd(), sha256: row.sha256}

  defp whole?(%{kind: kind} = row) do
    if kind in Files.kinds(),
      do: KeptFile.whole?(row.machine, kind, row.key),
      else: Receipts.sha(row.body) == row.sha256
  end

  defp now, do: System.monotonic_time(:millisecond)
end
