defmodule Ontic.Fleet.Copies.Retire do
  @moduledoc """
  The end of a temporary machine, on the machine that keeps its copies
  (ontic.platform.copy_retire). The owner's tap asks that machine first
  (`OnticWeb.LinkedTeardown`), and it answers retired only when nothing would be lost that the
  owner did not agree to. Then `keep/2` writes it here and switches the link off. Nothing is
  deleted on either side.

  Switching the link on again undoes it. The next run with that machine tells it so (`undo/1`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Links
  alias Ontic.Projects.Instance
  alias Ontic.Repo
  alias OnticWeb.LinkedTeardown

  @doc "Writes that `machine` is retired and switches its link off: both or none. Once is enough."
  @spec keep(String.t(), DateTime.t()) :: :ok | {:error, String.t()}
  def keep(machine, at) do
    done =
      Repo.transaction(fn ->
        {count, _rows} = Repo.update_all(row(machine), set: [retired_at: at])

        with 1 <- count, :ok <- Links.switch_off(machine) do
          :ok
        else
          0 -> Repo.rollback("This machine has no link to #{machine}.")
          {:error, why} -> Repo.rollback(why)
        end
      end)

    with {:ok, :ok} <- done, do: Links.reconnect(machine)
  end

  @doc "When `machine` was retired, or nil, also when its link was switched on again."
  @spec at(String.t()) :: DateTime.t() | nil
  def at(machine), do: if(not Links.on?(machine), do: written(machine))

  @doc "Tells a machine whose link is on again that it is not retired. A later run tries again."
  @spec undo(String.t()) :: :ok
  def undo(machine) do
    # The entry and not what is connected, since `keep/2` writes it together with the record.
    with %DateTime{} <- written(machine),
         true <- Links.on?(machine),
         {:ok, %{state: :off}} <- LinkedTeardown.ask(machine, %{"set" => "stop"}) do
      Repo.update_all(row(machine), set: [retired_at: nil])
    end

    :ok
  end

  defp written(machine), do: Repo.one(from i in row(machine), select: i.retired_at)
  defp row(machine), do: from(i in Instance, where: i.name == ^machine and not i.self)
end
