defmodule Ontic.Fleet.Copies.Room do
  @moduledoc """
  Whether this machine has room for more files of a temporary one
  (ontic.platform.copy_files_run). Under 15 GB free on the disk of the copies it takes none,
  and goes on once 18 GB are free, so that a disk around the limit does not stop and start.

  The owner hears of it once. The notice is also what says that it stopped, as with
  `Ontic.Ops.DiskWatch`, so it holds across a restart.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Paths, Pending, Repo}
  alias Ontic.Ops.Capacity.Readings
  alias Ontic.Pending.Item

  @stop 15_000_000_000
  @go_on 18_000_000_000
  @timeout to_timeout(second: 5)
  @actor {:system, :runtime}

  @doc "Whether there is room. A reading that fails stops nothing."
  @spec left?() :: boolean()
  def left? do
    free = free()
    told = told()

    cond do
      free == nil ->
        told == []

      free < @stop ->
        if told == [], do: tell(free)
        false

      free < @go_on ->
        told == []

      true ->
        if told != [], do: over(told)
        true
    end
  end

  @doc "How many bytes are free on the disk of Ontic's state folder, or nil."
  @spec free() :: non_neg_integer() | nil
  def free, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :free, &read/0).()

  defp read, do: [Paths.state_dir()] |> Readings.df(@timeout) |> Readings.parse_df()

  # The notice that it stopped, until it went on.
  defp told do
    Repo.all(
      from i in Item,
        where: i.kind == :report and i.refs["about"] == "copies_paused" and is_nil(i.refs["over"])
    )
  end

  defp tell(free) do
    {:ok, _item} =
      Ledger.transact(@actor, "Copying files paused", fn _change ->
        {:ok,
         Pending.open!(@actor, %{
           kind: :report,
           summary:
             "Ontic stopped copying conversations from your temporary machines, since this " <>
               "machine has only #{div(free, 1_000_000_000)} GB free. It still copies what each " <>
               "turn used, and goes on by itself once 18 GB are free.",
           refs: %{"about" => "copies_paused", "free" => free}
         })}
      end)
  end

  defp over(items) do
    {:ok, _count} =
      Ledger.transact(@actor, "Copying files goes on", fn _change ->
        for item <- items do
          item |> Ecto.Changeset.change(refs: Map.put(item.refs, "over", true)) |> Repo.update!()
        end

        {:ok, length(items)}
      end)
  end
end
