defmodule Ontic.Fleet.SnapshotPolls do
  @moduledoc """
  The times in a snapshot that say when something was last looked at (ontic.access.req.peer_snapshot_reads):
  when mcpd last answered, and when each watched pull request was checked. They move every few
  seconds while nothing else does. So they are no part of its ETag, and a 304 brings them alone.
  """

  @times ~w(last_checked_at last_succeeded_at next_check_at updated_at)

  @type polls :: %{String.t() => term()}

  @doc "The polls of `snapshot`, small enough for a header, and the snapshot without them."
  @spec split(map()) :: {polls(), map()}
  def split(snapshot) do
    checked_at = is_map(snapshot["mcpd"]) && snapshot["mcpd"]["checked_at"]
    snapshot = quiet(snapshot)
    {active, _ended} = Enum.split_with(watches(snapshot), &(&1["status"] == "active"))
    ids = MapSet.new(active, & &1["id"])

    prs =
      for watch <- active, into: %{} do
        {watch["id"], Enum.map(@times, &unix(watch[&1])) ++ [watch["checks_count"]]}
      end

    still =
      for watch <- watches(snapshot) do
        if watch["id"] in ids, do: Map.drop(watch, ["checks_count" | @times]), else: watch
      end

    {%{"mcpd" => unix(checked_at || nil), "prs" => prs}, put_watches(snapshot, still)}
  end

  @doc "`snapshot` with the `polls` that a 304 brought. A watch that it does not name stays."
  @spec put(map(), term()) :: map()
  def put(snapshot, %{"prs" => %{} = prs} = polls) do
    snapshot =
      if is_map(snapshot["mcpd"]),
        do: put_in(snapshot["mcpd"]["checked_at"], text(polls["mcpd"])),
        else: snapshot

    put_watches(snapshot, for(watch <- watches(snapshot), do: checked(watch, prs[watch["id"]])))
  end

  def put(snapshot, _older), do: snapshot

  @doc "`snapshot` without what no page has to hear of at once."
  @spec quiet(map()) :: map()
  def quiet(%{"mcpd" => %{} = mcpd} = snapshot),
    do: %{snapshot | "mcpd" => Map.delete(mcpd, "checked_at")}

  def quiet(snapshot), do: snapshot

  defp checked(watch, polls) when is_list(polls) and length(polls) == length(@times) + 1 do
    {times, [count]} = Enum.split(polls, -1)

    said =
      @times |> Enum.zip(Enum.map(times, &text/1)) |> Map.new() |> Map.put("checks_count", count)

    # A row leaves out what it does not have.
    watch
    |> Map.drop(Map.keys(said))
    |> Map.merge(Map.reject(said, fn {_field, value} -> value in [nil, 0] end))
  end

  defp checked(watch, _none), do: watch

  defp watches(snapshot), do: for(%{} = watch <- List.wrap(snapshot["pr_watches"]), do: watch)

  defp put_watches(%{"pr_watches" => _} = snapshot, watches),
    do: %{snapshot | "pr_watches" => watches}

  defp put_watches(snapshot, _watches), do: snapshot

  defp unix(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp unix(nil), do: nil

  defp text(at) when is_integer(at) do
    case DateTime.from_unix(at, :microsecond) do
      {:ok, at} -> DateTime.to_iso8601(at)
      {:error, _why} -> nil
    end
  end

  defp text(_none), do: nil
end
