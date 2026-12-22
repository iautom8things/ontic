defmodule Ontic.Bw.TicketKey do
  @moduledoc """
  A durable one-to-one mapping from a board ticket to its worker handle.
  Sessions, queued work, artifact threads and watches all use that handle.
  Never recycle one, even after a board leaves the configured list.
  """
  use Ontic, :schema
  import Ecto.Query, only: [from: 2]

  alias Ontic.Bw.Identity
  alias Ontic.Repo
  alias Ontic.Workers.Worker

  schema "bw_ticket_keys" do
    field :instance_id, Ecto.UUID
    field :board_uuid, Ecto.UUID
    field :ticket_id, :string
    field :worker_ref, :string
  end

  def worker(board, id) do
    case Identity.identify(board) do
      {:ok, identity} -> worker(board, id, identity)
      {:error, _} -> nil
    end
  end

  def worker(board, id, %Identity{} = identity) do
    Repo.one(
      from w in Worker,
        join: k in subquery(keys_for(identity)),
        on: w.ticket_key_id == k.id,
        where: k.ticket_id == ^id
    ) ||
      Repo.one(
        from w in Worker,
          where: is_nil(w.ticket_key_id) and w.board == ^board and w.ticket_ref == ^id
      )
  end

  defp keys_for(identity) do
    from k in __MODULE__,
      join: b in Identity,
      on: b.id == k.board_uuid,
      where:
        k.instance_id == ^identity.instance_id and b.common_dir == ^identity.common_dir and
          b.fingerprint == ^identity.fingerprint
  end

  def claim!(board, id, explicit?) do
    identity = Identity.ensure!(board)
    attrs = [instance_id: identity.instance_id, board_uuid: identity.id, ticket_id: id]

    {:ok, key} =
      Repo.transaction(fn ->
        Repo.advisory_lock!("ontic_workers")

        Repo.get_by(__MODULE__, attrs) ||
          Repo.insert!(
            struct!(__MODULE__, [worker_ref: handle(identity, id, explicit?)] ++ attrs)
          )
      end)

    key
  end

  defp handle(identity, id, explicit?) do
    legacy = Repo.get_by(Worker, ticket_ref: id)

    cond do
      Repo.get_by(__MODULE__, worker_ref: id) -> qualified(id)
      legacy && legacy.board && Identity.common_dir(legacy.board) == identity.common_dir -> id
      legacy || explicit? -> qualified(id)
      true -> id
    end
  end

  defp qualified(id), do: String.slice(id, 0, 26) <> "-" <> Ecto.UUID.generate()

  @doc "Publish the claimed history without running Git for every worker in a snapshot."
  def peer_keys([]), do: %{}

  def peer_keys(ids) do
    claims =
      Repo.all(
        from k in __MODULE__,
          join: b in Identity,
          on: b.id == k.board_uuid,
          where: k.id in ^ids,
          select: {k.id, b}
      )

    keys =
      claims
      |> Enum.uniq_by(fn {_, board} -> board.id end)
      |> Map.new(fn {_, board} -> {board.id, Identity.peer_key(board)} end)

    Map.new(claims, fn {id, board} -> {id, Map.fetch!(keys, board.id)} end)
  end

  @doc "Verify a page of worker cards with one history read per distinct board."
  def current_ids(workers) do
    workers
    |> Enum.filter(&(&1.board && &1.ticket_key_id))
    |> Enum.group_by(& &1.board, & &1.ticket_key_id)
    |> current_board_ids()
  end

  defp current_board_ids(groups) when map_size(groups) == 0, do: MapSet.new()

  defp current_board_ids(groups) do
    entries = MapSet.new(Ontic.Bw.Boards.entries(), & &1.path)

    groups
    |> Enum.flat_map(fn {board, ids} ->
      with true <- is_binary(board) and MapSet.member?(entries, Path.expand(board)),
           {:ok, dir, _origin} <- Ontic.Repos.GitMeta.board_origin(board),
           true <- Ontic.Git.Refs.has_beadwork?(dir) == true,
           {:ok, identity} <- Identity.identify_dir(board, dir) do
        Repo.all(from k in keys_for(identity), where: k.id in ^ids, select: k.id)
      else
        _ -> []
      end
    end)
    |> MapSet.new()
  end

  def current?(%Worker{board: "/" <> _ = board} = worker) do
    with true <- listed_entry?(board),
         {:ok, dir, _origin} <- Ontic.Repos.GitMeta.board_origin(board),
         true <- Ontic.Git.Refs.has_beadwork?(dir) == true do
      matches_key?(worker.ticket_key_id, board, dir)
    else
      _ -> false
    end
  end

  def current?(%Worker{}), do: false

  defp listed_entry?(board) do
    expanded = Path.expand(board)
    Enum.any?(Ontic.Bw.Boards.entries(), &(&1.path == expanded))
  end

  # Previous releases saved only the board path.
  defp matches_key?(nil, board, dir), do: match?({:ok, _}, Identity.identify_dir(board, dir))

  defp matches_key?(id, board, dir) do
    key = Repo.get!(__MODULE__, id)

    Identity.matches?(
      %{"instance_id" => key.instance_id, "board_uuid" => key.board_uuid},
      board,
      dir
    )
  end
end
