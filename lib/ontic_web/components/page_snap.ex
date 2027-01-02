defmodule OnticWeb.PageSnap do
  @moduledoc """
  Annotate page (ontic.web.shell.req.page_annotator): the owner snaps the page
  they are on, draws on it and puts it on the Operator's composer or a thread's,
  with no screenshot of their own. `OnticWeb.Layouts.app/1` renders this one
  component on every page, run by the PageSnap hook in
  assets/js/page_snap.js. At rest it holds its hook, the picker's ring and
  hint, and a link; the menu and the annotator render only while open.

  It opens four ways, all the `ontic:snap` event `Surfaces.snap_page/2`
  dispatches: Annotate page at the end of every context menu, a right click
  anywhere else (#page-ctx-menu, which leads with Open in a new tab and Copy
  link on a link and with Copy image, Open and Download on an image, and in an open thread has its Settle, Snooze and Archive),
  its shortcut (Cmd+Shift+S until the owner changes it), and Cmd K, the phone's More sheet and Ontic.app's View menu. With `part` it turns on the picker first
  (priv/parts/picker.js, ontic.web.shell.req.page_picker), and the part they
  tap comes back named in the annotator, boxed in the picture.

  Text they select on any page shows #selection-bar
  (assets/js/selection_bar.js, ontic.web.shell.req.selection_comment), whose
  Comment opens the annotator with those words and no picture.

  The picture comes from Ontic.app when the page runs there
  (`webkit.messageHandlers.onticSnap`). Any other browser sends a copy of the
  page as it stands, open sheets and typed text included, and
  `OnticWeb.SnapController` draws it. A widget's Snap and draw opens the same
  annotator, on the picture ThreadLive takes of the widget.

  The browser keeps each drawing that was not sent (assets/js/drawings.js), so
  a reload, a restart of Ontic or a closed tab loses none.

  Send sends the picture, a chip that says where it was taken and their
  comment at once through POST /snaps: to the thread they came from, on this
  machine or a linked one, to a new one, to another one, or as the answer to
  the decision in view (ontic.web.shell.req.annotation_send). Add to message
  puts them on the composer instead, as `ontic:attach` on the page's own and
  for another thread through `?snap=`, which `sign/1` makes for what the server
  kept and ThreadLive takes once.
  """
  use OnticWeb, :live_component

  alias Ontic.Fleet.{Remote, Store}
  alias OnticWeb.Components.ThreadTrustComponents
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadComponents
  alias OnticWeb.ThreadLive.ContextMenu
  alias OnticWeb.WebLink
  alias Ontic.Composer.Chip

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
  def mount(socket), do: {:ok, assign(socket, menu: nil, snap: nil, thread: nil)}

  @impl Phoenix.LiveComponent
  def handle_event("menu", params, socket) do
    menu = %{
      x: int(params["x"]),
      y: int(params["y"]),
      href: if(is_binary(params["href"]), do: params["href"]),
      image: image(params["image"]),
      thread?: params["thread"] == true
    }

    {:noreply, assign(socket, menu: menu)}
  end

  def handle_event("menu_close", _params, socket), do: {:noreply, assign(socket, menu: nil)}

  # The browser has its picture, or is about to ask for one: `thread` is the
  # thread whose composer is on the page, nil anywhere else, and `about` the
  # part they picked, as the picker names it.
  def handle_event("open", params, socket) do
    thread = if is_binary(params["thread"]), do: params["thread"]
    decision = decision(params["decision"])

    snap = %{
      part: "page-#{System.unique_integer([:positive])}",
      title: text(params["title"], 80) || "Page",
      width: int(params["width"]),
      theme: if(params["theme"] == "dark", do: "dark", else: "light"),
      widget?: params["widget"] == true,
      about: text(params["about"], 80),
      quote: quoted(params["quote"]),
      thread: thread,
      decision: decision,
      choice: "",
      deciding?: params["deciding"] == true,
      to:
        cond do
          decision && (params["deciding"] == true or thread == nil) -> "decision"
          thread -> "thread"
          true -> "operator"
        end,
      targets: nil,
      q: "",
      # The row Enter picks. Once one is picked, it is that one.
      lit: nil,
      picked: nil
    }

    {:reply, %{}, assign(socket, menu: nil, snap: snap)}
  end

  def handle_event("captured", _, %{assigns: %{snap: %{} = snap}} = socket) do
    {:noreply, assign(socket, snap: %{snap | about: nil})}
  end

  def handle_event("close", _params, socket),
    do: {:noreply, socket |> assign(snap: nil) |> push_event("annotator:closed", %{})}

  # The threads are read when they ask for another one, never on open.
  def handle_event("to", %{"to" => to}, %{assigns: %{snap: %{} = snap}} = socket)
      when to in ["decision", "thread", "new", "operator", "other"] do
    {:noreply, assign(socket, snap: find(%{snap | to: to}))}
  end

  def handle_event("choice", %{"choice" => choice}, %{assigns: %{snap: %{} = snap}} = socket),
    do: {:noreply, assign(socket, snap: %{snap | choice: choice})}

  def handle_event("sent", %{"to" => to}, socket) when is_binary(to) do
    Shell.flash(:info, "Sent to #{to}.")
    {:noreply, socket}
  end

  def handle_event("filter", %{"q" => q}, %{assigns: %{snap: %{} = snap}} = socket),
    do: {:noreply, assign(socket, snap: search(snap, q))}

  # The arrows and Enter in the search. Each carries the words as they stand, since
  # they can come before the filter does.
  def handle_event("step", %{"q" => q, "by" => by}, %{assigns: %{snap: %{} = snap}} = socket)
      when is_binary(q) and by in [1, -1],
      do: {:noreply, assign(socket, snap: snap |> search(q) |> step(by))}

  def handle_event("go", %{"q" => q}, %{assigns: %{snap: %{} = snap}} = socket)
      when is_binary(q) do
    snap = search(snap, q)
    snap = take_row(snap, snap.lit)
    reply = %{picked: snap.picked != nil, words_only: words_only(snap) != nil}
    {:reply, reply, assign(socket, snap: snap)}
  end

  def handle_event("pick", %{"slug" => slug}, %{assigns: %{snap: %{} = snap}} = socket),
    do: {:noreply, assign(socket, snap: take_row(snap, slug))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp find(%{to: "other", targets: nil} = snap) do
    targets = Enum.reject(ContextMenu.send_targets(snap.thread), &operator?/1)
    light(%{snap | targets: targets})
  end

  defp find(snap), do: snap

  defp operator?(target), do: target.slug == Ontic.Operator.slug()

  # Other words look for another thread, so what they had picked goes.
  defp search(%{q: q} = snap, q), do: snap
  defp search(snap, q), do: light(%{snap | q: q})

  defp light(snap), do: %{snap | lit: List.first(in_reach(snap)), picked: nil}

  defp step(snap, by) do
    case in_reach(snap) do
      [] ->
        snap

      slugs ->
        at = Enum.find_index(slugs, &(&1 == snap.lit)) || 0
        lit = Enum.at(slugs, Integer.mod(at + by, length(slugs)))
        %{snap | lit: lit, picked: nil}
    end
  end

  # A click on a row the filter has since taken away picks nothing.
  defp take_row(snap, slug),
    do: if(slug in in_reach(snap), do: %{snap | lit: slug, picked: slug}, else: snap)

  # The threads on the list that can be picked.
  defp in_reach(snap),
    do:
      for(target <- ContextMenu.shown(snap.targets || [], snap.q), !target[:off], do: target.slug)

  # The page's own items stand under a hairline when an image leads.
  defp under_image([_ | _] = image, [act | acts]),
    do: image ++ [Map.put(act, :separated, true) | acts]

  defp under_image(image, acts), do: image ++ acts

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

  # The words or lines they selected, to show above their comment. The browser
  # sends them again with the comment.
  defp quoted(%{"kind" => kind} = params) do
    case Chip.new(kind, params) do
      {:ok, %{kind: :diff_line} = chip} ->
        %{label: Chip.range(chip.meta), body: chip.body, code?: true}

      {:ok, %{kind: :quote} = chip} ->
        %{label: chip.label, body: chip.body, code?: false}

      _ ->
        nil
    end
  end

  defp quoted(_none), do: nil

  # What POST /snaps takes as its target, nil while they have picked no thread.
  defp goes_to(%{to: "decision", decision: %{id: id}}), do: "decision:" <> id
  defp goes_to(%{to: "thread", thread: thread}), do: thread
  defp goes_to(%{to: "new"}), do: "new"
  defp goes_to(%{to: "operator"}), do: Ontic.Operator.slug()

  defp goes_to(%{picked: slug, targets: targets}) do
    case Enum.find(targets || [], &(&1.slug == slug)) do
      %{address: address} -> address
      _here -> slug
    end
  end

  # A new thread and a decision have no composer here, nor has a linked machine's thread
  # that takes no files. Quote is the way to put words on it.
  defp composer?(%{quote: %{}}), do: false

  defp composer?(snap) do
    case goes_to(snap) do
      nil -> false
      "new" -> false
      "peer:" <> address -> linked_composer?(String.split(address, "/", parts: 2))
      "decision:" <> _ -> false
      _slug -> true
    end
  end

  defp linked_composer?([instance, slug]), do: Remote.thread_takes_files?(instance, slug)
  defp linked_composer?(_no_thread), do: false

  # The decision in view, while it still waits.
  defp decision("peer-" <> _ = id) do
    with %{data: %{hold: hold}} <- Remote.open_decision(id), do: decision(id, hold)
  end

  defp decision(id) when is_binary(id) do
    case Ontic.Holds.get(id) do
      %{kind: :decision_ask, status: :pending} = hold -> decision(id, hold)
      _ -> nil
    end
  end

  defp decision(_none), do: nil

  defp decision(id, %{payload: payload} = hold) do
    options = ThreadTrustComponents.normalize_decision_options(payload["options"] || [])

    %{
      id: id,
      topic: payload["topic"] || hold.target || hold.ref,
      # An answer that acts is picked on the card, where the line under it says what it does.
      options: for(%{label: label, act: nil} <- options, do: label)
    }
  end

  # Where they came from leads. On the Operator's own page this thread is the Operator.
  defp destinations(%{decision: decision, thread: thread} = snap) do
    operator = Ontic.Operator.slug()

    Enum.filter(
      [
        decision && snap.deciding? && {"decision", "Answer the decision"},
        thread && {"thread", thread_label(thread)},
        decision && !snap.deciding? && {"decision", "Answer the decision"},
        {"new", "New thread"},
        {"other", "Another thread"},
        thread != operator && {"operator", "Operator"}
      ],
      & &1
    )
  end

  defp thread_label("peer:" <> address),
    do: "This thread on " <> hd(String.split(address, "/", parts: 2))

  defp thread_label(_slug), do: "This thread"

  # An older release on the other machine drops the picture.
  defp words_only(snap) do
    with "peer:" <> address <- goes_to(snap) do
      instance = hd(String.split(address, "/", parts: 2))
      if !Remote.current?(Store.get(instance)), do: instance
    else
      _here -> nil
    end
  end

  # In the open thread's window, what its row on the left rail can do to put it away
  # (ontic.web.threads.req.thread_section).
  defp thread_acts(%{menu: %{thread?: true}, thread: thread}),
    do: ThreadComponents.tuck_items(thread, "page-ctx")

  defp thread_acts(_assigns), do: []

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, :acts, thread_acts(assigns))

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
              Tap a part to comment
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
      <%!-- Beside text they select, on any page and over any sheet. --%>
      <div
        id="selection-bar"
        phx-update="ignore"
        role="toolbar"
        aria-label="Selected text"
        hidden
        class="fixed top-0 left-0 layer-toast flex gap-0.5 rounded-full border border-edge bg-raised p-0.5 shadow-raise"
      >
        <.button type="button" intent={:tertiary} size="sm" data-selection-quote class="rounded-full">
          <.icon name="hero-chat-bubble-bottom-center-text-mini" class="size-4" /> Quote
        </.button>
        <.button
          type="button"
          intent={:tertiary}
          size="sm"
          data-selection-comment
          class="rounded-full"
        >
          <.icon name="hero-pencil-square-mini" class="size-4" /> Comment
        </.button>
      </div>
      <%!-- The way to another thread: a link, so a page with unsaved text
           still asks before they leave it. --%>
      <.link id="page-snap-go" navigate="/" class="hidden" tabindex="-1" aria-hidden="true">
        Open the thread
      </.link>
      <dialog
        :if={@menu}
        id="page-ctx-top"
        data-top-layer="page-ctx-menu"
        phx-mounted={JS.ignore_attributes("open")}
        aria-label="Page actions"
        class="fixed inset-0 m-0 h-dvh max-h-none w-full max-w-none overflow-hidden bg-transparent p-0 text-ink backdrop:bg-transparent"
      >
        <.context_menu
          id="page-ctx-menu"
          label="Page actions"
          x={@menu.x}
          y={@menu.y}
          close={JS.push("menu_close", target: @myself)}
          annotate={false}
          layer={:top}
          items={under_image(image_items("page-ctx", @menu.image), @acts)}
        >
          <:item
            :if={WebLink.url(@menu.href)}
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
            separated={@menu.href != nil or @menu.image != nil or @acts != []}
            icon="hero-camera-mini"
            action="annotate"
            on_pick={snap_page()}
          >
            <span class="min-w-0 flex-1">Annotate page</span>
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
      </dialog>
      <.annotator
        :if={@snap}
        snap={@snap}
        close={JS.push("close", target: @myself)}
        send_off={goes_to(@snap) == nil}
        composer={composer?(@snap)}
      >
        <:about :if={@snap.quote}>
          <figure id="annotator-quote" class="grid min-w-0 gap-1">
            <figcaption class={["truncate text-meta text-graphite", @snap.quote.code? && "font-mono"]}>
              {@snap.quote.label}
            </figcaption>
            <blockquote
              class={[
                "max-h-40 overflow-auto rounded-md bg-well px-3 py-2 whitespace-pre-wrap text-ink wrap-anywhere",
                if(@snap.quote.code?, do: "font-mono text-code", else: "text-body-sm")
              ]}
              phx-no-format
            >{@snap.quote.body}</blockquote>
          </figure>
        </:about>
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
              role="combobox"
              aria-autocomplete="list"
              aria-expanded="true"
              aria-controls="annotator-targets"
              aria-activedescendant={
                @snap.lit && ContextMenu.target_id("annotator-target-", @snap.lit)
              }
            />
            <ContextMenu.target_list
              id="annotator-targets"
              row="annotator-target-"
              targets={ContextMenu.shown(@snap.targets, @snap.q)}
              picked={@snap.lit}
              on_pick="pick"
              target={@myself}
              class="max-h-36"
            />
          </.form>
        </:find>
        <:destination>
          <form
            id="annotator-to"
            data-to={goes_to(@snap)}
            data-choice={@snap.to == "decision" && @snap.choice}
            phx-change="to"
            phx-submit="to"
            phx-target={@myself}
          >
            <.picker
              id="annotator-destination"
              name="to"
              value={@snap.to}
              label="Send to"
              label_class="sr-only"
              class="desk:w-56"
              options={for {value, label} <- destinations(@snap), do: {label, value}}
            />
          </form>
          <form
            :if={@snap.to == "decision"}
            id="annotator-choice-form"
            phx-change="choice"
            phx-submit="choice"
            phx-target={@myself}
          >
            <.picker
              id="annotator-choice"
              name="choice"
              value={@snap.choice}
              label={"Your answer to " <> @snap.decision.topic}
              label_class="sr-only"
              class="desk:w-56"
              prompt="My comment is the answer"
              options={@snap.decision.options}
            />
          </form>
          <p :if={name = words_only(@snap)} id="annotator-words-only" class="text-meta text-graphite">
            {name} gets your words, not the picture, until it updates.
          </p>
        </:destination>
      </.annotator>
    </div>
    """
  end
end
