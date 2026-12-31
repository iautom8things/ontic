defmodule Ontic.Threads.Titled do
  @moduledoc """
  Links the threads that an agent names by their title in a question to the owner
  (ontic.attention.card_thread_titles).

  A title in quotes that exactly one thread has becomes a Markdown link to it, as the agent
  could have written by hand, so every machine draws it by
  ontic.web.threads.req.links_between_machines. It looks among the threads that the caller sees
  with `status.threads`, and those in the snapshots of linked machines. A thread that went on
  to another machine counts there alone.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Remote
  alias Ontic.Repo
  alias Ontic.Threads.{Thread, Tree}
  alias Ontic.Tools.{Context, Status}

  # What stays as written: code and links.
  @kept ~r/```.*?```|`[^`]*`|\[[^\]]*\]\([^)]*\)/s
  @quoted ~r/(["“])([^"“”\n\[\]]{3,160})(["”])/u
  # Each title is a search of its own.
  @max 5

  @doc "`text` with a link on each title in quotes that one thread alone has. nil stays nil."
  @spec link(String.t() | nil, Context.t()) :: String.t() | nil
  def link(nil, _ctx), do: nil

  def link(text, ctx) do
    pieces = Regex.split(@kept, text, include_captures: true)
    # Every second piece is one of those that stay.
    open = Enum.take_every(pieces, 2)

    paths =
      for piece <- open, [_, _, title, _] <- Regex.scan(@quoted, piece), uniq: true, do: title

    paths =
      for title <- Enum.take(paths, @max), path = path(title, ctx), into: %{}, do: {title, path}

    if paths == %{} do
      text
    else
      pieces
      |> Enum.with_index()
      |> Enum.map_join(fn {piece, i} -> if rem(i, 2) == 0, do: put(piece, paths), else: piece end)
    end
  end

  defp put(piece, paths) do
    Regex.replace(@quoted, piece, fn all, open, title, close ->
      case paths do
        %{^title => path} -> "#{open}[#{title}](#{path})#{close}"
        _none -> all
      end
    end)
  end

  defp path(title, ctx) do
    wanted = plain(title)

    case here(wanted, ctx) ++ linked(wanted, Context.work?(ctx)) do
      [path] -> path
      _none_or_several -> nil
    end
  end

  defp here(wanted, ctx) do
    args = %{"q" => wanted, "status" => "all", "limit" => 50}

    with {:ok, %{threads: rows}} <- Status.call("status.threads", args, ctx) do
      rows = Enum.filter(rows, &(plain(&1.title) == wanted))
      ids = for %{thread_id: id} <- rows, do: id
      away = Repo.all(from t in Thread, where: t.id in ^ids, select: {t.id, t.away})
      gone = for {id, away} <- away, Tree.moved_to(away), do: id
      for row <- rows, row[:thread_id] not in gone, do: row.path
    else
      _unread -> []
    end
  end

  defp linked(wanted, work?) do
    for row <- Remote.agents(),
        plain(row.label) == wanted,
        row.moved_to == nil,
        row.domain == :work or not work?,
        do: row.path
  end

  defp plain(title), do: title |> to_string() |> String.trim() |> String.downcase()
end
