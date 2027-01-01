defmodule OnticWeb.ThreadLive.WentOn do
  @moduledoc """
  What an open page does when its thread goes on on another machine
  (ontic.web.threads.req.went_on), for a thread of this machine and for a linked one.

  The page follows the thread: it opens the new one and takes along what the owner typed and
  what they sent while the thread was on its way. The old thread, opened later, shows where
  it went on in place of its message field.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [push_event: 3]

  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Instances
  alias OnticWeb.PlaceMenu

  @type send :: (Phoenix.LiveView.Socket.t(), String.t(), String.t() ->
                   Phoenix.LiveView.Socket.t())

  @doc "Whether a thread with this `away` is between its two machines, where no message may land."
  @spec between?(map() | nil) :: boolean()
  def between?(%{"state" => "moving"}), do: true
  def between?(_away), do: false

  @doc "Keeps a message that the owner sent while the thread was on its way."
  @spec hold(Phoenix.LiveView.Socket.t(), String.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def hold(socket, mid, text) do
    held = Enum.reject(held(socket), &(elem(&1, 0) == mid))
    assign(socket, went_on_held: held ++ [{mid, text}])
  end

  @doc """
  Looks at the `away` the thread has now, and at `was`, the one this page showed. A move that it
  showed and that arrived opens the new thread. With `stays?`, when files wait in the message field, the page stays. One
  that did not arrive gives what was held to `send_here`.
  """
  @spec follow(Phoenix.LiveView.Socket.t(), map() | nil, map() | nil, boolean(), send()) ::
          Phoenix.LiveView.Socket.t()
  def follow(socket, was, away, stays?, send_here)

  def follow(socket, _was, %{"state" => state, "move" => move}, _stays?, _send_here)
      when state in ~w(waiting moving),
      do: assign(socket, went_on_move: move)

  def follow(socket, was, %{"state" => "gone", "move" => move} = away, stays?, _send_here) do
    seen? =
      socket.assigns[:went_on_move] == move or
        match?(%{"state" => state, "move" => ^move} when state != "gone", was)

    held = held(socket)
    path = PlaceMenu.gone_path(%{away: away})
    socket = assign(socket, went_on_move: nil, went_on_held: [])

    if seen? and path != nil and (held != [] or not stays?) do
      sent = for {mid, text} <- held, do: %{message_id: mid, text: text}

      # The browser reads the words out of the field first, so the field stands until then.
      send(self(), {:open_thread, path})

      socket
      |> assign(go_on_here: move)
      |> push_event("composer:carry", %{to: field(away), sent: sent})
    else
      socket
    end
  end

  def follow(socket, _was, _stays_here, _stays?, send_here) do
    held = held(socket)
    socket = assign(socket, went_on_move: nil, went_on_held: [])
    Enum.reduce(held, socket, fn {mid, text}, socket -> send_here.(socket, mid, text) end)
  end

  defp held(socket), do: socket.assigns[:went_on_held] || []

  # The name that the message field of the new thread's page keeps its draft under.
  defp field(%{"instance" => instance, "slug" => slug}),
    do: if(instance == Instances.name(), do: slug, else: "peer:" <> Fleet.key(instance, slug))

  @doc """
  Whether the line stands in place of the message field: the thread went on elsewhere, nothing
  runs here, and the owner did not choose to go on here for this move.
  """
  @spec line?(map() | nil, boolean(), String.t() | nil) :: boolean()
  def line?(%{away: %{"state" => "gone", "move" => move}}, running?, here),
    do: not running? and here != move

  def line?(_record, _running?, _here), do: false

  attr :record, :map, required: true

  def line(assigns) do
    assigns = assign(assigns, path: PlaceMenu.gone_path(assigns.record))

    ~H"""
    <div
      id="went-on"
      data-band="bottom"
      class="sticky bottom-0 layer-sticky bg-canvas px-3 pt-2 pb-safe desk:px-6 desk:pb-4"
    >
      <div class="mx-auto mb-2 flex max-w-(--o-layout-column) flex-wrap items-center gap-x-3 gap-y-2 rounded-obj border border-line bg-tray px-4 py-2.5 text-body-sm text-ink-2">
        <span role="status" class="min-w-0 flex-1 basis-56 wrap-anywhere">
          This thread went on in {PlaceMenu.there(@record.away)}.
        </span>
        <span class="flex flex-wrap gap-2">
          <.button
            id="went-on-here"
            type="button"
            intent={:tertiary}
            size="sm"
            phx-click="go_on_here"
          >
            Go on here
          </.button>
          <.button :if={@path} id="went-on-open" size="sm" navigate={@path}>Open thread</.button>
        </span>
      </div>
    </div>
    """
  end
end
