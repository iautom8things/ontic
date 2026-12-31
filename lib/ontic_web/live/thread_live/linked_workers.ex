defmodule OnticWeb.ThreadLive.LinkedWorkers do
  @moduledoc """
  The workers that a thread here started on linked machines, for its Activity
  (ontic.web.threads.req.activity_linked_workers). It reads the lists those machines sent
  last, as the sidebar does, so nothing goes over the network.
  """
  alias Ontic.Fleet.{Remote, Starters, Store}
  alias Ontic.Threads.Tree

  @active ~w(queued starting running waiting)
  @listed ["idle" | @active]

  @typedoc "A worker of `Ontic.Fleet.Remote.workers/1` with the group it stands in."
  @type t :: %{
          required(:group) => :active | :idle | :offline,
          required(:path) => String.t(),
          required(:heard_at) => DateTime.t() | nil,
          optional(atom()) => term()
        }

  @doc """
  The workers of `thread` on linked machines that are not over. One whose machine is out
  of reach is `:offline`, whatever it did when it was last heard, and counts nowhere.
  """
  @spec of_thread(map() | nil) :: [t()]
  def of_thread(%{key: {_kind, _id} = key}) do
    peers = Store.list()
    workers = for w <- Remote.workers(peers), w.state in @listed, do: w
    starters = Starters.of(for w <- workers, do: {w.instance, w.ref})
    heard = Map.new(peers, &{&1.name, Remote.heard_at(&1)})
    key = Tree.key(key)

    for w <- workers, starters[{w.instance, w.ref}] == key, do: row(w, heard)
  end

  def of_thread(_none), do: []

  @doc "Those of `refs` on the machine of `peer` that are not over, the active ones first."
  @spec among(map(), [String.t()]) :: [t()]
  def among(peer, refs) do
    heard = %{peer.name => Remote.heard_at(peer)}
    rows = for w <- Remote.workers([peer]), w.state in @listed, w.ref in refs, do: row(w, heard)
    Enum.sort_by(rows, &(&1.group != :active))
  end

  defp row(w, heard) do
    Map.merge(w, %{
      group: group(w),
      path: Remote.thread_path(w.instance, w.ref),
      heard_at: heard[w.instance]
    })
  end

  defp group(%{down: true}), do: :offline
  defp group(%{state: state}) when state in @active, do: :active
  defp group(_worker), do: :idle
end
