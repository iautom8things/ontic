defmodule Ontic.Fleet.Copies.Conversations do
  @moduledoc """
  The conversations of this temporary machine whose files have to be looked at again, for the
  kinds of file that belong to one (`Ontic.Fleet.Copies.Transcripts`,
  `Ontic.Fleet.Copies.SessionFiles`). Such a kind keeps a receipt under the key of the
  conversation, `HARNESS:ID`, and looks again once a session of it changed after that.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ontic.Fleet.Copies.{Files, Receipt}
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  # A conversation whose turn runs changes all the time, and its end makes it wait anyway.
  @running_s 3_600
  @rows 200

  @doc """
  What `look` first answers, other than nil, for a conversation of `harnesses`, the one used last
  first. It gets the `key` and the `version` of the receipt of `kind`. `:late` when the search of
  `ask` took too long.
  """
  @spec first(Files.ask(), String.t(), [atom()], (map() -> String.t() | nil)) ::
          String.t() | :late | nil
  def first(ask, kind, harnesses, look), do: search(ask, kind, harnesses, look, nil)

  defp search(ask, kind, harnesses, look, after_row) do
    rows = ask |> changed(kind, harnesses) |> past(after_row) |> Repo.all()
    found = Enum.find_value(rows, &if(Files.late?(ask), do: :late, else: look.(&1)))

    if found || length(rows) < @rows,
      do: found,
      else: search(ask, kind, harnesses, look, List.last(rows))
  end

  defp changed(%{keeper: keeper, domains: domains}, kind, harnesses) do
    hour_ago = DateTime.add(DateTime.utc_now(), -@running_s)

    from(s in Session,
      left_join: r in Receipt,
      on:
        r.keeper == ^keeper and r.kind == ^kind and
          r.key == fragment("CAST(? AS TEXT) || ':' || ?", s.harness, s.harness_session_id),
      where: s.harness in ^harnesses and not is_nil(s.harness_session_id),
      where: s.domain in ^domains,
      where: is_nil(r.at) or s.updated_at > r.at,
      where: is_nil(r.at) or s.status != :running or r.at < ^hour_ago,
      order_by: [desc: s.updated_at, desc: s.harness_session_id],
      limit: @rows,
      select: %{
        id: s.harness_session_id,
        updated_at: s.updated_at,
        key:
          type(
            fragment("CAST(? AS TEXT) || ':' || ?", s.harness, s.harness_session_id),
            :string
          ),
        version: r.version
      }
    )
  end

  defp past(query, nil), do: query

  defp past(query, %{id: id, updated_at: at}),
    do:
      where(
        query,
        [s],
        s.updated_at < ^at or (s.updated_at == ^at and s.harness_session_id < ^id)
      )
end
