defmodule OnticWeb.LiveReply do
  @moduledoc """
  The reply an agent is writing, on its way to the browser. Its row is an item of the
  thread's stream, and the browser goes over the whole page for each item it gets. The
  reply in the row is a component of its own (`OnticWeb.ThreadComponents`), so a piece
  that changes no more than the text goes to that component alone
  (ontic.web.threads.req.live_reply).
  """
  import Phoenix.LiveView, only: [put_private: 3, send_update: 2]

  alias OnticWeb.{Entities, ThreadComponents}
  alias Phoenix.LiveView.Socket

  @doc """
  Marks an entry with its place in the order the page drew it in. A piece waits in the
  page's mailbox, so the finished reply can overtake it.
  """
  @spec stamp(map()) :: map()
  def stamp(entry), do: Map.put(entry, :drawn, System.unique_integer([:monotonic]))

  @doc "Draws `entry`: a further piece of the open reply in its component, all else with `row`."
  @spec draw(Socket.t(), map(), (-> Entities.links() | nil), (Socket.t() -> Socket.t())) ::
          Socket.t()
  def draw(socket, %{type: :agent, done: false, render_blocks: true} = entry, links, row) do
    frame = Map.drop(entry, [:text, :drawn])

    if socket.private[:live_reply] == frame do
      send_update(ThreadComponents, id: entry.id, piece: entry, links: links.())
      socket
    else
      socket |> put_private(:live_reply, frame) |> row.()
    end
  end

  def draw(socket, _entry, _links, row), do: row.(socket)

  @doc "Forgets the open reply, when rows leave the page. The next piece brings its row."
  @spec forget(Socket.t()) :: Socket.t()
  def forget(socket), do: put_private(socket, :live_reply, nil)
end
