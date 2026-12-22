defmodule Ontic.Bw.Identity do
  @moduledoc "A local board follows its Git common directory and Beadwork history."
  use Ontic, :schema

  alias Ontic.{Instances, Repo}

  schema "board_identities" do
    field :instance_id, Ecto.UUID
    field :common_dir, :string
    field :fingerprint, :string
  end

  def common_dir(board) do
    case Ontic.Bw.Boards.git_common_dir(board) do
      {:ok, dir} ->
        case Ontic.Ops.Disk.realpath(dir) do
          {:ok, real} -> real
          _ -> dir
        end

      _ ->
        Path.join(Path.expand(board), ".git")
    end
  end

  # The first digest lets discovery exclude unrelated checkouts without
  # reading their refs. Only the full key identifies a board across hosts.
  def peer_key(nil), do: nil

  def peer_key(%__MODULE__{common_dir: dir, fingerprint: fingerprint}) do
    [_, _, roots] = String.split(fingerprint, ":", parts: 3)

    case Ontic.Repos.GitMeta.remote_key(dir) do
      {:ok, origin} -> board_key(dir, origin, roots)
      {:error, _} -> nil
    end
  end

  def peer_key(board) do
    with {:ok, dir, origin} <- Ontic.Repos.GitMeta.board_origin(board),
         {:ok, roots} <- history_roots(board) do
      board_key(dir, origin, roots)
    else
      _ -> nil
    end
  end

  defp board_key(dir, origin, roots), do: repository_digest(dir, origin) <> "." <> digest(roots)

  defp repository_digest(dir, nil),
    do: digest("path:" <> Path.relative_to(Path.dirname(dir), Ontic.Paths.home()))

  defp repository_digest(_dir, key), do: digest("repo:" <> key)

  defp digest(value), do: :crypto.hash(:sha256, value) |> Base.url_encode64(padding: false)

  def peer_candidate(board, key) when is_nil(key) or is_binary(key) do
    case Ontic.Repos.GitMeta.board_origin(board) do
      {:ok, dir, origin} ->
        is_nil(key) or String.starts_with?(key, repository_digest(dir, origin) <> ".")

      state when state in [:missing, :no_git] ->
        false

      {:error, _} = error ->
        error
    end
  end

  def peer_candidate(_, _), do: {:error, :invalid_board_key}

  defp history_roots(board) do
    case Ontic.Bw.Provision.git(board, ["rev-list", "--max-parents=0", "refs/heads/beadwork"]) do
      {:ok, commits} when commits != "" ->
        {:ok, commits |> String.split() |> Enum.sort() |> Enum.join(",")}

      _ ->
        {:error, :unreadable_history}
    end
  end

  # A replacement can occupy the same path. The directory identifies the local
  # checkout even when two repositories start with the same empty commit.
  def identify(board) do
    with {:ok, identity, _roots} <- identify_at(board, common_dir(board)), do: {:ok, identity}
  end

  def identify_dir(board, dir) do
    with {:ok, identity, _roots} <- identify_at(board, dir), do: {:ok, identity}
  end

  def for_start(board, expected) do
    with {:ok, dir, origin} <- Ontic.Repos.GitMeta.board_origin(board),
         {:ok, identity, roots} <- identify_at(board, dir),
         current = board_key(dir, origin, roots),
         true <- is_nil(expected) or current == expected do
      {:ok, identity, current}
    else
      _ -> {:error, "The selected board has changed. Look up the ticket again."}
    end
  end

  defp identify_at(board, dir) do
    with {:ok, stat} <- Ontic.Ops.Disk.stat(dir),
         {:ok, roots} <- history_roots(board) do
      fingerprint = "#{stat.major_device}:#{stat.inode}:#{roots}"

      {:ok,
       %__MODULE__{instance_id: Instances.local!().id, common_dir: dir, fingerprint: fingerprint},
       roots}
    else
      _ -> {:error, "Could not verify the Beadwork repository."}
    end
  end

  def ensure!(board) when is_binary(board) do
    {:ok, identity} = identify(board)
    ensure!(identity)
  end

  def ensure!(%__MODULE__{} = identity) do
    attrs = Map.take(identity, [:instance_id, :common_dir, :fingerprint])

    case Repo.get_by(__MODULE__, attrs) do
      nil ->
        Repo.insert!(identity, on_conflict: :nothing)
        Repo.get_by!(__MODULE__, attrs)

      existing ->
        existing
    end
  end

  def locator(%__MODULE__{} = identity, board, id) do
    %{
      "instance_id" => identity.instance_id,
      "board_uuid" => identity.id,
      "board" => board,
      "id" => id
    }
  end

  def matches?(%{"instance_id" => instance, "board_uuid" => uuid}, board) do
    with {:ok, ^uuid} <- Ontic.UUID.cast_text(uuid),
         %{instance_id: ^instance} = saved <- Repo.get(__MODULE__, uuid),
         {:ok, %{instance_id: ^instance} = current} <- identify(board) do
      same_board?(saved, current)
    else
      _ -> false
    end
  end

  def matches?(locator, _board),
    do: not (Map.has_key?(locator, "instance_id") or Map.has_key?(locator, "board_uuid"))

  def matches?(%{"instance_id" => instance, "board_uuid" => uuid}, board, dir) do
    with {:ok, ^uuid} <- Ontic.UUID.cast_text(uuid),
         %{instance_id: ^instance} = saved <- Repo.get(__MODULE__, uuid),
         {:ok, %{instance_id: ^instance} = current, _roots} <- identify_at(board, dir) do
      same_board?(saved, current)
    else
      _ -> false
    end
  end

  def matches?(locator, _board, _dir),
    do: not (Map.has_key?(locator, "instance_id") or Map.has_key?(locator, "board_uuid"))

  defp same_board?(saved, current),
    do: saved.common_dir == current.common_dir and saved.fingerprint == current.fingerprint
end
