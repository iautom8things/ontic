defmodule Ontic.Attention.Bw do
  @moduledoc "Home's labeled active tickets from the shared board index."

  alias Ontic.Bw.{Boards, Store, Workbench}
  alias Ontic.Stamp

  @active ~w(open in_progress deferred)

  @typedoc """
  One labeled ticket: its board, id, title, labels, link and marker, the `question/1` in its
  comments, the tickets it names as blockers, and whether it is `later?`: nothing the owner
  can act on now.
  """
  @type ticket :: %{
          key: String.t(),
          board: Path.t(),
          id: String.t(),
          title: String.t(),
          labels: [String.t()],
          link: String.t() | nil,
          marker: String.t(),
          question: String.t() | nil,
          blockers: [String.t()],
          later?: boolean()
        }

  @doc "The labels that put a ticket in front of the owner."
  @spec labels() :: [String.t()]
  defdelegate labels(), to: Ontic.Identity, as: :board_labels

  @doc "The key an ack holds for a ticket: its board and id."
  @spec key(Path.t(), String.t()) :: String.t()
  def key(board, id), do: board <> "#" <> id

  @doc """
  The Home row id of the ticket an ack `key/2` names, so a peer can tell a
  ticket they already marked handled from one that never waited.
  """
  @spec row_id(String.t()) :: String.t()
  def row_id(key) do
    {board, id} = split_key(key)
    row_id(board, id)
  end

  @doc "The board and the ticket id of a `key/2`."
  @spec split_key(String.t()) :: {Path.t(), String.t()}
  def split_key(key) do
    [id | board] = key |> String.split("#") |> Enum.reverse()
    {board |> Enum.reverse() |> Enum.join("#"), id}
  end

  @doc "The Home row id of ticket `id` on `board`."
  @spec row_id(Path.t(), String.t()) :: String.t()
  def row_id(board, id), do: Ontic.Attention.Row.dom_id(["bw", id, :erlang.phash2(board)])

  @doc """
  Reads every configured board that exists and shows on Home
  (`watch_on_home`, true unless a board was added with it off). Returns the labeled tickets
  when every board answered; `{:partial, tickets, message}` with the
  answered boards' tickets when some failed; and `{:error, message}` when
  every board failed. A message names each failed board's path with what
  went wrong there.
  """
  @spec read() ::
          {:ok, [ticket()]} | {:partial, [ticket()], String.t()} | {:error, String.t()}
  def read do
    Store.refresh_active()
    read_cached()
  end

  @doc false
  def read_cached do
    {boards, failed} = on_home()

    tickets =
      for board <- boards,
          raw <- Enum.sort_by(Store.list_tickets(board.path), & &1["id"]),
          waiting?(raw),
          do: {board.path, raw}

    found =
      tickets
      |> Task.async_stream(fn {board, raw} -> ticket(board, raw) end, timeout: :infinity)
      |> Enum.map(fn {:ok, ticket} -> ticket end)

    message = Enum.map_join(failed, " ", &"#{&1.path}: #{&1.active_error}")

    cond do
      failed == [] -> {:ok, found}
      boards == [] -> {:error, message}
      true -> {:partial, found, message}
    end
  end

  @doc """
  Whether the last check read the boards at `paths` that show on Home: `:ok`, `:partial` when
  some failed and `:failing` when none could be read. With no such board nothing failed.
  """
  @spec status([Path.t()]) :: :ok | :partial | :failing
  def status(paths) do
    {read, failed} = on_home()
    of = fn boards -> Enum.any?(boards, &(&1.path in paths)) end

    case {of.(failed), of.(read)} do
      {false, _read?} -> :ok
      {true, true} -> :partial
      {true, false} -> :failing
    end
  end

  @doc "The names of the boards that Home could not read last time and may read again."
  @spec failed() :: [String.t()]
  def failed do
    {_read, failed} = on_home()
    Enum.map(failed, &(&1[:name] || Path.basename(&1.path)))
  end

  @typedoc "A board that can never answer as it is, and why."
  @type broken :: %{
          path: Path.t(),
          name: String.t(),
          domain: :work | :personal,
          configured?: boolean(),
          why: String.t()
        }

  @doc """
  The boards on Home that no retry can read (ontic.attention.broken_board). A path of the
  configuration with no folder is not used on this machine, so it says nothing.
  """
  @spec broken() :: [broken()]
  def broken do
    for %{watch_on_home: true} = board <- Boards.entries(),
        why = Ontic.Bw.broken(board.path),
        not (board.configured? and why == :missing),
        do: board |> Map.take([:path, :name, :domain, :configured?]) |> Map.put(:why, words(why))
  end

  defp words(:missing), do: "Its folder is gone."
  defp words(:no_git), do: "Its folder is not a Git repository."
  defp words(:no_branch), do: "Its repository has no beadwork branch."

  # The boards Home reads: the ones that answered and the ones that failed. One that can never
  # answer is neither, since no ticket waits in it.
  defp on_home do
    Store.boards()
    |> Enum.reject(&(&1.state in [:cold, :missing] or Map.get(&1, :watch_on_home) == false))
    |> Enum.reject(&(&1.active_error != nil and Ontic.Bw.broken(&1.path) != nil))
    |> Enum.split_with(&is_nil(&1.active_error))
  end

  @doc false
  def waiting?(%{"status" => status, "labels" => labels}) when status in @active,
    do: Enum.any?(labels, &(&1 in labels()))

  def waiting?(_ticket), do: false

  defp ticket(board, %{"id" => id} = raw) do
    question = question(raw)

    %{
      key: key(board, id),
      board: board,
      id: id,
      title: to_string(raw["title"]),
      labels: raw["labels"],
      link: link(board, id),
      marker: cached_marker(board, raw),
      question: question,
      blockers: Workbench.blocker_ids(raw),
      later?: later?(board, raw, question)
    }
  end

  # Somebody chose the day of a deferred ticket. A blocked one waits for the ticket before it,
  # but the answer to its question may be what it needs.
  defp later?(board, raw, question) do
    Workbench.deferred?(raw, Stamp.today()) or
      (question == nil and Workbench.unresolved_blockers(board, raw) != [])
  end

  @doc """
  The question an agent wrote in a comment when it flagged the ticket for the owner, or nil:
  the newest comment line marked as one, such as "Decision request: ...".
  """
  @spec question(map()) :: String.t() | nil
  def question(ticket) do
    labels = Enum.map_join(labels(), "|", &Regex.escape/1)

    marker =
      ~r/^[-#*>\x60 ]*(?:decision request|decision needed|ask|question|#{labels})[*\x60 ]*[:–—-]\s*[* ]*(.+)/imu

    (ticket["comments"] || [])
    |> Enum.reverse()
    |> Enum.sort_by(&comment_time/1, :desc)
    |> Enum.find_value(fn comment ->
      with [ask] <-
             Regex.run(marker, comment["text"] || comment["body"] || "", capture: :all_but_first),
           excerpt when excerpt != "" <- plain_excerpt(ask) do
        if String.length(excerpt) > 280, do: String.slice(excerpt, 0, 279) <> "…", else: excerpt
      else
        _ -> nil
      end
    end)
  end

  defp plain_excerpt(text) when is_binary(text) and text != "" do
    with {:ok, document} <- MDEx.parse_document(text) do
      nodes =
        case Enum.find(document, &match?(%MDEx.Paragraph{}, &1)) do
          nil -> document
          paragraph -> %MDEx.Document{nodes: [paragraph]}
        end

      nodes
      |> Enum.map_join(fn
        %MDEx.Text{literal: text} -> text
        %MDEx.Code{literal: text} -> text
        %MDEx.SoftBreak{} -> " "
        %MDEx.LineBreak{} -> " "
        _ -> ""
      end)
      |> String.trim()
    else
      _ -> ""
    end
  end

  defp plain_excerpt(_text), do: ""

  defp comment_time(%{"timestamp" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} ->
        DateTime.to_unix(at, :microsecond)

      _ ->
        with {:ok, at} <- Stamp.parse_local(at),
             do: DateTime.to_unix(at, :microsecond),
             else: (_ -> 0)
    end
  end

  defp comment_time(_comment), do: 0

  defp link(board, id) do
    case Ontic.Bw.cached_url(board, id) do
      {:ok, url} -> url
      :bare -> nil
    end
  end

  defp cached_marker(board, %{"id" => id} = raw) do
    at = raw["updated_at"]

    case Store.cached_marker(board, id, at) do
      nil ->
        {marker, cache?} = read_marker(board, raw)
        if cache?, do: Store.cache_marker(board, id, at, marker)
        marker

      marker ->
        marker
    end
  end

  @doc """
  A ticket's marker: the time and commit of the last history entry that
  labeled it `human` or `human`, or its creation when its history
  names none.
  """
  @spec marker(Path.t(), map()) :: String.t()
  def marker(board, raw), do: elem(read_marker(board, raw), 0)

  @doc """
  When a ticket got the owner's label, or nil when its history does not say. An error
  when the history cannot be read.
  """
  @spec labeled_at(Path.t(), map()) :: {:ok, DateTime.t() | nil} | {:error, String.t()}
  def labeled_at(board, raw) do
    case read_marker(board, raw) do
      {marker, true} -> {:ok, marker_time(marker)}
      {_marker, false} -> {:error, "Could not read the history of #{raw["id"]}."}
    end
  end

  @doc "The time in a marker: \"2026-12-11T09:00:00Z 0a1b2c3d4e\", or \"created \" and the time."
  @spec marker_time(String.t()) :: DateTime.t() | nil
  def marker_time(marker) do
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

  defp read_marker(board, %{"id" => id} = raw) do
    choices = Enum.map_join(labels(), "|", &Regex.escape/1)
    labeled = ~r/\Alabel #{Regex.escape(id)} .*\+(?:#{choices})(?:\s|\z)/

    with {:ok, output} <- run(["-C", board, "history", id, "--json"]),
         {:ok, entries} when is_list(entries) or is_nil(entries) <- Jason.decode(output) do
      marker =
        entries
        |> List.wrap()
        |> Enum.filter(&(is_binary(&1["intent"]) and Regex.match?(labeled, &1["intent"])))
        |> List.last()
        |> case do
          %{"hash" => hash, "timestamp" => at} -> "#{at} #{String.slice(to_string(hash), 0, 10)}"
          _ -> "created #{raw["created"]}"
        end

      {marker, true}
    else
      _ -> {"created #{raw["created"]}", false}
    end
  end

  defp run(args), do: impl().run(args)

  defp impl, do: Keyword.get(Ontic.Env.get(Ontic.Bw, []), :impl, Ontic.Bw.CLI)
end
