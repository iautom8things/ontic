defmodule Ontic.Fleet.Copies.ArtifactFiles do
  @moduledoc """
  The local files that threads of this temporary machine made as artifacts, for the one that
  keeps its copies: the pages and pictures that `Ontic.Artifacts` opens from the disk.

  An agent writes the same page again and again, so the key names the content too:
  `artifact:NODE:SHA256`. Each content that was there at a look goes once, and nothing takes the
  place of an older one. The receipt under `artifact:NODE` holds what the last look found: the
  sha256, or why the file is not copied. It can be `gone`, `large` (over 32 MiB) or `closed`, for
  a place that can hold credentials, a personal file of a work thread and what is no page or
  picture. The node is looked at again once a turn made the artifact again.
  """
  @behaviour Ontic.Fleet.Copies.Files

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Files, Inventory, Pieces, Receipt, Receipts}
  alias Ontic.{Artifacts, Messages, Repo}
  alias Ontic.Ontology.Node
  alias Ontic.Ops.Disk
  alias Ontic.Tools.Thread

  @kind "artifact"
  @key ~r/\Aartifact:([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}):([a-f0-9]{64})\z/

  @impl true
  def kind, do: @kind

  @impl true
  def key?(key), do: Regex.match?(@key, key)

  @impl true
  def find(key, domains) do
    [_all, id, sha] = Regex.run(@key, key)

    with %Node{kind_key: "artifact"} = node <- Repo.get(Node, id),
         {:open, true} <- {:open, node.domain in domains},
         {:ok, path, ^sha} <- content(node) do
      {:ok, %{path: path, domain: node.domain}}
    else
      {:open, false} -> {:error, :closed}
      _gone_or_changed -> {:error, :gone}
    end
  end

  @doc "The artifact whose content has no receipt, the one made last first."
  @impl true
  def next(ask) do
    ask
    |> changed()
    |> Enum.find_value(fn node ->
      cond do
        Files.late?(ask) -> :late
        key = waits(ask, node) -> if(key not in ask.skip, do: key)
        true -> nil
      end
    end)
  end

  # Those that a turn made again after the last look.
  defp changed(%{keeper: keeper, domains: domains}) do
    Repo.all(
      from n in Node,
        left_join: r in Receipt,
        on:
          r.keeper == ^keeper and r.kind == @kind and
            r.key == fragment("'artifact:' || CAST(? AS TEXT)", n.id),
        where: n.kind_key == "artifact" and n.domain in ^domains,
        where: is_nil(r.at) or n.updated_at > r.at,
        order_by: [desc: n.updated_at]
    )
    |> Enum.filter(&match?(%{props: %{"path" => "/" <> _}}, &1))
  end

  defp waits(%{keeper: keeper}, node) do
    at = Receipts.looked_at()

    {found, key} =
      case content(node) do
        {:ok, _path, sha} -> {sha, "artifact:#{node.id}:#{sha}"}
        {:error, why} -> {to_string(why), nil}
      end

    if key && !Receipts.kept?(keeper, @kind, key) do
      key
    else
      Receipts.looked(keeper, @kind, "artifact:#{node.id}", found, at)
      nil
    end
  end

  @doc """
  Every artifact that lies on the disk here, also those that no turn made again: a file can be
  written without a word to Ontic. The key is `artifact:NODE`, and `key/2` adds the content.
  """
  @spec all() :: [Inventory.item()]
  def all do
    nodes =
      Repo.all(from n in Node, where: n.kind_key == "artifact" and not is_nil(n.domain))

    for %Node{id: id, domain: domain, props: %{"path" => "/" <> _ = path}} <- nodes do
      key = "artifact:#{id}"

      case place(path, domain) do
        {:ok, real} -> Inventory.up_to(Files.most_bytes(), Inventory.file(key, real, domain))
        {:error, :closed} -> Inventory.missed(key, path, :closed)
        {:error, _unreadable} -> Inventory.missed(key, path, :gone)
      end
    end
  end

  @doc "The key of `key` with the content `bytes`."
  @spec key(String.t(), binary()) :: String.t()
  def key(key, bytes), do: key <> ":" <> Pieces.sha(bytes)

  # What the file holds now. It is read whole, so that the sha256 is of one state of it.
  defp content(%Node{props: %{"path" => path}, domain: domain}) do
    with {:ok, real} <- place(path, domain),
         {:ok, bytes} <- Disk.read_bounded(real, Files.most_bytes()) do
      {:ok, real, Pieces.sha(bytes)}
    else
      {:error, :closed} -> {:error, :closed}
      {:error, :too_large} -> {:error, :large}
      {:error, _unreadable} -> {:error, :gone}
    end
  end

  defp content(_node), do: {:error, :gone}

  # Where the file really lies, when it may be copied.
  defp place(path, domain) do
    with true <- Artifacts.opens?(path) || {:error, :closed},
         {:ok, real} <- Disk.realpath(path),
         true <- (open?(path, domain) and open?(real, domain)) || {:error, :closed},
         do: {:ok, real}
  end

  defp open?(path, domain),
    do: not Thread.secret?(path) and not Messages.Files.personal?(path, {:agent, domain})
end
