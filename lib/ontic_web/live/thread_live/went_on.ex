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

  alias Ontic.Fleet.Copies.Archive
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.{Instances, Stamp}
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

  def line?(%{away: %{"state" => "kept"}}, _running?, _here), do: true

  def line?(_record, _running?, _here), do: false

  attr :record, :map, required: true
  attr :here?, :boolean, default: true, doc: "whether the thread is of this machine"
  attr :continuing?, :boolean, default: false

  def line(%{record: %{away: %{"state" => "kept"} = away}} = assigns) do
    path = with %{"slug" => slug} <- away, do: "/chat/" <> slug, else: (_not_yet -> nil)
    assigns = assign(assigns, machine: away["instance"], day: day(away["at"]), path: path)

    ~H"""
    <div
      id="kept-thread"
      data-band="bottom"
      class="sticky bottom-0 layer-sticky bg-canvas px-3 pt-2 pb-safe desk:px-6 desk:pb-4"
    >
      <div class="mx-auto mb-2 flex max-w-(--o-layout-column) flex-wrap items-center gap-x-3 gap-y-2 rounded-xl border border-line-strong bg-raised px-4 py-3.5 text-body-sm text-ink-2">
        <.icon name="hero-archive-box-micro" class="size-4 shrink-0 text-icon" />
        <span role="status" class="min-w-0 flex-1 basis-56 wrap-anywhere">
          <span class="font-medium text-ink">
            Archived from {@machine} on {Stamp.date(@day)}. Read only here.
          </span>
          <span id="kept-goes-on" class="block text-meta text-graphite">
            {kept_words(@path, @here? && @record)}
          </span>
        </span>
        <.button
          :if={@here? and @path}
          id="kept-open"
          intent={:primary}
          class="max-desk:w-full"
          navigate={@path}
        >
          Open thread
        </.button>
        <.button
          :if={@here? and @path == nil}
          id="kept-continue"
          type="button"
          intent={:primary}
          class="max-desk:w-full"
          phx-click="kept_continue"
          disabled={@continuing?}
        >
          Continue in new thread
        </.button>
      </div>
    </div>
    """
  end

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

  # A fresh record holds the time itself, and a read one its text.
  defp day(%DateTime{} = at), do: Stamp.local_date(at)

  defp day(text) do
    {:ok, at, _offset} = DateTime.from_iso8601(text)
    day(at)
  end

  defp kept_words(path, _record) when is_binary(path),
    do: "Went on as a new thread on #{Instances.name()}."

  defp kept_words(_path, false), do: nil

  defp kept_words(_path, record) do
    case Archive.comes(record) do
      :all -> "The whole conversation goes along."
      :same_login -> "It goes on from a summary if Codex cannot resume the conversation."
      :summary -> "It goes on from a summary, not from the whole conversation."
      :none -> "Its conversation was not copied, so the new thread starts without it."
    end
  end
end
