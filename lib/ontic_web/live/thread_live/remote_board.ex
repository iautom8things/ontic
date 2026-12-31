defmodule OnticWeb.ThreadLive.RemoteBoard do
  @moduledoc """
  The board of a swarm on the page of a thread that another of the owner's machines runs
  (ontic.web.threads.req.linked_swarm_board).

  `?swarm=` names the swarm and `&part=` a tab, as on the thread's own page. That machine is
  asked while the board is open here and at no other time: again every few seconds while the
  swarm runs, for the posts after the last one. `OnticWeb.SwarmComponents.board/1` draws both.

  A machine that is away or late leaves what is here, with a line that says so. One that has no
  such swarm any more, or does not share it, leaves nothing of it on the page.
  """
  import Phoenix.Component, only: [assign: 2]

  import Phoenix.LiveView,
    only: [connected?: 1, push_event: 3, push_patch: 2, put_flash: 3, start_async: 3]

  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.UUID
  alias OnticWeb.ThreadLive.{Remote, RemoteSwarm, Swarm}

  @tabs ~w(board members artifacts)
  @again_ms 3_000

  @type t :: map()

  @doc "The path of the board of the swarm `id`, or nil where that machine cannot send one."
  @spec path(map(), String.t(), String.t() | nil) :: String.t() | nil
  def path(remote, id, part \\ nil) do
    query = if part in [nil, "board"], do: [swarm: id], else: [swarm: id, part: part]

    if sends?(remote),
      do: Fleet.thread_path(remote.instance, remote.slug) <> "?" <> URI.encode_query(query)
  end

  defp sends?(remote), do: "swarms" in (remote.thread[:takes] || [])
  defp acts?(remote), do: "swarm_acts" in (remote.thread[:takes] || [])

  @doc "Opens the board that `params` name, or closes the open one."
  @spec open(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def open(%{assigns: %{remote: %{board: was} = remote}} = socket, params) do
    tab = if params["part"] in @tabs, do: params["part"], else: "board"

    case {UUID.cast_text(params["swarm"]), was} do
      {:error, nil} ->
        socket

      {:error, _open} ->
        close(socket)

      {{:ok, id}, %{id: id}} ->
        socket |> put(tab: tab) |> read_found()

      {{:ok, id}, _other} ->
        fresh = %{
          id: id,
          tab: tab,
          # The card in the thread has the members already.
          swarm: remote.swarms |> get_in([id, :swarm]) |> workers(socket),
          posts: [],
          # The numbers of the first and the last post that machine read for this page. It
          # leaves out those of a member that the link may not know.
          read: nil,
          earlier?: false,
          found: nil,
          opened: %{},
          say: nil,
          asks: nil,
          refused: nil,
          # Whether that machine takes posts, a stop and a delete from here, what is on its way
          # there, and the last post with its id until that machine says it has it.
          acts?: false,
          doing: nil,
          sent: nil,
          loaded?: false,
          error: nil,
          timer: nil
        }

        socket
        |> close()
        |> set(fresh)
        |> read()
        |> read_found()
    end
  end

  @doc "Closes the board, so that nothing asks for it any more."
  @spec close(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def close(%{assigns: %{remote: %{board: board}}} = socket) do
    if board && board.timer, do: Process.cancel_timer(board.timer)
    set(socket, nil)
  end

  defp set(%{assigns: %{remote: remote}} = socket, board),
    do: assign(socket, remote: %{remote | board: board})

  defp put(%{assigns: %{remote: %{board: board}}} = socket, fields),
    do: set(socket, Map.merge(board, Map.new(fields)))

  ## Reading

  @doc "Reads the board again, at the time its timer said."
  @spec again(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def again(%{assigns: %{remote: %{board: %{id: id}}}} = socket, id),
    do: socket |> put(timer: nil) |> read()

  def again(socket, _closed), do: socket

  @doc """
  Reads a board that opened from a kept copy of the thread, once that machine says it sends boards.
  The copy can be from before an update there, or from before the owner shared all of the project.
  """
  @spec told(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def told(%{assigns: %{remote: %{board: %{loaded?: false, error: "" <> _}} = remote}} = socket),
    do: if(sends?(remote), do: socket |> put(error: nil) |> read() |> read_found(), else: socket)

  def told(socket), do: socket

  defp read(%{assigns: %{remote: %{board: board} = remote}} = socket) do
    if sends?(remote) or remote.thread[:takes] == nil do
      ask(socket, :news, [], if(board.read, do: [after: elem(board.read, 1)], else: []))
    else
      put(socket, error: Remote.act_words(:updating, remote.instance))
    end
  end

  defp read_found(%{assigns: %{remote: %{board: %{tab: "artifacts"}}}} = socket),
    do: ask(socket, :found, ["found"])

  defp read_found(socket), do: socket

  defp ask(%{assigns: %{remote: %{board: %{id: id}} = remote}} = socket, what, path, params \\ []) do
    %{instance: instance, slug: slug, key: key} = remote

    if connected?(socket),
      do:
        start_async(socket, {:remote, :board, {key, id, what}}, fn ->
          Fleet.read_thread(instance, slug, ["swarms", id | path], params)
        end),
      else: socket
  end

  @doc """
  Takes the answer to a read of the board `id`, or to what the owner did on it. A read for a
  board that closed is dropped, and an act that failed is still told.
  """
  @spec answered(Phoenix.LiveView.Socket.t(), {String.t(), String.t(), term()}, term()) ::
          Phoenix.LiveView.Socket.t()
  def answered(
        %{assigns: %{remote: %{key: key, board: %{id: id}}}} = socket,
        {key, id, {:act, does, _instance}},
        result
      ) do
    socket = put(socket, doing: nil)

    case result do
      {:ok, {:ok, json}} -> done(socket, does, json)
      failed -> not_done(socket, does, why(failed, socket.assigns.remote.instance))
    end
  end

  def answered(socket, {_key, _id, {:act, _does, _instance}}, {:ok, {:ok, _json}}), do: socket

  def answered(socket, {_key, _id, {:act, does, instance}}, failed) do
    what =
      case does do
        :post -> "Your post may not be on the board. "
        :stop -> "The swarm may still run. "
        :delete -> "The board may still be there. "
      end

    put_flash(socket, :error, what <> why(failed, instance))
  end

  def answered(
        %{assigns: %{remote: %{key: key, board: %{id: id}}}} = socket,
        {key, id, what},
        result
      ) do
    case result do
      {:ok, {:ok, json}} -> socket |> put(error: nil) |> took(what, json)
      {:ok, {:error, reason}} -> refused(socket, what, reason)
      {:exit, _reason} -> refused(socket, what, :timeout)
    end
  end

  def answered(socket, _closed, _result), do: socket

  defp why({:ok, {:error, reason}}, instance), do: Remote.act_words(reason, instance)
  defp why({:exit, _reason}, instance), do: Remote.act_words(:timeout, instance)

  # The field may hold the start of the next post by now, so the event says which one arrived.
  defp done(%{assigns: %{remote: %{board: %{sent: {text, _to, _id}}}}} = socket, :post, json) do
    socket
    |> put(sent: nil, say: if(is_binary(json["note"]), do: json["note"]))
    |> push_event("swarm:posted", %{text: String.replace(text, "\r\n", "\n")})
    |> read()
  end

  # They closed the board and opened it again before the answer came.
  defp done(socket, :post, _json), do: read(socket)

  defp done(%{assigns: %{remote: %{instance: instance}}} = socket, :stop, _json) do
    socket
    |> put(asks: nil)
    |> put_flash(:info, "Stopped the swarm on #{instance}.")
    |> read()
  end

  defp done(%{assigns: %{remote: remote}} = socket, :delete, _json) do
    socket
    |> put_flash(:info, "Deleted the board on #{remote.instance}.")
    |> push_patch(to: Fleet.thread_path(remote.instance, remote.slug), replace: true)
  end

  # The read says whether this machine may still see the board, and what became of the swarm.
  defp not_done(socket, :post, words), do: socket |> put(say: words) |> read()
  defp not_done(socket, _foot, words), do: socket |> put(asks: nil, refused: words) |> read()

  defp took(%{assigns: %{remote: remote}} = socket, :news, json) do
    %{board: board, instance: instance} = remote

    case RemoteSwarm.decode(json, instance) do
      nil ->
        put(socket, error: "Ontic could not read what #{instance} sent.")

      swarm ->
        posts = RemoteSwarm.posts(json["posts"], instance)
        swarm = workers(swarm, socket)

        socket
        |> put(
          [swarm: swarm, loaded?: true, acts?: acts?(remote)] ++
            newer(board, posts, RemoteSwarm.read(json))
        )
        |> later()
    end
  end

  defp took(%{assigns: %{remote: %{board: board, instance: instance}}} = socket, :earlier, json) do
    posts = RemoteSwarm.posts(json["posts"], instance)
    {first, last} = board.read

    case RemoteSwarm.read(json) do
      {earliest, _before} when earliest < first ->
        before = Enum.filter(posts, &(&1.n < first))
        read = {earliest, last}
        put(socket, posts: before ++ board.posts, read: read, earlier?: earliest > 1)

      _none ->
        put(socket, earlier?: false)
    end
  end

  defp took(%{assigns: %{remote: %{instance: instance}}} = socket, :found, json),
    do: put(socket, found: RemoteSwarm.found(json, instance))

  defp took(%{assigns: %{remote: %{board: %{opened: opened}}}} = socket, {:lines, key}, json) do
    if is_map_key(opened, key),
      do: put(socket, opened: %{opened | key => RemoteSwarm.lines(json)}),
      else: socket
  end

  defp workers(swarm, %{assigns: %{remote: %{instance: instance}, domain_focus: focus}}),
    do: RemoteSwarm.with_workers(swarm, instance, focus)

  # After a long time away a page of news does not reach back to the last post, so it stands
  # alone and Earlier posts leads to the rest.
  defp newer(_board, _posts, nil), do: []

  defp newer(%{read: {first, last}} = board, posts, {from, to}) when from <= last + 1 do
    new = Enum.filter(posts, &(&1.n > last))
    [posts: board.posts ++ new, read: {first, max(last, to)}]
  end

  defp newer(_board, posts, {from, _to} = read),
    do: [posts: posts, read: read, earlier?: from > 1]

  defp refused(%{assigns: %{remote: %{board: board, instance: instance}}} = socket, what, reason) do
    words = Remote.act_words(reason, instance)

    cond do
      gone?(reason) ->
        socket
        |> put(
          swarm: nil,
          posts: [],
          read: nil,
          found: nil,
          opened: %{},
          earlier?: false,
          loaded?: false
        )
        |> put(error: gone_words(reason, words, instance))

      match?({:lines, _key}, what) ->
        {:lines, key} = what
        put(socket, opened: Map.replace(board.opened, key, words))

      what == :found and board.found == nil ->
        put(socket, found: %{failure: nil, words: words})

      what == :news and reason in [:offline, :timeout] ->
        socket |> put(error: words) |> later()

      true ->
        put(socket, error: words)
    end
  end

  defp gone?(reason), do: reason in [:not_found, :gone] or match?({:refused, _words}, reason)

  defp gone_words({:refused, _}, words, _instance), do: words

  defp gone_words(_gone, _words, instance),
    do: "This swarm is gone, or #{instance} does not share it."

  # One that is over changes no more by itself.
  defp later(%{assigns: %{remote: %{board: board, key: key}}} = socket) do
    if board.timer, do: Process.cancel_timer(board.timer)

    timer =
      if match?(%{status: :running, home: nil}, board.swarm) or board.swarm == nil,
        do: Process.send_after(self(), {:remote_board, key, board.id}, @again_ms)

    put(socket, timer: timer)
  end

  ## What the owner taps

  @doc "Handles a tap on the board."
  @spec event(String.t(), map(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def event("swarm_tab", %{"tab" => tab}, %{assigns: %{remote: %{board: %{}} = remote}} = socket) do
    to = path(remote, remote.board.id, tab)

    cond do
      to == nil -> socket
      tab == remote.board.tab -> socket |> put(found: nil) |> read_found()
      true -> push_patch(socket, to: to, replace: true)
    end
  end

  def event(
        "swarm_earlier",
        _params,
        %{assigns: %{remote: %{board: %{read: {first, _last}}}}} = socket
      ),
      do: ask(socket, :earlier, [], before: first)

  def event(
        "swarm_file",
        %{"by" => by, "at" => at, "path" => path},
        %{assigns: %{remote: %{board: %{opened: opened}}}} = socket
      ) do
    key = Swarm.file_key(at, by, path)

    if is_map_key(opened, key) do
      put(socket, opened: Map.delete(opened, key))
    else
      socket
      |> put(opened: Map.put(opened, key, :loading))
      |> ask({:lines, key}, ["lines"], by: by, path: path)
    end
  end

  # A post that got no answer keeps its id, so the same words sent again are the same post.
  def event(
        "swarm_post",
        %{"post" => text, "to" => to},
        %{assigns: %{remote: %{board: %{acts?: true, doing: nil} = board}}} = socket
      ) do
    text = String.trim(text)
    to = String.split(to, ",", trim: true)

    id =
      case board.sent do
        {^text, ^to, id} -> id
        _another -> Ecto.UUID.generate()
      end

    if text == "" do
      socket
    else
      socket
      |> put(sent: {text, to, id}, say: nil)
      |> act(:post, %{"text" => text, "to" => to, "message_id" => id})
    end
  end

  def event("swarm_ask", %{"to" => to}, %{assigns: %{remote: %{board: %{acts?: true}}}} = socket)
      when to in ["stop", "delete"],
      do: put(socket, asks: String.to_existing_atom(to), refused: nil)

  def event("swarm_keep", _params, %{assigns: %{remote: %{board: %{}}}} = socket),
    do: put(socket, asks: nil)

  def event(
        "swarm_" <> does,
        _params,
        %{assigns: %{remote: %{board: %{acts?: true, doing: nil}}}} = socket
      )
      when does in ["stop_now", "delete_now"],
      do: act(socket, if(does == "stop_now", do: :stop, else: :delete), %{})

  def event("swarm_retry", _params, %{assigns: %{remote: %{board: %{}}}} = socket),
    do: socket |> put(error: nil) |> read() |> read_found()

  def event(_other, _params, socket), do: socket

  defp act(%{assigns: %{remote: %{board: %{id: id}} = remote}} = socket, does, body) do
    %{instance: instance, slug: slug, key: key} = remote

    socket
    |> put(doing: does)
    |> start_async({:remote, :board, {key, id, {:act, does, instance}}}, fn ->
      Fleet.thread_act(instance, slug, "swarm_#{does}", Map.put(body, "id", id))
    end)
  end
end
