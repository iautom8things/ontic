defmodule Ontic.Attention.Shared do
  @moduledoc """
  One Slack conversation, or one ticket of a shared board, that several
  linked machines see is one row on Home (ontic.attention.shared_once).

  This machine's own row wins, and what the owner settled here stays settled:
  a linked copy shows again only when it is newer than the ack. Of the copies
  only linked machines have, one stands, from an online machine first.

  A conversation is the same by its id, which every release sends in the row's
  id. The path of a board differs between machines, so a ticket is the same by
  its id with its link or the name of its board's folder, and by its id with
  its title when an older release sends no board.
  """
  alias Ontic.Attention
  alias Ontic.Attention.{Ack, Row}

  @doc """
  The linked machines' rows that stand beside this machine's `tickets` and
  `conversations`, settled or not, with `acks` as `Ack.by_key/0` reads them.
  """
  @spec once([Row.t()], [map()], [map()], map()) :: [Row.t()]
  def once(linked, tickets, conversations, acks) do
    here = Enum.map(tickets, &ticket/1)
    waits_here = Enum.reject(here, &Ack.settles?(acks, :bw, &1.key, &1.marker))

    talks =
      for c <- conversations,
          not Ack.settles?(acks, :slack, c.id, c.marker),
          into: MapSet.new(),
          do: c.id

    {_seen, gone} =
      linked
      |> Enum.filter(&(&1.kind in [:bw, :slack]))
      |> Enum.sort_by(& &1.data.down)
      |> Enum.reduce({[], MapSet.new()}, fn row, {seen, gone} ->
        thing = thing(row)

        hidden? =
          case thing do
            %{kind: :slack} -> thing.id in talks or talk_settled?(thing, acks)
            _ticket -> Enum.any?(waits_here, &same?(&1, thing)) or settled?(thing, here, acks)
          end

        if hidden? or Enum.any?(seen, &same?(&1, thing)),
          do: {seen, MapSet.put(gone, row.id)},
          else: {[thing | seen], gone}
      end)

    Enum.reject(linked, &(&1.id in gone))
  end

  @doc """
  Settles a linked machine's row here too, once that machine took Mark handled,
  so the copy of a third machine does not take its place. Any other row is left.
  """
  @spec settle(Row.t()) :: :ok | {:error, term()}
  def settle(%Row{source: :peer, kind: kind} = row) when kind in [:bw, :slack] do
    case thing(row) do
      %{kind: :slack} = talk -> ack(:slack, talk.id, talk.marker)
      %{board: board} = t when is_binary(board) -> ack(:bw, board <> "#" <> t.id, t.marker)
      _no_board -> :ok
    end
  end

  def settle(%Row{}), do: :ok

  defp ack(kind, key, marker) do
    with {:ok, _ack} <- Attention.ack(kind, key, marker), do: :ok
  end

  defp talk_settled?(talk, acks), do: Ack.settles?(acks, :slack, talk.id, talk.marker)

  # An ack names the ticket by its board's path here, or by the folder's name
  # alone when no board here has it. A ticket this machine lists adds its link.
  defp settled?(ticket, here, acks) do
    linked = for t <- here, same?(t, ticket), do: t.key

    Enum.any?(acks, fn
      {{:bw, key}, marker} ->
        (key in linked or same?(acked(key), ticket)) and not later?(ticket.marker, marker)

      _slack ->
        false
    end)
  end

  defp thing(%Row{kind: :slack, data: %{remote_id: "slack-" <> id}} = row),
    do: %{kind: :slack, id: id, marker: row.data.meta[:marker] || seconds(row.at)}

  defp thing(%Row{kind: :slack} = row), do: %{kind: :slack, id: row.id, marker: ""}

  defp thing(%Row{kind: :bw, data: %{meta: meta}} = row) do
    %{
      kind: :bw,
      id: meta[:ref],
      row_id: row.data.remote_id,
      board: meta[:board],
      link: meta[:link],
      title: row.title,
      marker: meta[:marker] || ""
    }
  end

  defp ticket(t) do
    %{
      kind: :bw,
      key: t.key,
      id: t.id,
      row_id: Ontic.Attention.Bw.row_id(t.board, t.id),
      board: Path.basename(t.board),
      link: t.link,
      title: t.title,
      marker: t.marker
    }
  end

  defp acked(key) do
    [id | board] = key |> String.split("#") |> Enum.reverse()
    board = board |> Enum.reverse() |> Enum.join("#") |> Path.basename()
    %{kind: :bw, id: id, row_id: nil, board: board, link: nil, title: nil}
  end

  defp same?(%{kind: :slack, id: id}, %{kind: :slack, id: id}), do: true

  defp same?(%{kind: :bw, id: id} = a, %{kind: :bw, id: id} = b) when is_binary(id),
    do: a.board == b.board or (is_binary(a.link) and a.link == b.link)

  # A row with no detail: "bw-<ticket id>-<hash of the board's path>".
  defp same?(%{kind: :bw, title: title} = a, %{kind: :bw, title: title} = b)
       when is_binary(title) and (is_nil(a.id) or is_nil(b.id)),
       do: bare(a.row_id) == bare(b.row_id)

  defp same?(_a, _b), do: false

  defp bare(row_id), do: String.replace(row_id, ~r/-\d+\z/, "")

  # Whole seconds, so a message reads as no newer than the ack of itself.
  defp seconds(nil), do: ""
  defp seconds(at), do: at |> DateTime.to_unix() |> Integer.to_string()

  # Whether ticket marker `a` names a later label than `b`. One without a time
  # is no reason to bring back what was settled.
  defp later?(a, b) do
    with %DateTime{} = a <- time(a), %DateTime{} = b <- time(b) do
      DateTime.after?(a, b)
    else
      _none -> false
    end
  end

  # "2026-12-11T09:00:00Z 0a1b2c3d4e", or "created " and the time.
  defp time(marker) do
    marker
    |> String.replace_prefix("created ", "")
    |> String.split(" ", parts: 2)
    |> hd()
    |> DateTime.from_iso8601()
    |> case do
      {:ok, at, _offset} -> at
      _none -> nil
    end
  end
end
