defmodule OnticWeb.PageSnap do
  @moduledoc """
  Annotate page (ontic.web.shell.req.page_annotator): the owner snaps the page
  they are on, draws on it and puts it on Diagnose's composer or a thread's,
  with no screenshot of their own. `OnticWeb.Layouts.app/1` renders this one
  component on every page, run by the PageSnap hook in
  assets/js/page_snap.js. At rest it holds its hook, the picker's ring and
  hint, and a link; the menu and the annotator render only while open.

  It opens four ways, all the `ontic:snap` event `Surfaces.snap_page/2`
  dispatches: Annotate page at the end of every context menu, a right click
  anywhere else (#page-ctx-menu, which leads with Open in a new tab and Copy
  link on a link), Cmd+Shift+S, and Cmd K, the phone's More sheet and
  Ontic.app's View menu. With `part` it turns on the picker first
  (priv/parts/picker.js, ontic.web.shell.req.page_picker), and the part they
  tap comes back named in the annotator, boxed in the picture.

  The picture comes from Ontic.app when the page runs there
  (`webkit.messageHandlers.onticSnap`, the page as it stands, open sheets
  and all). Any other browser asks `OnticWeb.SnapController` for a fresh
  render at its size, theme and scroll, and the annotator says so, since
  that can differ from what they saw.

  Attach to this thread hands the picture, a chip that says where it was
  taken and their comment to the composer on the page, as `ontic:attach`.
  Any other thread gets them through POST /snaps: `sign/1` names what the
  server kept, `?snap=` carries it, and ThreadLive takes it once.
  """
  use OnticWeb, :live_component

  alias OnticWeb.ThreadLive.ContextMenu

  @salt "page snap"
  @age 300

  @doc "How long a snapshot waits for the thread it was sent to, in seconds."
  def max_age, do: @age

  @doc "The `?snap=` token that takes what `Ontic.Snaps` keeps under `id`."
  @spec sign(String.t()) :: String.t()
  def sign(id), do: Phoenix.Token.sign(OnticWeb.Endpoint, @salt, id)

  @doc """
  The snapshot a token names, once: `%{slug, image, chip, comment}`, or
  `:error` for a token this server did not sign, one too old or one used.
  """
  @spec take(term()) :: {:ok, map()} | :error
  def take(token) when is_binary(token) do
    case Phoenix.Token.verify(OnticWeb.Endpoint, @salt, token, max_age: @age) do
      {:ok, id} -> Ontic.Snaps.take(id)
      {:error, _reason} -> :error
    end
  end

  def take(_token), do: :error

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, menu: nil, snap: nil)}

  @impl Phoenix.LiveComponent
  def handle_event("menu", params, socket) do
    menu = %{
      x: int(params["x"]),
      y: int(params["y"]),
      href: if(is_binary(params["href"]), do: params["href"])
    }

    {:noreply, assign(socket, menu: menu)}
  end

  def handle_event("menu_close", _params, socket), do: {:noreply, assign(socket, menu: nil)}

  # The browser has its picture, or is about to ask for one: `thread` is the
  # thread whose composer is on the page, nil anywhere else, and `about` the
  # part they picked, as the picker names it.
  def handle_event("open", params, socket) do
    thread = if is_binary(params["thread"]), do: params["thread"]

    snap = %{
      part: "page-#{System.unique_integer([:positive])}",
      title: text(params["title"], 80) || "Page",
      width: int(params["width"]),
      theme: if(params["theme"] == "dark", do: "dark", else: "light"),
      overlay?: is_binary(params["overlay"]),
      fresh: params["fresh"] == true,
      about: text(params["about"], 80),
      thread: thread,
      to: if(thread, do: "thread", else: "diagnose"),
      targets: nil,
      q: "",
      picked: nil
    }

    {:reply, %{}, assign(socket, menu: nil, snap: snap)}
  end

  def handle_event("fresh", _, %{assigns: %{snap: %{} = snap}} = socket) do
    {:noreply, assign(socket, snap: %{snap | fresh: true})}
  end

  def handle_event("captured", _, %{assigns: %{snap: %{} = snap}} = socket) do
    {:noreply, assign(socket, snap: %{snap | about: nil, fresh: false})}
  end

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, snap: nil)}

  # The threads are read when they ask for another one, never on open.
  def handle_event("to", %{"to" => to}, %{assigns: %{snap: %{} = snap}} = socket)
      when to in ["thread", "diagnose", "other"] do
    targets =
      if to == "other",
        do: snap.targets || Enum.reject(ContextMenu.targets(snap.thread), &diagnose?/1),
        else: snap.targets

    {:noreply, assign(socket, snap: %{snap | to: to, targets: targets})}
  end

  def handle_event("filter", %{"q" => q}, %{assigns: %{snap: %{} = snap}} = socket),
    do: {:noreply, assign(socket, snap: %{snap | q: q})}

  def handle_event("pick", %{"slug" => slug}, %{assigns: %{snap: %{} = snap}} = socket),
    do: {:noreply, assign(socket, snap: %{snap | picked: slug})}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp diagnose?(target), do: target.slug == Ontic.Diagnose.slug()

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: round(n)
  defp int(_n), do: 0

  defp text(value, max) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> String.slice(value, 0, max)
    end
  end

  defp text(_value, _max), do: nil

  # Where the snapshot goes: the slug POST /snaps takes, nil while they have
  # picked no thread, and "this" for the composer on the page.
  defp goes_to(%{to: "thread"}), do: "this"
  defp goes_to(%{to: "diagnose"}), do: Ontic.Diagnose.slug()
  defp goes_to(%{picked: slug}), do: slug

  defp attach_label(%{to: "thread"}), do: "Attach to this thread"
  defp attach_label(%{to: "diagnose"}), do: "Attach to Diagnose"

  defp attach_label(%{picked: slug, targets: targets}) do
    case Enum.find(targets || [], &(&1.slug == slug)) do
      nil -> "Pick a thread"
      target -> "Attach to " <> target.label
    end
  end

  # On Diagnose's own page this thread is Diagnose.
  defp destinations(%{thread: thread}) do
    diagnose = Ontic.Diagnose.slug()

    Enum.filter(
      [
        thread && %{value: "thread", label: "This thread"},
        thread != diagnose && %{value: "diagnose", label: "Diagnose"},
        %{value: "other", label: "Another thread"}
      ],
      & &1
    )
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id="page-snap" phx-hook="PageSnap" phx-target={@myself} data-snap-ui>
      <%!-- The picker's ring and hint, which the hook shows while they pick:
           over any sheet, since a part of one can be picked too. --%>
      <div id="page-pick" phx-update="ignore">
        <div
          data-pick-box
          aria-hidden="true"
          class="pointer-events-none fixed hidden layer-toast rounded-sm ring-4 ring-canvas outline-2 outline-focus"
        >
          <span
            data-pick-label
            class="absolute -left-0.5 max-w-64 truncate rounded-sm bg-ink px-1.5 text-caption font-semibold text-canvas"
          >
          </span>
        </div>
        <div
          data-pick-hint
          hidden
          role="status"
          class="o-pick-hint fixed inset-x-0 layer-toast border-edge bg-raised py-1 pr-1 pl-3.5"
        >
          <span class="flex items-center gap-2">
            <%!-- What sits under the hint can be picked too: pointing at its
                 words, or on the phone its Move button, takes it to the
                 other end of the page. --%>
            <span data-pick-words class="min-w-0 flex-1 truncate text-meta font-semibold text-ink">
              Tap part of the page to comment on it
            </span>
            <.icon_button
              icon="hero-arrows-up-down"
              label="Move to the other end of the page"
              size="sm"
              class="desk:hidden"
              data-pick-move
            />
            <.icon_button icon="hero-x-mark" label="Stop picking" size="sm" data-pick-stop />
          </span>
        </div>
      </div>
      <%!-- The way to another thread: a link, so a page with unsaved text
           still asks before they leave it. --%>
      <.link id="page-snap-go" navigate="/" class="hidden" tabindex="-1" aria-hidden="true">
        Open the thread
      </.link>
      <.context_menu
        :if={@menu}
        id="page-ctx-menu"
        label="Page actions"
        x={@menu.x}
        y={@menu.y}
        close={JS.push("menu_close", target: @myself)}
        annotate={false}
        layer={:top}
      >
        <:item
          :if={@menu.href}
          id="page-ctx-open"
          icon="hero-arrow-top-right-on-square-mini"
          href={@menu.href}
        >
          Open in a new tab
        </:item>
        <:item
          :if={@menu.href}
          id="page-ctx-link"
          icon="hero-link-mini"
          copy={@menu.href}
          on_pick={JS.push("shell_copied", value: %{what: "link"})}
        >
          Copy link
        </:item>
        <:item
          id="page-ctx-annotate"
          group={:page}
          separated={@menu.href != nil}
          icon="hero-camera-mini"
          on_pick={snap_page()}
        >
          Annotate page
        </:item>
        <:item
          id="page-ctx-part"
          group={:page}
          icon="hero-cursor-arrow-rays-mini"
          on_pick={snap_page(%JS{}, :part)}
        >
          Comment on a part
        </:item>
      </.context_menu>
      <.annotator
        :if={@snap}
        page
        snap={@snap}
        close={JS.push("close", target: @myself)}
        note={
          @snap.fresh &&
            if(@snap.overlay?,
              do: "Fresh render. The drawer may look different. Use a screenshot for an exact copy.",
              else: "Unsaved edits are not shown."
            )
        }
        attach={attach_label(@snap)}
        attach_off={goes_to(@snap) == nil}
      >
        <:about :if={@snap.about}>
          <p id="annotator-about" class="flex min-w-0 items-center gap-2 text-meta text-ink">
            <.icon name="hero-cursor-arrow-rays-mini" class="size-4 shrink-0 text-icon" />
            <span class="truncate">{@snap.about}</span>
          </p>
        </:about>
        <:find :if={@snap.to == "other"}>
          <.form
            for={%{}}
            id="annotator-find"
            phx-change="filter"
            phx-submit="filter"
            phx-target={@myself}
            class="grid gap-1"
          >
            <.input
              id="annotator-find-q"
              name="q"
              value={@snap.q}
              aria-label="Find an agent or thread"
              placeholder="Find an agent or thread"
              autocomplete="off"
              phx-debounce="100"
            />
            <ContextMenu.target_list
              id="annotator-targets"
              row="annotator-target-"
              targets={ContextMenu.shown(@snap.targets, @snap.q)}
              picked={@snap.picked}
              on_pick="pick"
              target={@myself}
              class="max-h-36"
            />
          </.form>
        </:find>
        <:destination>
          <div id="annotator-to" data-to={goes_to(@snap)}>
            <.segmented
              id="annotator-destination"
              label="Where it goes"
              size="sm"
              value={@snap.to}
              name="to"
              on_pick="to"
              phx-target={@myself}
              options={destinations(@snap)}
            />
          </div>
        </:destination>
      </.annotator>
    </div>
    """
  end
end
