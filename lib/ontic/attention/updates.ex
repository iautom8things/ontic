defmodule Ontic.Attention.Updates do
  @moduledoc """
  The updates that wait on the owner, as Home's rows
  (ontic.attention.machine_updates): a change of release files, one row for every
  machine that waits for it, and an update that failed here. An approval's row stays
  until its machines run the build. A failure leaves with the next good update, or
  once they dismiss it.
  """
  alias Ontic.Attention.{QuotaAck, Row}
  alias Ontic.Fleet.Remote
  alias Ontic.Instances
  alias Ontic.Updates.Updater

  @typedoc """
  A machine on an approval's row. `peer` is nil for this one, and `here?` says whether
  it takes its approval from this machine.
  """
  @type machine :: %{
          name: String.t(),
          peer: String.t() | nil,
          down: boolean(),
          here?: boolean(),
          status: Updater.status()
        }

  @doc "The rows another machine reads of this one, none without an updater."
  @spec rows(Updater.status() | nil) :: [Row.t()]
  def rows(nil), do: []
  def rows(status), do: Enum.reject([approval(status), failure(status)], &is_nil/1)

  @doc "Home's rows, with the linked machines `peers` in the approvals."
  @spec rows(Updater.status() | nil, [map()]) :: [Row.t()]
  def rows(status, peers) do
    here =
      if status,
        do: [%{name: Instances.name(), peer: nil, down: false, here?: true, status: status}]

    there =
      for peer <- Enum.sort_by(peers, & &1.name), status = Remote.updates(peer) do
        %{
          name: peer.name,
          peer: peer.name,
          down: Remote.down?(peer),
          here?: Remote.updates_from_here?(peer),
          status: status
        }
      end

    approvals =
      (List.wrap(here) ++ there)
      |> Enum.filter(&(asks?(&1) or (&1.status.asked && Updater.stage(&1.status))))
      |> same_change()
      |> Enum.map(&approval_of/1)

    approvals ++ List.wrap(status && failure(status))
  end

  @doc "Whether the machine waits for the owner's approval."
  @spec asks?(machine()) :: boolean()
  def asks?(%{status: status}), do: Updater.stage(status) == :ask

  @doc "Whether a tap on this machine can approve it, once it is in reach."
  @spec approvable?(machine()) :: boolean()
  def approvable?(machine), do: machine.here? and asks?(machine)

  # The newest build leads. A machine joins it when it waits for the same build or
  # names the same files. Its own updater compares what is in them, so a machine
  # whose files differ after all asks again.
  defp same_change([]), do: []

  defp same_change(machines) do
    {commit, files} = machines |> Enum.max_by(&version/1, Version) |> change()

    {same, others} =
      Enum.split_with(machines, fn machine ->
        {other, its_files} = change(machine)
        other == commit or Enum.sort(its_files) == Enum.sort(files)
      end)

    [same | same_change(others)]
  end

  defp change(%{status: status} = machine) do
    %{commit: commit, files: files} = if asks?(machine), do: status.waiting, else: status.asked
    {commit, files}
  end

  defp version(%{status: status}) do
    with version when version != nil <- Updater.next(status),
         {:ok, version} <- Version.parse(version) do
      version
    else
      _unknown -> Version.parse!("0.0.0")
    end
  end

  defp approval_of([first | _] = machines) do
    asking = Enum.filter(machines, &asks?/1)
    lead = Enum.max_by(if(asking == [], do: machines, else: asking), &version/1, Version)
    {commit, _files} = change(lead)
    files = asking |> Enum.flat_map(& &1.status.waiting.files) |> Enum.uniq()

    %Row{
      # One id while builds change, so a tap on the card always finds it.
      id: Row.dom_id(["update", first.name]),
      group: :allow,
      kind: :update_approval,
      source: :ontic,
      title: "Update to Ontic " <> (Updater.next(lead.status) || String.slice(commit, 0, 7)),
      who: %{tile: :update},
      data: %{
        machines: machines,
        commit: commit,
        files: files,
        compare:
          asking |> Enum.map(& &1.status.waiting.compare) |> Enum.uniq() |> Enum.filter(& &1),
        waits?: asking != [] or Enum.any?(machines, &(Updater.stage(&1.status) == :stopped)),
        # A newer build with the same files alerts nobody a second time.
        alert:
          Row.dom_id(["update", :erlang.phash2({files, Enum.any?(asking, & &1.status.asked)})])
      }
    }
  end

  # What a machine on an older Ontic draws and approves by the commit in the id.
  defp approval(%{waiting: %{why: :approval} = waiting} = status) do
    if Updater.stage(status) == :ask do
      %Row{
        id: Row.dom_id(["update", waiting.commit]),
        group: :allow,
        kind: :update_approval,
        source: :ontic,
        title: "Update to Ontic " <> Updater.name(waiting),
        who: %{tile: :update},
        data: %{update: Map.take(status, [:runs, :waiting])}
      }
    end
  end

  defp approval(_status), do: nil

  defp failure(%{last: %{ok: false} = last, runs: runs} = status) do
    if not QuotaAck.hidden?(key(last), "handled") do
      %Row{
        id: Row.dom_id(["update-failed", DateTime.to_unix(last.at)]),
        group: :retry,
        kind: :update_failed,
        source: :ontic,
        title: "Update failed. Ontic #{Updater.name(runs)} runs now",
        action: :dismiss,
        at: last.at,
        who: %{tile: :update},
        data: %{update: Map.take(status, [:runs, :last])}
      }
    end
  end

  defp failure(_status), do: nil

  @doc """
  The key a dismissed failure is kept under. No quota line's key starts with
  "update/", as `QuotaAck.turn_key/1` says of "turn/".
  """
  @spec key(%{at: DateTime.t()}) :: String.t()
  def key(%{at: at}), do: "update/" <> DateTime.to_iso8601(at)
end
