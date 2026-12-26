defmodule Ontic.Attention.Updates do
  @moduledoc """
  This machine's updates that wait on the owner, as Home's rows
  (ontic.attention.machine_updates): a build whose release files changed,
  and an update that failed. An approval leaves with its tap. A failure leaves
  with the next good update, or once they dismiss it.
  """
  alias Ontic.Attention.{QuotaAck, Row}
  alias Ontic.Updates.Updater

  @doc "The rows of what the updater last said, none without an updater."
  @spec rows(Updater.status() | nil) :: [Row.t()]
  def rows(nil), do: []
  def rows(status), do: Enum.reject([approval(status), failure(status)], &is_nil/1)

  defp approval(%{waiting: %{why: :approval} = waiting} = status) do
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
